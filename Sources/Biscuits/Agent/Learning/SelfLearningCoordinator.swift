import Foundation

// MARK: - Self-Learning Coordinator
//
// Phase 7 of the Self-Learning Loop. Single entry point that orchestrates the
// entire SLL cycle. Registered in AppCoordinator like other subsystems.
//
// Conforms to AssistantServiceDelegate so it receives post-turn hooks.
// All learning runs async after the task completes -- never blocks the user.
//
// The loop (runs automatically after every task):
//   1. DETECT  -- Should we learn from this task? (SelfLearningTrigger)
//   2. MONITOR -- Record metrics for skills that were used (SkillHealthMonitor)
//   3. EVOLVE  -- FIX broken skills or CAPTURE new ones (SkillEvolver / SkillReflector)
//   4. VALIDATE -- Only persist if it passes the gate (SkillValidator)
//   5. INJECT  -- Update backtrack lessons in system prompt

@MainActor
final class SelfLearningCoordinator: ObservableObject {
    let trigger: SelfLearningTrigger
    let reflector: SkillReflector
    let validator: SkillValidator
    let retriever: SkillRetriever
    let evolver: SkillEvolver
    let healthMonitor: SkillHealthMonitor
    private let skillStore: SkillStore
    private let skillEngine: SkillEngine?
    private let lessonsStore: BacktrackLessonsStore
    private let vectorStore: MemoryVectorStore?

    /// Whether the SLL is currently processing a learning cycle.
    @Published private(set) var isLearning: Bool = false
    /// Last learning activity description for UI display.
    @Published private(set) var lastActivity: String = ""
    /// Total skills captured by the SLL across all sessions.
    @Published private(set) var totalSkillsCaptured: Int = 0

    // Per-turn buffer. The post-turn delegate hook stores the most recent turn
    // here instead of running the full SLL cycle inline. `runIdleCycle()` (called
    // by `IdleLearningScheduler` after 30+ min idle and once every N days) drains
    // this buffer through the real learning pipeline.
    //
    // 2026-05-13 (M-X.2 follow-up): the buffer is now a `[UUID: PendingTurn]`
    // keyed by conversation ID rather than four single slots so concurrent
    // multi-session turns don't overwrite each other before the idle drain.
    // Single-session behaviour is preserved exactly — one conversation ID
    // means one bucket means "last turn of that conversation wins", same as
    // the pre-existing single-slot semantics. Each `runIdleCycle()` drains
    // every bucket sequentially through the same learning pipeline.
    // Bounded indirectly by the chat UI: each conversation contributes at
    // most one bucket regardless of turn count, so the dictionary's worst-
    // case size is the number of distinct conversations the user has touched
    // since the last idle drain (in practice ≤ multi-session concurrency cap).
    fileprivate struct PendingTurn {
        let conversation: [AssistantMessage]
        let toolCalls: [ToolCallRecord]
        let outcome: TaskOutcome
        let skillsUsed: [UUID]
    }
    private var pendingTurns: [UUID: PendingTurn] = [:]

    init(trigger: SelfLearningTrigger,
         reflector: SkillReflector,
         validator: SkillValidator,
         retriever: SkillRetriever,
         evolver: SkillEvolver,
         healthMonitor: SkillHealthMonitor,
         skillStore: SkillStore,
         skillEngine: SkillEngine?,
         lessonsStore: BacktrackLessonsStore,
         vectorStore: MemoryVectorStore?) {
        self.trigger = trigger
        self.reflector = reflector
        self.validator = validator
        self.retriever = retriever
        self.evolver = evolver
        self.healthMonitor = healthMonitor
        self.skillStore = skillStore
        self.skillEngine = skillEngine
        self.lessonsStore = lessonsStore
        self.vectorStore = vectorStore

        // Wire health monitor callbacks
        healthMonitor.onDegradationDetected = { [weak self] skillID, context in
            _ = await self?.evolver.fix(skillID: skillID, failureContext: context, executionTrace: [])
        }
        healthMonitor.onTriggerOptimizationNeeded = { [weak self] skillID in
            // Trigger optimization: derive a better description for the skill
            // so the retriever's similarity search is more accurate. Uses the
            // SkillEvolver's derive mode to refine the trigger/description.
            _ = await self?.evolver.derive(
                parentSkillID: skillID,
                contextDifference: "Optimize trigger description — this skill is frequently retrieved but ignored by the agent, suggesting its trigger description does not accurately reflect its applicability.",
                executionTrace: []
            )
        }

        // NOTE: previously this init kicked off `Task { await retriever.buildCatalog() ... }`
        // and `Task { await healthMonitor.runHealthCheck() }`. Both have been moved into
        // `runIdleCycle()` so app launch / first-message latency isn't paid for them and
        // they only run when the app has been idle long enough to absorb the cost.
    }

