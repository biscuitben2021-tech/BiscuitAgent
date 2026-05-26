import Foundation

// MARK: - Errors

enum WideResearchError: LocalizedError {
    case fanoutOutOfRange(Int)
    case allowlistOutsideParent([String])
    case emptyAllowlist
    case budgetWouldExceed(estimateUSD: Double, capUSD: Double)
    case allSlotsFailed(String)

    var errorDescription: String? {
        switch self {
        case .fanoutOutOfRange(let n):
            return "wide_research fanout \(n) is out of range. Allowed: 1…\(WideResearchRunner.maxFanout)."
        case .allowlistOutsideParent(let names):
            let preview = names.prefix(5).joined(separator: ", ")
            return "wide_research allowlist contains tools the parent can't see: \(preview)."
        case .emptyAllowlist:
            return "wide_research resolved allowlist is empty — slots would have no tools to call. Pass tool_allowlist explicitly or ensure the parent exposes at least one read-only research tool."
        case .budgetWouldExceed(let est, let cap):
            return String(
                format: "wide_research would exceed the requested budget cap (est $%.4f > $%.4f). Lower fanout or raise the cap.",
                est, cap
            )
        case .allSlotsFailed(let why):
            return "Every wide_research slot failed: \(why)"
        }
    }
}

// MARK: - Result types

/// One slot's portion of a wide research run.
struct WideSlotResult: Identifiable {
    let id = UUID()
    /// 0-based slot index. Stable across the result list (results are sorted by slot).
    let slotIndex: Int
    /// Human-readable label for this slot — derived from the `focus` array entry,
    /// or "Slot N/M" when no focus list was provided.
    let label: String
    /// The prompt the slot's sub-agent saw (parent prompt + per-slot focus hint).
    let prompt: String
    /// Slot ID stamped into every event the slot's sub-agent emitted. The
    /// MessageBubbleView filters child events by this id to render slot columns.
    let slotID: String
    /// The slot's final assistant text. Empty when the slot failed entirely.
    let answer: String
    /// Wall-clock duration the slot took to finish (or fail).
    let durationSeconds: Double
    /// Set when the slot's sub-agent threw before producing any answer.
    let error: String?

    var didSucceed: Bool { error == nil && !answer.isEmpty }
}

/// Aggregate output of one `runWide` call. Contains every slot's individual answer,
/// the merged synthesis text, and any shared-scratchpad lines the slots appended.
struct WideResult {
    let slots: [WideSlotResult]
    /// The synthesized answer from the merge step. Empty when the merge LLM call
    /// returned nil (no provider configured / network failure) — `slots` still
    /// carries the raw individual answers in that case.
    let merged: String
    /// Lines slots appended to the shared write-only scratchpad. Empty when
    /// `sharedScratchpad` was disabled.
    let sharedScratchpad: [String]
    /// Estimated USD spend on this wide call (`costThisConversation` delta).
    let estimatedCostUSD: Double
}

// MARK: - WideResearchRunner

/// Spawns N isolated `AssistantService` instances in parallel, each as a fresh,
/// memory-free sub-agent answering one slot of a research question. After every
/// slot finishes (or errors), runs a single merge call asking a fresh utility
/// completion to synthesize all slot answers into one cited write-up.
///
/// This is conceptually similar to `SubAgentRunner` but with three differences:
///
/// 1. **Parallel fanout** — slots run concurrently with a configurable limit
///    (`maxConcurrentSlots`), not sequentially. This is what makes `wide_research`
///    a different shape of compute from chained `task` calls.
/// 2. **Slot tagging** — every event a slot emits is stamped with `slotID` /
///    `slotLabel` metadata so the chat UI can render slots as columns or as a
///    tree under the parent `wide_research` call.
/// 3. **Optional shared scratchpad** — slots can append to a write-only buffer
///    (they cannot read each other's appends). The merge step receives the full
///    buffer alongside the slot answers.
///
/// Inherits the parent's settings, OAuth, API gateway, event store, permission
/// matrix, and cost governor — so a runaway wide call hits the same daily/monthly
/// caps a normal conversation does.
@MainActor
final class WideResearchRunner {

    // MARK: - Caps

    /// Hard upper bound on `fanout`. Anything above this is rejected before any
    /// slot spawns — protects the user from accidentally torching a budget on a
    /// "fanout=999" typo. Sized so the worst case (32 slots × 5 turns × ~$0.05
    /// per turn on a mid-tier model) stays under $10 even before cost-governor
    /// caps kick in.
    nonisolated static let maxFanout = 32
    nonisolated static let defaultFanout = 8

    /// Maximum number of slots that may be in flight at the same instant for
    /// cloud API providers. The actual fanout can be larger — `runWide` queues
    /// the rest and feeds them in as earlier slots complete. Sized so a typical
    /// 8-slot wide call is fully parallel while a 32-slot call still gets
    /// meaningful concurrency without saturating provider rate limits.
    static let maxConcurrentSlots = 8