    // MARK: - Post-Task Hook (called by AssistantService delegate)

    /// Internal entry point that actually runs the SLL cycle. Called by
    /// `runIdleCycle()` from the idle scheduler — NOT per-turn anymore.
    /// Wrapped in `BiscuitsGuard.safeTry` so a thrown error (JSON parse fail,
    /// LLM timeout, skill validation error) is logged and swallowed instead of
    /// bubbling into the main actor's unhandled-error reporter.
    func onTaskCompleted(
        conversation: [AssistantMessage],
        toolCalls: [ToolCallRecord],
        outcome: TaskOutcome,
        skillsUsed: [UUID]
    ) async {
        self.isLearning = true
        defer { self.isLearning = false }

        await BiscuitsGuard.safeTry("sll.runLearningCycle") {
            await self.runLearningCycle(
                conversation: conversation,
                toolCalls: toolCalls,
                outcome: outcome,
                skillsUsed: skillsUsed
            )
        }
    }

    // MARK: - Idle Cycle (called by IdleLearningScheduler)

    /// Drain the per-turn buffer through the full SLL pipeline. Called by
    /// `IdleLearningScheduler` after the app has been idle for 30+ minutes AND
    /// the configured idle interval (default 7 days) has elapsed.
    /// Also runs the (previously per-init) catalog rebuild and skill health
    /// check, both of which were moved out of `init` to keep launch fast.
    func runIdleCycle() async {
        // Rebuild catalog (was in init).
        let catalog = await retriever.buildCatalog()
        if !catalog.isEmpty {
            SystemPromptBuilder.setSkillCatalogBlock(catalog)
        }

        // Run skill health check (was in init).
        await healthMonitor.runHealthCheck()

        // Drain every per-conversation bucket sequentially. Snapshot the
        // dictionary first and clear immediately so a `turnCompletedFor`
        // call arriving while the pipeline is awaiting an LLM round-trip
        // can deposit a fresh bucket without us double-processing what we
        // already pulled. The loop runs the same pipeline `onTaskCompleted`
        // would have under single-session, once per bucket.
        let toDrain = pendingTurns
        pendingTurns.removeAll(keepingCapacity: true)
        if toDrain.isEmpty { return }

        for (_, pending) in toDrain {
            await onTaskCompleted(
                conversation: pending.conversation,
                toolCalls: pending.toolCalls,
                outcome: pending.outcome,
                skillsUsed: pending.skillsUsed
            )
        }
    }

    // MARK: - Learning Cycle

    private func runLearningCycle(
        conversation: [AssistantMessage],
        toolCalls: [ToolCallRecord],
        outcome: TaskOutcome,
        skillsUsed: [UUID]
    ) async {
        // STEP 2 (must run FIRST, before any early-exit): MONITOR -- Record
        // metrics for every skill that was used this turn, regardless of
        // whether a learning trigger fires below. Health tracking is the
        // closed-loop input for degradation detection and FIX-mode
        // evolution (Phase 6); previously the record loop was placed AFTER
        // the `guard let decision` early-exit, so `totalApplications` was
        // only incremented on the minority of turns where a learning
        // trigger fired — leaving `isEffective` / `isDegraded` /
        // `degradationStreak` permanently zero for any skill used on a
        // normal routine task, and resurrecting the dead-letter class that
        // fix #60 was supposed to close.
        for skillID in skillsUsed {
            healthMonitor.recordApplication(skillID: skillID, outcome: outcome)
        }

        // STEP 1: DETECT -- Should we learn from this task?
        guard let decision = trigger.evaluate(
            conversation: conversation,
            toolCalls: toolCalls,
            taskOutcome: outcome
        ) else { return }

        let signalNames = decision.signals.map(\.rawValue).joined(separator: ", ")
        BiscuitsLog.learning.info("SLL triggers fired: \(signalNames)")
        lastActivity = "Triggers: \(signalNames)"

        // STEP 3: EVOLVE or AUTHOR -- Based on outcome + skill involvement
        if outcome == .failure, let failedSkillID = skillsUsed.first {
            // Task failed with a skill -- try to FIX the skill
            lastActivity = "Fixing degraded skill..."
            if let fixed = await evolver.fix(
                skillID: failedSkillID,
                failureContext: extractFailureContext(conversation),
                executionTrace: toolCalls
            ) {
                lastActivity = "Fixed: \(fixed.name) v\(fixed.version)"
                retriever.invalidateCatalog()
                await rebuildCatalog()
            }
        } else if outcome == .success {
            // Task succeeded -- check if we should CAPTURE a new skill
            lastActivity = "Reflecting on task..."
            // BUG FIX (credentials redaction): `decision.userPrompt` is the
            // raw first user message and `decision.toolSequence` carries
            // raw tool args/output. Both flow straight into the reflection
            // LLM prompt and the LLM's response becomes a persisted
            // SKILL.md body. The transcript path is already scrubbed by
            // `buildTranscript`; the decision must be scrubbed in lockstep
            // before reaching the reflector. Without this, a user message
            // like "use my OpenAI key sk-..." leaks verbatim into a
            // world-readable skill body. Mirrors the patterns used by
            // `ConversationExporter.scrubSensitiveContent` and the
            // coordinator's per-message redaction in
            // `renderMessageTextRedacted`.
            let touchedCreds = Self.conversationTouchedCredentials(conversation)
            let redactedDecision = Self.redactDecisionForLLM(
                decision,
                conversationTouchedCredentials: touchedCreds
            )
            let candidate = await reflector.reflect(
                decision: redactedDecision,
                conversationContext: buildTranscript(conversation)
            )

            if let candidate {
                // STEP 4: VALIDATE -- Only persist if it passes the gate
                lastActivity = "Validating candidate: \(candidate.manifest.name)"
                let result = await validator.validate(candidate)

                switch result {
                case .approved(let manifest, let body):
                    await persistSkill(manifest: manifest, body: body, testCases: candidate.testCases)
                    lastActivity = "Captured: \(manifest.name)"
                    totalSkillsCaptured += 1

                case .needsRevision(let feedback):
                    // One retry with feedback
                    lastActivity = "Revising: \(candidate.manifest.name)"
                    if let revised = await reflector.revise(candidate, feedback: feedback) {
                        let retryResult = await validator.validate(revised)
                        if case .approved(let m, let b) = retryResult {
                            await persistSkill(manifest: m, body: b, testCases: revised.testCases)
                            lastActivity = "Captured (revised): \(m.name)"
                            totalSkillsCaptured += 1
                        }
                    }

                case .rejected(let reason):
                    BiscuitsLog.learning.info("Skill rejected: \(reason)")
                    lastActivity = "Rejected: \(reason.prefix(50))"
                }
            }
        }

        // STEP 5 (removed): backtrack lessons are no longer injected into every
        // system prompt — the per-turn injection bloated the prompt and was one
        // of the systems contributing to the white-screen regression. Lessons
        // are still captured by `BacktrackLessonsStore` and read by tooling that
        // explicitly asks for them; they just don't auto-inject anymore.
        _ = lessonsStore
    }