    /// Maximum concurrent slots for local model providers (Ollama, LM Studio).
    /// Local models typically can only handle 1-2 concurrent requests; running
    /// 8 parallel slots would cause most of them to queue or timeout. The user
    /// can still request a higher fanout — these slots are simply serialized.
    static let maxConcurrentSlotsLocal = 2

    /// Inner-loop budget for each slot's sub-agent. Hard cap on the
    /// model→tool→model iterations one slot may spend. The spec calls for a
    /// 5-turn budget; we use 5 as the default and let the caller override
    /// (clamped to this max so a model can't fanout 32×100-turn slots).
    static let defaultMaxTurnsPerSlot = 5
    static let maxTurnsPerSlot = 8

    /// Token wall per slot. Tighter than the main loop's 500k so a stray slot
    /// can't burn the global conversation budget on its own.
    static let perSlotTokenCap = 30_000

    /// Default read-only allowlist for slots when the caller passes none. Mirrors
    /// the SubAgentRunner default — research mode, no mutation by default.
    static let defaultReadOnlyAllowlist: Set<String> = [
        "web_search",
        "browser_navigate", "browser_read_page", "browser_search",
        "browser_extract_links", "browser_history", "browser_back", "browser_fetch",
        "files_read", "files_list",
        "notes_view",
        "code_view",
        "memory_query"
    ]

    // MARK: - Dependencies

    private let settingsStore: BiscuitsSettingsStore
    private let parentRouter: AssistantToolRouter
    private let permissionMatrix: PermissionMatrix
    private let eventStore: AgentEventStore?
    private let oauthManager: OAuthManager?
    private let apiGateway: APIGateway?
    private let costGovernor: CostGovernor?
    private let session: URLSession

    /// Shared write-only scratchpads. Keyed by parent tool-call id so two
    /// concurrent `wide_research` calls (e.g. nested under different parent
    /// turns) don't trample each other's buffers. Bounded — entries are
    /// removed when the call returns.
    private var scratchpads: [String: [String]] = [:]

    init(
        settingsStore: BiscuitsSettingsStore,
        parentRouter: AssistantToolRouter,
        permissionMatrix: PermissionMatrix,
        eventStore: AgentEventStore?,
        oauthManager: OAuthManager?,
        apiGateway: APIGateway?,
        costGovernor: CostGovernor?,
        session: URLSession = .shared
    ) {
        self.settingsStore = settingsStore
        self.parentRouter = parentRouter
        self.permissionMatrix = permissionMatrix
        self.eventStore = eventStore
        self.oauthManager = oauthManager
        self.apiGateway = apiGateway
        self.costGovernor = costGovernor
        self.session = session
    }

    // MARK: - Public entry point