    // MARK: - Skill Persistence

    private func persistSkill(manifest: SkillManifest, body: String, testCases: [SkillTestCase]) async {
        do {
            try await skillStore.save(manifest: manifest, body: body)

            if !testCases.isEmpty {
                try await skillStore.saveTestCases(skillID: manifest.id, cases: testCases)
            }

            await skillEngine?.deploySkill(manifest: manifest)

            // Embed in vector store for future semantic retrieval
            if let vectorStore {
                let embeddingText = "\(manifest.triggerDescription) \(manifest.description)"
                try? vectorStore.storeEmbedding(sourceID: manifest.id, sourceType: "skill", text: embeddingText)
            }

            retriever.invalidateCatalog()
            await rebuildCatalog()

            BiscuitsLog.learning.info("Skill captured and deployed: \(manifest.name) v\(manifest.version)")
        } catch {
            BiscuitsLog.learning.error("Failed to persist skill: \(error.localizedDescription)")
        }
    }

    private func rebuildCatalog() async {
        let catalog = await retriever.buildCatalog()
        SystemPromptBuilder.setSkillCatalogBlock(catalog)
    }

    // MARK: - Retrieval (called per-message by AssistantService)

    /// Retrieve and inject relevant skills for the current user message.
    func retrieveSkillsForMessage(_ message: String) async {
        let result = await retriever.retrieveForMessage(message)

        // Update static catalog
        SystemPromptBuilder.setSkillCatalogBlock(result.catalogBlock)

        // Update dynamic top-skill block
        SystemPromptBuilder.setTopSkillBlock(result.topSkillBlock)

        if let similarity = result.retrievalMetadata.topSimilarity, similarity > 0 {
            BiscuitsLog.learning.info("Skill retrieval: top match similarity \(String(format: "%.2f", similarity)), \(result.retrievalMetadata.matchCount) matches")
        }
    }

    // MARK: - Helpers

    private func extractFailureContext(_ conversation: [AssistantMessage]) -> String {
        // Extract the last few messages that indicate failure
        let relevant = conversation.suffix(6)
        let toolNameByCallID = Self.buildToolNameByCallIDMap(conversation)
        let touchedCreds = Self.conversationTouchedCredentials(conversation)
        return relevant.map { msg in
            let role = msg.role == .user ? "User" : (msg.role == .assistant ? "Assistant" : "Tool")
            return "[\(role)] \(Self.renderMessageTextRedacted(msg, toolNameByCallID: toolNameByCallID, conversationTouchedCredentials: touchedCreds, cap: 200))"
        }.joined(separator: "\n")
    }

    private func buildTranscript(_ conversation: [AssistantMessage]) -> String {
        let toolNameByCallID = Self.buildToolNameByCallIDMap(conversation)
        let touchedCreds = Self.conversationTouchedCredentials(conversation)
        return conversation.suffix(10).map { msg in
            let role = msg.role == .user ? "User" : (msg.role == .assistant ? "Assistant" : "Tool")
            return "[\(role)] \(Self.renderMessageTextRedacted(msg, toolNameByCallID: toolNameByCallID, conversationTouchedCredentials: touchedCreds, cap: 300))"
        }.joined(separator: "\n")
    }

    /// Build a toolCallID -> toolName map by walking assistant messages for
    /// their tool_use blocks. Tool-role messages carry `msg.toolResult.toolCallID`
    /// but NOT the tool name — the name must be looked up from the assistant
    /// message that emitted the call.
    private static func buildToolNameByCallIDMap(_ conversation: [AssistantMessage]) -> [String: String] {
        var map: [String: String] = [:]
        for msg in conversation {
            guard let calls = msg.toolCalls else { continue }
            for call in calls {
                map[call.id] = call.name
            }
        }
        return map
    }

    /// Render an AssistantMessage.text for inclusion in a learning prompt,
    /// redacting the body when the message is a tool result whose call was
    /// a credentials-gated tool. The reflection / fix / derive prompts feed
    /// an LLM whose output becomes a SKILL.md body persisted to disk AND
    /// replayed into every future turn's system prompt — leaking even a
    /// 300-char prefix of a decrypted credentials_read result here carries
    /// an API key or TOTP seed verbatim into a world-readable skill body.
    /// Same threat model as fixes #98 / #99 / #104 / #111 / #150.
    ///
    /// BUG FIX (audit 28, HIGH): the tool-role-only redaction missed the
    /// most common echo path — an assistant message that just called
    /// `credentials_read` and then paraphrases the secret in its NL reply
    /// ("I'll use the token sk-... to call the API"). That assistant text
    /// flows into the reflection prompt unredacted and the LLM's paraphrased
    /// output lands in a persisted SKILL.md body. Same posture
    /// `ConversationExporter.scrubSensitiveContent` already holds: when ANY
    /// non-error credentials-gated tool fired in the conversation,
    /// conservatively redact non-tool-role messages whose text matches a
    /// sensitive pattern.
    private static func renderMessageTextRedacted(
        _ msg: AssistantMessage,
        toolNameByCallID: [String: String],
        conversationTouchedCredentials: Bool,
        cap: Int
    ) -> String {
        // BUG FIX: redact credentials-gated tool results regardless of
        // success/error. An error result from `credentials_read` /
        // `credentials_write` routinely echoes the input secret in its
        // error string ("Decryption failed for key 'sk-...'"), and the
        // reflection LLM's persisted SKILL.md body must not carry it.
        if msg.role == .tool,
           let result = msg.toolResult,
           let toolName = toolNameByCallID[result.toolCallID],
           AssistantToolRouter.isCredentialsGatedTool(toolName) {
            return "[REDACTED — credentials-gated tool output]"
        }
        // Assistant/user-role echoes after a credentials-gated tool call.
        // Match `ConversationExporter.scrubSensitiveContent` patterns so
        // the SLL persistence path can't leak via a path the export path
        // already closes.
        if conversationTouchedCredentials, msg.role != .tool, !msg.text.isEmpty {
            return Redactor.scrubOrRedactSensitiveText(
                String(msg.text.prefix(cap)),
                replacement: "[REDACTED — assistant text echoed after credentials-gated tool call]"
            )
        }
        return Redactor.scrub(String(msg.text.prefix(cap)))
    }

    /// Returns true when any non-error credentials-gated tool call appears
    /// in the conversation. Used to gate assistant-text scrubbing in
    /// `renderMessageTextRedacted`.
    private static func conversationTouchedCredentials(_ conversation: [AssistantMessage]) -> Bool {
        // We can't see per-call success/error here without joining against
        // tool-role results; conservatively treat "the call was issued at
        // all" as the trigger. False positives only redact assistant text
        // matching a sensitive pattern, which is safe.
        for msg in conversation {
            for call in msg.toolCalls ?? [] {
                if AssistantToolRouter.isCredentialsGatedTool(call.name) {
                    return true
                }
            }
        }
        return false
    }