    /// Run one wide research call. Returns the per-slot answers, the merge step's
    /// synthesis text, and the (optional) shared scratchpad contents.
    ///
    /// - Parameters:
    ///   - prompt: The user's question / task. Each slot sees this prompt with
    ///     a per-slot focus hint appended (or a generic "you are slot N of M"
    ///     hint when no `focus` array is provided).
    ///   - fanout: Number of parallel slots. Defaults to 8, clamped to
    ///     `1…maxFanout`. When `focus` is non-empty, fanout is overridden to the
    ///     focus count (still clamped to `maxFanout`).
    ///   - focus: Optional per-slot angle list. The first slot gets `focus[0]`,
    ///     the second `focus[1]`, etc. Empty/nil means "all slots see the same
    ///     prompt with a slot-of-N suffix".
    ///   - toolAllowlist: Tools each slot is allowed to call. Subset of the
    ///     parent router's tools. Pass nil for the read-only research default.
    ///   - maxTurnsPerSlot: Inner loop cap per slot. Defaults to 5, clamped to
    ///     `maxTurnsPerSlot`.
    ///   - budgetUSD: Optional hard cap on this wide call's spend. Pre-flight
    ///     check uses a conservative per-slot estimate; recorded spend after the
    ///     call is the conversation-counter delta over the call's lifetime.
    ///   - sharedScratchpad: When true, slots get an `append_scratchpad` tool
    ///     they can use to drop notes other slots cannot read. The merge step
    ///     sees the full buffer.
    ///   - parentToolCallID: ID of the parent's `wide_research` tool call.
    ///     Stored in every slot's event metadata so the UI can group columns
    ///     under the parent call.
    ///   - parentConversationID: Parent conversation UUID string for back-link.
    ///   - parentMessageID: Parent assistant message UUID string for back-link.
    func runWide(
        prompt: String,
        fanout requestedFanout: Int,
        focus: [String]?,
        toolAllowlist: [String]?,
        maxTurnsPerSlot requestedMaxTurns: Int,
        budgetUSD: Double?,
        sharedScratchpad: Bool,
        parentToolCallID: String,
        parentConversationID: String?,
        parentMessageID: String?
    ) async throws -> WideResult {

        // ── Resolve fanout ────────────────────────────────────────────────
        let focusList = (focus ?? []).filter { !$0.trimmedBiscuitsValue.isEmpty }
        let resolvedFanout: Int
        if !focusList.isEmpty {
            resolvedFanout = min(focusList.count, Self.maxFanout)
        } else {
            resolvedFanout = min(max(1, requestedFanout), Self.maxFanout)
        }
        if resolvedFanout < 1 || resolvedFanout > Self.maxFanout {
            throw WideResearchError.fanoutOutOfRange(resolvedFanout)
        }
        let resolvedMaxTurns = min(max(1, requestedMaxTurns), Self.maxTurnsPerSlot)

        // ── Resolve allowlist ─────────────────────────────────────────────
        let parentToolNames = Set(parentRouter.allToolNames())
        let resolvedAllowlist: Set<String>
        if let requested = toolAllowlist, !requested.isEmpty {
            // Same rules as SubAgentRunner: must be a subset of parent tools, and
            // we strip the dispatcher tools (task / wide_research) so a slot can't
            // recursively fan out further.
            let invalid = requested.filter {
                !parentToolNames.contains($0) && $0 != "task" && $0 != "wide_research"
            }
            if !invalid.isEmpty {
                throw WideResearchError.allowlistOutsideParent(invalid)
            }
            resolvedAllowlist = Set(requested).subtracting(["task", "wide_research"])
        } else {
            resolvedAllowlist = Self.defaultReadOnlyAllowlist.intersection(parentToolNames)
        }
        // BUG FIX (parity with SubAgentRunner): if the resolved allowlist ends
        // up empty (e.g. the parent has none of the default read-only research
        // tools registered, or the caller explicitly passed `["task"]` which
        // gets fully stripped), every slot would spawn a sub-agent with zero
        // tools — burning N parallel turns of model spend to produce empty
        // answers and a guaranteed `allSlotsFailed` at the end. Reject up
        // front so the user gets a clear error instead of a billed no-op.
        if resolvedAllowlist.isEmpty {
            throw WideResearchError.emptyAllowlist
        }

        // ── Pre-flight cost check ─────────────────────────────────────────
        // Conservative estimate: assume each slot burns its full token cap on a
        // mid-tier model (~$3/M input + ~$15/M output, weighted 4:1 toward input).
        // The numbers are intentionally pessimistic — better to bounce a call
        // here than to surprise the user with a $4 wide_research charge.
        let perSlotEstimate: Double = Double(Self.perSlotTokenCap) / 1_000_000.0 * (3.0 * 0.8 + 15.0 * 0.2)
        let estimateForCall = perSlotEstimate * Double(resolvedFanout)
        if let cap = budgetUSD, cap > 0, estimateForCall > cap {
            throw WideResearchError.budgetWouldExceed(estimateUSD: estimateForCall, capUSD: cap)
        }
        let costBefore: Double = {
            guard let governor = costGovernor,
                  let cidString = parentConversationID,
                  let cid = UUID(uuidString: cidString) else { return 0 }
            return governor.costForConversation(cid)
        }()

        // ── Allocate scratchpad bucket ────────────────────────────────────
        let scratchpadKey = parentToolCallID
        if sharedScratchpad {
            scratchpads[scratchpadKey] = []
        }
        defer {
            if sharedScratchpad {
                scratchpads.removeValue(forKey: scratchpadKey)
            }
        }

        // ── Build slot prompts + labels ───────────────────────────────────
        var slotInputs: [(label: String, prompt: String)] = []
        for i in 0..<resolvedFanout {
            let label: String
            let slotPrompt: String
            if i < focusList.count {
                let angle = focusList[i]
                label = angle
                slotPrompt = """
                \(prompt)

                Your specific focus for this investigation: \(angle)

                You are slot \(i + 1) of \(resolvedFanout) running in parallel. Focus narrowly on the angle above — other slots are independently covering the rest. Be concrete, cite the specific sources or files you consulted, and finish with a short bullet list of the key findings.
                """
            } else {
                label = "Slot \(i + 1)/\(resolvedFanout)"
                slotPrompt = """
                \(prompt)

                You are slot \(i + 1) of \(resolvedFanout) running in parallel investigations of the same question. Pursue your own angle on the problem — other slots are exploring independently. Be concrete, cite the specific sources or files you consulted, and finish with a short bullet list of the key findings.
                """
            }
            slotInputs.append((label: label, prompt: slotPrompt))
        }

        // ── Spawn slots in parallel with a concurrency cap ────────────────
        var slotResults: [WideSlotResult] = []
        slotResults.reserveCapacity(resolvedFanout)

        // Phase E: capture the parent's multi-session context before spawning
        // the group so each slot inherits the SAME session id. Swift's
        // structured `TaskGroup.addTask` propagates task locals naturally
        // (only `Task.detached` breaks inheritance), but capturing into a
        // local first then re-binding via `MultiSessionContext.withSession`
        // inside each slot is the explicit, audit-friendly version: the
        // intent is in the code, not in an implicit detail of the language.
        // The `parentSessionID` may be nil — when it is, the slot runs with
        // no session binding (the `withSession` wrapper is only applied when
        // we have an id to bind).
        let parentSessionID = MultiSessionContext.currentSessionID

        // BUG FIX (draft audit): suppress Draft Mode / Plan Mode prompt
        // hints for the duration of the wide-research fan-out. Each slot
        // builds its own sub-router (no `draftCoordinator`), so its
        // mutating tools fire for real — but the parent's static hint
        // would still tell the slot's prompt "Draft Mode is ON; queue
        // mutating calls", which is wrong for the slot. Save+restore at
        // the fan-out boundary (not per-slot) so concurrent slots don't
        // race the static flag through each others' awaits.
        let priorDraftHint = SystemPromptBuilder.draftModeHintIsEnabled
        let priorPlanHint = SystemPromptBuilder.planModeHintIsEnabled
        SystemPromptBuilder.setDraftModeHint(false)
        SystemPromptBuilder.setPlanModeHint(false)
        defer {
            SystemPromptBuilder.setDraftModeHint(priorDraftHint)
            SystemPromptBuilder.setPlanModeHint(priorPlanHint)
        }

        try await withThrowingTaskGroup(of: WideSlotResult.self) { group in
            var nextSlot = 0
            // Reduce concurrency for local providers (Ollama, LM Studio) that
            // can typically only handle 1-2 concurrent requests. Running 8
            // parallel slots against a local model would cause most to timeout.
            let effectiveConcurrency: Int = {
                let provider = settingsStore.settings.modelProvider
                return provider.isLocal ? Self.maxConcurrentSlotsLocal : Self.maxConcurrentSlots
            }()
            // Prime the pipe up to the concurrency cap.
            let firstWave = min(effectiveConcurrency, resolvedFanout)
            for _ in 0..<firstWave {
                let i = nextSlot
                let input = slotInputs[i]
                group.addTask { [weak self] in
                    guard let self else {
                        return WideSlotResult(
                            slotIndex: i, label: input.label, prompt: input.prompt,
                            slotID: "slot-\(i)", answer: "", durationSeconds: 0,
                            error: "runner deallocated"
                        )
                    }
                    return await Self.runSlotInSessionContext(
                        parentSessionID: parentSessionID,
                        runner: self,
                        slotIndex: i,
                        slotCount: resolvedFanout,
                        label: input.label,
                        prompt: input.prompt,
                        allowlist: resolvedAllowlist,
                        maxTurns: resolvedMaxTurns,
                        sharedScratchpadKey: sharedScratchpad ? scratchpadKey : nil,
                        parentToolCallID: parentToolCallID,
                        parentConversationID: parentConversationID,
                        parentMessageID: parentMessageID
                    )
                }
                nextSlot += 1
            }
            // Drain the group, scheduling additional slots as earlier ones finish.
            while let result = try await group.next() {
                slotResults.append(result)
                if nextSlot < resolvedFanout {
                    let i = nextSlot
                    let input = slotInputs[i]
                    group.addTask { [weak self] in
                        guard let self else {
                            return WideSlotResult(
                                slotIndex: i, label: input.label, prompt: input.prompt,
                                slotID: "slot-\(i)", answer: "", durationSeconds: 0,
                                error: "runner deallocated"
                            )
                        }
                        return await Self.runSlotInSessionContext(
                            parentSessionID: parentSessionID,
                            runner: self,
                            slotIndex: i,
                            slotCount: resolvedFanout,
                            label: input.label,
                            prompt: input.prompt,
                            allowlist: resolvedAllowlist,
                            maxTurns: resolvedMaxTurns,
                            sharedScratchpadKey: sharedScratchpad ? scratchpadKey : nil,
                            parentToolCallID: parentToolCallID,
                            parentConversationID: parentConversationID,
                            parentMessageID: parentMessageID
                        )
                    }
                    nextSlot += 1
                }
            }
        }
        slotResults.sort { $0.slotIndex < $1.slotIndex }

        // ── Bail if every slot died ───────────────────────────────────────
        let successCount = slotResults.filter(\.didSucceed).count
        if successCount == 0 {
            let firstError = slotResults.compactMap(\.error).first ?? "no slots produced output"
            throw WideResearchError.allSlotsFailed(firstError)
        }

        // ── Merge step ────────────────────────────────────────────────────
        let scratchpadEntries = scratchpads[scratchpadKey] ?? []
        let merged = await runMergeStep(
            originalPrompt: prompt,
            slotResults: slotResults,
            scratchpadEntries: scratchpadEntries
        )

        // ── Cost delta + return ───────────────────────────────────────────
        let costAfter: Double = {
            guard let governor = costGovernor,
                  let cidString = parentConversationID,
                  let cid = UUID(uuidString: cidString) else { return 0 }
            return governor.costForConversation(cid)
        }()
        let costDelta = max(0, costAfter - costBefore)

        return WideResult(
            slots: slotResults,
            merged: merged ?? "",
            sharedScratchpad: scratchpadEntries,
            estimatedCostUSD: costDelta
        )
    }