    /// Redact a `SelfLearningDecision` before it reaches the reflection LLM.
    /// Closes two leak channels:
    ///   1. `userPrompt` (raw first user message) — scrubbed using the same
    ///      sensitive-pattern list as the transcript scrubber when the
    ///      conversation touched a credentials-gated tool.
    ///   2. `toolSequence` (raw ToolCallRecord args/output) — credentials-
    ///      gated calls have their args/output collapsed to a placeholder.
    ///      Matches `SkillReflector.buildTraceDescription` and the same
    ///      redaction in `SkillEvolver`.
    fileprivate static func redactDecisionForLLM(
        _ decision: SelfLearningDecision,
        conversationTouchedCredentials touchedCreds: Bool
    ) -> SelfLearningDecision {
        // Scrub userPrompt only when the conversation actually touched
        // credentials and the prompt body matches a sensitive marker — same
        // gate `renderMessageTextRedacted` applies to user/assistant text.
        let scrubbedPrompt = touchedCreds
            ? Redactor.scrubOrRedactSensitiveText(
                decision.userPrompt,
                replacement: "[REDACTED — user message echoed before credentials-gated tool call]"
            )
            : Redactor.scrub(decision.userPrompt)

        // Scrub credentials-gated tool records so neither args nor output
        // reach the LLM. Replace with a synthetic record that preserves the
        // tool name and error flag (the reflector keys decisions on those)
        // but drops every byte of secret material.
        let scrubbedSequence: [ToolCallRecord] = decision.toolSequence.map { call in
            if AssistantToolRouter.isCredentialsGatedTool(call.toolName) {
                return ToolCallRecord(
                    toolName: call.toolName,
                    arguments: [:],
                    output: "[REDACTED — credentials-gated tool]",
                    isError: call.isError,
                    durationMs: call.durationMs,
                    timestamp: call.timestamp
                )
            }
            return ToolCallRecord(
                toolName: call.toolName,
                arguments: call.arguments.mapValues {
                    Redactor.scrubOrRedactSensitiveText(
                        $0,
                        replacement: "[REDACTED — possible secret in tool argument]"
                    )
                },
                output: Redactor.scrubOrRedactSensitiveText(
                    call.output,
                    replacement: "[REDACTED — possible secret in tool output]"
                ),
                isError: call.isError,
                durationMs: call.durationMs,
                timestamp: call.timestamp
            )
        }

        return SelfLearningDecision(
            signals: decision.signals,
            toolSequence: scrubbedSequence,
            userPrompt: scrubbedPrompt,
            taskOutcome: decision.taskOutcome,
            errorRecoveryPath: decision.errorRecoveryPath
        )
    }
}

// MARK: - AssistantServiceDelegate

extension SelfLearningCoordinator: AssistantServiceDelegate {
    // MARK: - Concurrency
    //
    // 2026-05-13 (M-X.2 follow-up, was FIXME): multi-session re-entrancy
    // closed by keying `pendingTurns` on `conversation.id`. Pre-fix, the
    // four single-element slots collapsed every concurrent session's pending
    // state to "last writer wins" and the idle scheduler drained at most
    // one turn even if four sessions had finished work since the previous
    // drain. Now each conversation gets its own bucket; multi-session turns
    // overwrite their OWN bucket each time but never each other's, and
    // `runIdleCycle()` drains all buckets sequentially through the same
    // learning pipeline. Single-session callers see identical behaviour —
    // one conversation, one bucket, last turn of that conversation wins.
    //
    // Per `@MainActor` isolation on the coordinator, every read/write on
    // `pendingTurns` is serialized at the main actor; no extra lock needed.
    func assistantService(_ service: AssistantService, turnCompletedFor conversation: Conversation, userText: String) {
        // Per-turn cost containment: the SLL cycle (reflect, validate, evolve,
        // health monitor) used to fire here on every response — that workload
        // contributed to the white-screen regression because a `Task.detached`
        // ran a multi-LLM-call cycle in parallel with memory ingestion, training
        // miner, and self-critique. We now ONLY buffer the latest turn data;
        // `IdleLearningScheduler` calls `runIdleCycle()` to consume it after the
        // app has been idle long enough.
        //
        // Skill retrieval: fire a lightweight retrieval for the user's message
        // so the SystemPromptBuilder picks up the active skill block for the
        // NEXT turn and so SkillRetriever.currentTurnSkillIDs is populated for
        // the health-monitor record loop below. This was previously removed due
        // to the white-screen regression; restored here because it's cheap
        // (no LLM call — just a vector similarity lookup + static setter) and
        // without it Phase 4 (retrieve) and Phase 6 (monitor) are dead.
        if !userText.isEmpty {
            Task { [weak self] in
                await self?.retrieveSkillsForMessage(userText)
            }
        }

        let toolCalls = extractToolCalls(from: conversation)
        let outcome = determineOutcome(from: conversation)
        let skillsUsed = retriever.consumeTurnSkills()

        pendingTurns[conversation.id] = PendingTurn(
            conversation: conversation.messages,
            toolCalls: toolCalls,
            outcome: outcome,
            skillsUsed: skillsUsed
        )
    }

    private func extractToolCalls(from conversation: Conversation) -> [ToolCallRecord] {
        var records: [ToolCallRecord] = []
        // BUG FIX: the previous implementation mapped tool results to the
        // LAST record in the list, regardless of which call they belonged
        // to. For a sequence like
        //   assistant: [call1, call2, call3]
        //   tool result: call2 (error)
        //   tool result: call3 (success)
        // it would mark call3 as the error instead of call2 — the wrong
        // attribution propagated into SLL's error-recovery trigger and the
        // health monitor's degradation counters.
        // Index by `toolCallID` so results match the call they came from.
        var indexByID: [String: Int] = [:]

        // Walk backwards from the end to find the last user message, then
        // collect all tool calls between it and the end.
        let messages = conversation.messages
        guard let lastUserIdx = messages.lastIndex(where: { $0.role == .user }) else { return [] }

        for i in (lastUserIdx + 1)..<messages.count {
            let msg = messages[i]
            if let calls = msg.toolCalls {
                for call in calls {
                    // BUG FIX: `ToolValue.stringValue` only succeeds for
                    // `.string` — numeric/bool/array/object args silently
                    // collapsed to "" and the reflection LLM saw blank
                    // values for any non-string arg (e.g. `top_k=`,
                    // `wait_seconds=`, `headers=`). Use `.description`
                    // which handles every case.
                    let argsStr = call.arguments.reduce(into: [String: String]()) { dict, pair in
                        dict[pair.key] = pair.value.description
                    }
                    let idx = records.count
                    indexByID[call.id] = idx
                    records.append(ToolCallRecord(
                        toolName: call.name,
                        arguments: argsStr,
                        output: "",
                        isError: false,
                        durationMs: 0,
                        timestamp: msg.timestamp
                    ))
                }
            }
            // Match the tool result back to the specific call that produced
            // it via `toolCallID`. Falls back to "last record" only when the
            // result payload has no ID (older transcripts).
            if msg.role == .tool, let result = msg.toolResult {
                let target: Int?
                if !result.toolCallID.isEmpty, let byID = indexByID[result.toolCallID] {
                    target = byID
                } else {
                    target = records.indices.last
                }
                if let idx = target {
                    let last = records[idx]
                    records[idx] = ToolCallRecord(
                        toolName: last.toolName,
                        arguments: last.arguments,
                        output: String(msg.text.prefix(200)),
                        isError: result.isError,
                        durationMs: last.durationMs,
                        timestamp: last.timestamp
                    )
                }
            }
        }

        return records
    }

    private func determineOutcome(from conversation: Conversation) -> TaskOutcome {
        let messages = conversation.messages
        // Check the last few messages for error indicators
        let lastMessages = messages.suffix(3)

        let hasError = lastMessages.contains { msg in
            if msg.role == .tool, let result = msg.toolResult, result.isError { return true }
            if msg.role == .system && msg.text.localizedCaseInsensitiveContains("error") { return true }
            return false
        }

        // BUG FIX: treat `toolCalls == []` the same as `toolCalls == nil` —
        // the agent's final reply sometimes carries an empty array rather
        // than a nil, and the previous `== nil` check silently miscounted
        // those as "still calling tools", flipping the outcome from .success
        // to .partial (and suppressing skill capture via Phase 2).
        let hasSuccess = lastMessages.contains { msg in
            msg.role == .assistant && !msg.text.isEmpty && (msg.toolCalls?.isEmpty ?? true)
        }

        if hasError && !hasSuccess { return .failure }
        if hasError && hasSuccess { return .partial }
        return .success
    }
}