    // MARK: - Scratchpad (write-only across slots)

    /// Append one line to a wide call's shared scratchpad. Slots get a tool that
    /// calls this — they cannot read the buffer themselves; only the merge step
    /// receives the full contents.
    func appendScratchpad(callID: String, slotIndex: Int, text: String) {
        guard scratchpads[callID] != nil else { return }
        let trimmed = text.trimmedBiscuitsValue
        guard !trimmed.isEmpty else { return }
        // Cap each line + total entries so a runaway slot can't fill memory.
        let line = "[slot \(slotIndex)] " + String(trimmed.prefix(2000))
        var buffer = scratchpads[callID] ?? []
        if buffer.count >= 200 { return }
        buffer.append(line)
        scratchpads[callID] = buffer
    }

    // MARK: - Slot execution

    /// Phase E helper: invoke `runOneSlot` inside the parent's multi-session
    /// task-local binding so any tool the slot fires (file edits,
    /// coordination calls, etc.) attributes itself to the parent session
    /// in `progress.md`. When `parentSessionID` is nil (the normal main-
    /// chat case where wide research isn't running inside multi-session
    /// mode), the slot runs without a session binding — same behaviour as
    /// before Phase E.
    ///
    /// Static so the call site doesn't need to capture `self` twice (once
    /// for the closure and once for the binding); the `runner` parameter
    /// is forwarded explicitly. Marked `@MainActor` to match the runner.
    @MainActor
    private static func runSlotInSessionContext(
        parentSessionID: UUID?,
        runner: WideResearchRunner,
        slotIndex: Int,
        slotCount: Int,
        label: String,
        prompt: String,
        allowlist: Set<String>,
        maxTurns: Int,
        sharedScratchpadKey: String?,
        parentToolCallID: String,
        parentConversationID: String?,
        parentMessageID: String?
    ) async -> WideSlotResult {
        let invoke: () async -> WideSlotResult = {
            await runner.runOneSlot(
                slotIndex: slotIndex,
                slotCount: slotCount,
                label: label,
                prompt: prompt,
                allowlist: allowlist,
                maxTurns: maxTurns,
                sharedScratchpadKey: sharedScratchpadKey,
                parentToolCallID: parentToolCallID,
                parentConversationID: parentConversationID,
                parentMessageID: parentMessageID
            )
        }
        if let parentSessionID {
            return await MultiSessionContext.withSession(parentSessionID, body: invoke)
        }
        return await invoke()
    }

    /// Run one slot's sub-agent end-to-end. Always returns a `WideSlotResult` —
    /// errors are caught and surfaced via the `error` field so the parent task
    /// group can keep collecting from the other slots.
    private func runOneSlot(
        slotIndex: Int,
        slotCount: Int,
        label: String,
        prompt: String,
        allowlist: Set<String>,
        maxTurns: Int,
        sharedScratchpadKey: String?,
        parentToolCallID: String,
        parentConversationID: String?,
        parentMessageID: String?
    ) async -> WideSlotResult {
        let slotID = "wide-\(parentToolCallID.suffix(8))-slot-\(slotIndex)"
        let start = Date()

        // Build a fresh, isolated tool router for this slot. The slot only sees
        // the parent's tools that are in the allowlist (via SubAgentToolProvider),
        // plus an optional write-only scratchpad tool.
        let subRouter = AssistantToolRouter(settingsStore: settingsStore)
        subRouter.permissionMatrix = permissionMatrix
        let bridge = SubAgentToolProvider(parent: parentRouter, allowlist: allowlist)
        subRouter.register(bridge)
        if let key = sharedScratchpadKey {
            let scratchTool = WideScratchpadTool(
                runner: self,
                callID: key,
                slotIndex: slotIndex
            )
            subRouter.register(scratchTool)
        }

        // Build the slot's AssistantService. Same wiring as SubAgentRunner —
        // event store + cost governor are inherited so spend lands in the same
        // ledger and the activity panel sees the slot's tool calls.
        let svc = AssistantService(
            settingsStore: settingsStore,
            toolRouter: subRouter,
            session: session,
            oauthManager: oauthManager
        )
        svc.apiGateway = apiGateway
        svc.eventStore = eventStore
        svc.costGovernor = costGovernor
        // Give each slot its own token budget so a single slot can't consume
        // the entire conversation's token budget. Uses half the default task
        // limits — appropriate for research-oriented sub-agents.
        let slotBudget = TaskTokenBudget()
        for (complexity, limit) in TaskTokenBudget.defaultTaskLimits {
            slotBudget.taskLimits[complexity] = limit > 0 ? max(1, limit / 2) : 0
        }
        svc.taskTokenBudget = slotBudget
        svc.eventTag = AgentEventTag(
            parentToolCallID: parentToolCallID,
            parentConversationID: parentConversationID,
            parentMessageID: parentMessageID,
            slotID: slotID,
            slotLabel: label
        )
        svc.maxLoopsPerSend = maxTurns
        // Sub-router has only one provider (+ optional scratchpad) — skip the
        // intent-keyword filter so the model always sees every allowlisted tool.
        svc.forceComplexClassification = true
        svc.maxTokensPerConversation = Self.perSlotTokenCap

        var localConversation = Conversation(messages: [])
        // ── Provenance inheritance (security gate for credentials/history) ─
        // A wide-research slot is spawned from the parent's turn — the slot
        // prompt is constructed from parent-conversation context (potentially
        // tool-fetched, prompt-injectable content). Calling `svc.send` without
        // an explicit provenance defaults to `.userChat`, which would let a
        // slot spawned from a tool-driven turn reach `credentials_*` /
        // `history_read` tools — bypassing the gate the parent's
        // `currentTurnProvenance` was supposed to enforce. Inherit the parent
        // router's provenance and demote `.userChat` to `.toolResult` so the
        // gate applies transitively across up to 32 parallel slots.
        let inheritedProvenance: InputProvenance =
            parentRouter.currentTurnProvenance.canAuthorizeCredentialsAccess
            ? .toolResult
            : parentRouter.currentTurnProvenance
        do {
            try await svc.send(
                userText: prompt,
                conversation: &localConversation,
                provenance: inheritedProvenance
            )
        } catch {
            return WideSlotResult(
                slotIndex: slotIndex,
                label: label,
                prompt: prompt,
                slotID: slotID,
                answer: "",
                durationSeconds: Date().timeIntervalSince(start),
                error: error.localizedDescription
            )
        }

        let answer = localConversation.messages
            .reversed()
            .first(where: { $0.role == .assistant && !$0.text.trimmedBiscuitsValue.isEmpty })?
            .text ?? ""

        return WideSlotResult(
            slotIndex: slotIndex,
            label: label,
            prompt: prompt,
            slotID: slotID,
            answer: answer,
            durationSeconds: Date().timeIntervalSince(start),
            error: answer.isEmpty ? "slot produced no text" : nil
        )
    }

    // MARK: - Merge step

    /// Build a merge prompt out of every successful slot answer + scratchpad
    /// contents and ask a fresh utility completion to synthesize one cited
    /// answer. The merge service is built like a slot's service but with no
    /// tool router (the merge call is pure text-in / text-out) and no event
    /// tag — the merge LLM call shows up in the activity panel as a normal
    /// `apiCall` event for the parent conversation.
    private func runMergeStep(
        originalPrompt: String,
        slotResults: [WideSlotResult],
        scratchpadEntries: [String]
    ) async -> String? {
        let mergeRouter = AssistantToolRouter(settingsStore: settingsStore)
        let mergeService = AssistantService(
            settingsStore: settingsStore,
            toolRouter: mergeRouter,
            session: session,
            oauthManager: oauthManager
        )
        mergeService.apiGateway = apiGateway
        mergeService.eventStore = eventStore
        mergeService.costGovernor = costGovernor

        var sections: [String] = []
        sections.append("ORIGINAL QUESTION:\n\(originalPrompt)")
        sections.append("---")
        sections.append("Below are the independent investigations from \(slotResults.count) parallel sub-agents. Each ran in a fresh context with no memory of the others. Synthesize them into one unified answer with citations to the source slots (e.g. \"per slot 3\"). Call out where slots agreed, where they disagreed, and what the strongest evidence pointed to. End with a short overall recommendation if the question called for one.")
        for slot in slotResults {
            if slot.didSucceed {
                sections.append("--- SLOT \(slot.slotIndex + 1) (\(slot.label)) ---\n\(slot.answer)")
            } else {
                sections.append("--- SLOT \(slot.slotIndex + 1) (\(slot.label)) — FAILED: \(slot.error ?? "?") ---")
            }
        }
        if !scratchpadEntries.isEmpty {
            sections.append("--- SHARED SCRATCHPAD (write-only buffer slots dropped notes into) ---")
            for line in scratchpadEntries {
                sections.append(line)
            }
        }
        let user = sections.joined(separator: "\n\n")

        let system = "You are a senior research synthesizer. You receive a set of independent investigations from parallel sub-agents and merge them into one well-cited answer. Cite slots by number. Prefer concrete evidence over hand-waving. If the slots disagree, surface the disagreement instead of papering over it."

        return await mergeService.utilityCompletion(system: system, user: user)
    }
}

// MARK: - WideScratchpadTool

/// Write-only scratchpad tool exposed inside a slot's restricted router.
/// Slots can append notes for the merge step but cannot read what other slots
/// have written — and the merge step itself bypasses this tool entirely,
/// reading the buffer directly off the runner.
@MainActor
final class WideScratchpadTool: AgentToolProvider {
    let appID: String
    let providedToolNames = ["wide_scratchpad_append"]
    let toolVersion = "1.0.0"

    private weak var runner: WideResearchRunner?
    private let callID: String
    private let slotIndex: Int

    init(runner: WideResearchRunner, callID: String, slotIndex: Int) {
        self.runner = runner
        self.callID = callID
        self.slotIndex = slotIndex
        // Per-slot appID so each slot's router carries its own provider entry
        // (the registry is keyed by appID).
        self.appID = "wide_scratchpad_\(slotIndex)"
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let schema = MCPToolHelper.schema(
            properties: [
                "text": MCPToolHelper.stringProp(
                    "Short note (max ~2000 chars) for the merge step. Other slots cannot read this — only the final synthesizer will see it. Use it to flag findings the parent should weight heavily."
                )
            ],
            required: ["text"]
        )
        return [
            MCPToolHelper.tool(
                name: "wide_scratchpad_append",
                description: "Append a note to the wide-research shared scratchpad. Write-only: other parallel slots cannot read your note, but the final merge step will see it.",
                schema: schema,
                format: format
            )
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        guard let text = input.parameters["text"]?.stringValue, !text.trimmedBiscuitsValue.isEmpty else {
            return .failure(
                .permanent("Missing required parameter: 'text'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        runner?.appendScratchpad(callID: callID, slotIndex: slotIndex, text: text)
        return .success(
            .text("Note appended to shared scratchpad. The merge step will see it."),
            metadata: .measured(start: start, toolVersion: toolVersion)
        )
    }

    func describeToolCall(_ call: ToolCall) -> String {
        "Append to wide-research scratchpad"
    }

    func isReadOnly(_ toolName: String) -> Bool { false }
}

// MARK: - WideResearchTool

/// Exposes the `wide_research` tool to the parent agent. Calling it spawns a
/// fanout of sub-agents via `WideResearchRunner` and returns the merged answer
/// with a per-slot summary appended for traceability.
@MainActor
final class WideResearchTool: AgentToolProvider {
    let appID = "agent_wide_research"
    let providedToolNames = ["wide_research"]
    let toolVersion = "1.0.0"

    private let runner: WideResearchRunner
    /// Resolved at execute-time so the slot events back-link to the active
    /// conversation/message instead of the throwaway sub-conversation.
    weak var chatViewModel: ChatViewModel?

    init(runner: WideResearchRunner) {
        self.runner = runner
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let schema = MCPToolHelper.schema(
            properties: [
                "prompt": MCPToolHelper.stringProp(
                    "The research question or task. Each parallel sub-agent will see this prompt with a per-slot focus hint appended. Be specific — sub-agents have no memory of this conversation."
                ),
                "fanout": MCPToolHelper.intProp(
                    "Number of parallel sub-agents to spawn. Default 8, max \(WideResearchRunner.maxFanout). Overridden by the length of `focus` when that array is non-empty."
                ),
                "focus": [
                    "type": "array",
                    "items": ["type": "string"],
                    "description": "Optional per-slot angles. If you provide N entries, exactly N sub-agents run, each told to focus on its angle (e.g. ['library X', 'library Y', 'library Z'])."
                ],
                "tool_allowlist": [
                    "type": "array",
                    "items": ["type": "string"],
                    "description": "Optional list of tools each sub-agent may call. Must be a subset of your own tools. Defaults to a read-only research set (web_search, browser_*, files_read, etc.)."
                ],
                "max_turns_per_slot": MCPToolHelper.intProp(
                    "Maximum inner model→tool→model iterations per slot. Default \(WideResearchRunner.defaultMaxTurnsPerSlot), max \(WideResearchRunner.maxTurnsPerSlot)."
                ),
                "budget_usd": [
                    "type": "number",
                    "description": "Optional hard cap on this wide call's spend in USD. Pre-flight check rejects the call if the conservative estimate exceeds the cap."
                ],
                "shared_scratchpad": MCPToolHelper.boolProp(
                    "When true, slots can call `wide_scratchpad_append` to drop notes that only the final merge step (not other slots) will see. Default false."
                )
            ],
            required: ["prompt"]
        )
        return [
            MCPToolHelper.tool(
                name: "wide_research",
                description: "Spawn many isolated sub-agents in PARALLEL, each investigating one angle of the same question, then merge their answers into one cited synthesis. Use this when comparing N alternatives, gathering many independent data points, or running breadth-first research that would burn too many sequential turns. Each slot has a fresh context with no memory of this conversation, so its prompt must stand alone. Returns the merged answer plus a summary of each slot's contribution.",
                schema: schema,
                format: format
            )
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        guard let prompt = input.parameters["prompt"]?.stringValue, !prompt.trimmedBiscuitsValue.isEmpty else {
            return .failure(
                .permanent("Missing required parameter: 'prompt'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        let fanout = input.parameters["fanout"]?.intValue ?? WideResearchRunner.defaultFanout
        let focus = input.parameters["focus"]?.arrayValue?.compactMap(\.stringValue)
        let allowlist = input.parameters["tool_allowlist"]?.arrayValue?.compactMap(\.stringValue)
        let maxTurns = input.parameters["max_turns_per_slot"]?.intValue ?? WideResearchRunner.defaultMaxTurnsPerSlot
        let budget = input.parameters["budget_usd"]?.doubleValue
        let scratchpad = input.parameters["shared_scratchpad"]?.boolValue ?? false

        // Resolve parent IDs for back-linking. The tool-call id is threaded
        // through `__parent_tool_call_id__` (stamped by `execute(_:)` below) so
        // the runner can match it against the active assistant message.
        let parentToolCallID = input.parameters["__parent_tool_call_id__"]?.stringValue
            ?? UUID().uuidString
        let parentConvID = chatViewModel?.activeConversation?.id.uuidString
        let parentMsgID = chatViewModel?.activeConversation?.messages
            .reversed()
            .first(where: { msg in
                msg.role == .assistant && (msg.toolCalls?.contains(where: { $0.id == parentToolCallID }) ?? false)
            })?
            .id.uuidString

        do {
            let result = try await runner.runWide(
                prompt: prompt,
                fanout: fanout,
                focus: focus,
                toolAllowlist: allowlist,
                maxTurnsPerSlot: maxTurns,
                budgetUSD: budget,
                sharedScratchpad: scratchpad,
                parentToolCallID: parentToolCallID,
                parentConversationID: parentConvID,
                parentMessageID: parentMsgID
            )
            return .success(
                .text(formatResult(result)),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        } catch let err as WideResearchError {
            return .failure(
                .permanent(err.errorDescription ?? "wide_research failed"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        } catch {
            return .failure(
                .permanent("wide_research failed: \(error.localizedDescription)"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
    }

    /// Override the protocol default so we can stamp the parent tool-call id
    /// onto the params dict before `executeStandard` reads it.
    func execute(_ call: ToolCall) async -> ToolResultPayload {
        var params = call.arguments
        params["__parent_tool_call_id__"] = .string(call.id)
        let input = AgentToolInput(toolName: call.name, parameters: params, context: .empty)
        let output = await executeStandard(input)
        if output.success {
            return ToolResultPayload(toolCallID: call.id, content: output.data.asText, isError: false)
        }
        return ToolResultPayload(
            toolCallID: call.id,
            content: output.error?.message ?? "wide_research failed",
            isError: true
        )
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let fanout = call.arguments["fanout"]?.intValue ?? WideResearchRunner.defaultFanout
        let focusCount = call.arguments["focus"]?.arrayValue?.count ?? 0
        let resolved = focusCount > 0 ? focusCount : fanout
        return "Wide research (×\(resolved))"
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // Like `task`, the dispatcher itself doesn't mutate state — only the
        // inner tools each slot may call do, and they go through the matrix
        // individually.
        true
    }

    // MARK: - Result formatting

    /// Render a `WideResult` for the parent model. Leads with the merged
    /// synthesis (the thing the parent should actually use) and follows with a
    /// per-slot trailer so the parent can cite specific findings or notice that
    /// a slot failed.
    private func formatResult(_ result: WideResult) -> String {
        var lines: [String] = []
        if !result.merged.isEmpty {
            lines.append("MERGED SYNTHESIS:")
            lines.append(result.merged)
        } else {
            lines.append("MERGED SYNTHESIS: (merge step produced no text — see slot summaries below)")
        }
        lines.append("")
        lines.append("--- PER-SLOT SUMMARY ---")
        for slot in result.slots {
            let header = "Slot \(slot.slotIndex + 1) — \(slot.label) (\(String(format: "%.1fs", slot.durationSeconds)))"
            if slot.didSucceed {
                let preview = slot.answer.count > 600
                    ? String(slot.answer.prefix(600)) + "…"
                    : slot.answer
                lines.append(header)
                lines.append(preview)
            } else {
                lines.append("\(header) — FAILED: \(slot.error ?? "no answer")")
            }
            lines.append("")
        }
        if !result.sharedScratchpad.isEmpty {
            lines.append("--- SHARED SCRATCHPAD (\(result.sharedScratchpad.count) lines) ---")
            for line in result.sharedScratchpad {
                lines.append(line)
            }
        }
        if result.estimatedCostUSD > 0 {
            lines.append("")
            lines.append(String(format: "(wide_research cost: %@)", result.estimatedCostUSD.biscuitsCostString))
        }
        return lines.joined(separator: "\n")
    }
}
