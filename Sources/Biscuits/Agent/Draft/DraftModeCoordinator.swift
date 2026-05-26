import Foundation

/// Owns the lifecycle of a Draft Mode turn. The router intercepts mutating
/// tool calls (and the `draft_phase_marker` signal) and forwards them here
/// via `captureToolCall(_:)` / `handlePhaseMarker(name:summary:)`. The
/// coordinator opens a `DraftRun` on the first capture, finalises it when
/// `AssistantService` calls `finalizeTurn()`, and drives playback through
/// `DraftExecutor` when the user approves a phase. Rejection and execution
/// failure both wake the agent for ONE recovery turn through
/// `AssistantService.send(...)` so the model can redraft replacement phases.
///
/// // MARK: - Concurrency
/// `@MainActor`-isolated because every collaborator (`DraftRunStore`,
/// `AssistantToolRouter`, `VMState`, `AssistantService`) is also `@MainActor`.
/// `approve(phaseID:)`, `reject(phaseID:feedback:)`, `approveAll()` are
/// `async` and may be `await`ed from any context; internally they hop onto
/// the main actor. `captureToolCall` / `handlePhaseMarker` / `bindTurn` /
/// `finalizeTurn` are synchronous main-actor-only entry points.
///
/// The coordinator does NOT retain `AssistantService` — it pulls a live
/// reference via the `assistantServiceProvider` closure on every wake so the
/// router/service ownership graph stays one-way (AppCoordinator → service →
/// router → coordinator).
@MainActor
final class DraftModeCoordinator: ObservableObject {

    private let store: DraftRunStore
    private weak var vmState: VMState?
    private weak var toolRouter: AssistantToolRouter?

    /// Resolves the live `AssistantService` for wake-on-error / wake-on-reject
    /// flows. Closure rather than a stored reference so we don't form a retain
    /// cycle with the service (which holds the router, which holds us).
    private let assistantServiceProvider: () -> AssistantService?

    /// Resolves a snapshot of a conversation by id for the wake flows. The
    /// chat view-model owns the live conversation list; this closure is the
    /// indirection that lets the coordinator stay decoupled from the
    /// view-model type. Returns nil when the conversation is unknown.
    private let conversationProvider: (UUID) -> Conversation?

    /// Persists the wake's post-run conversation snapshot. Without this,
    /// the messages the wake produced (the injected system note plus the
    /// agent's redraft response) would live only in `ChatViewModel`'s
    /// streaming-merge mirror — never written to `ConversationStore`, so
    /// they'd vanish on relaunch. AppCoordinator binds this to
    /// `ChatViewModel.saveConversation(_:)` so the wake's history persists
    /// like any other turn.
    private let conversationSink: ((Conversation) -> Void)?

    /// Bound at the top of every send by `ChatViewModel.bindTurn(...)`. Used
    /// when the first mutating tool call lands and we need to open a new
    /// `DraftRun` against the live conversation.
    private(set) var boundConversationID: UUID?
    private(set) var boundUserGoal: String?
    private(set) var boundMessageID: UUID?

    /// True when this turn opened a fresh draft (or appended to an existing
    /// one). `finalizeTurn()` only flips the run to `.awaitingReview` if this
    /// flag is set — so a turn that emits zero mutating calls (read-only
    /// scouting) does not stomp on the previous turn's draft state.
    private var draftOpenedThisTurn: Bool = false

    /// Wake-on-error / wake-on-reject depth guard. Capped at 1 so a wake that
    /// itself fails or gets rejected cannot trigger a second wake; the loop
    /// stops with the failed phase visible in the review card and the user
    /// can decide what to do next.
    private var wakeDepth: Int = 0
    private static let maxWakeDepth: Int = 1

    /// When true, the next observed `.awaitingReview` transition was caused
    /// by the user (e.g. discarding a draft, or `setDraftMode(true)` on
    /// load); the resume banner should NOT pop. AppCoordinator clears this
    /// after the banner decision so the next legitimate awaiting state still
    /// banner-pops.
    var userJustTriggeredDraft: Bool = false

    init(
        store: DraftRunStore,
        vmState: VMState,
        toolRouter: AssistantToolRouter,
        assistantServiceProvider: @escaping () -> AssistantService?,
        conversationProvider: @escaping (UUID) -> Conversation?,
        conversationSink: ((Conversation) -> Void)? = nil
    ) {
        self.store = store
        self.vmState = vmState
        self.toolRouter = toolRouter
        self.assistantServiceProvider = assistantServiceProvider
        self.conversationProvider = conversationProvider
        self.conversationSink = conversationSink
    }

    // MARK: - Turn binding

    /// Called by `ChatViewModel.send()` at the top of every turn so the
    /// coordinator can open a draft against the right conversation when the
    /// first mutating call lands. Idempotent — re-binding overwrites the
    /// previous turn's values, which is fine because `finalizeTurn` runs at
    /// the end of every send and resets the open-this-turn flag.
    func bindTurn(conversationID: UUID, userGoal: String, messageID: UUID?) {
        self.boundConversationID = conversationID
        self.boundUserGoal = userGoal
        self.boundMessageID = messageID
        self.draftOpenedThisTurn = false
        // Reset the banner-suppression flag so the next legitimate
        // `.awaitingReview` transition for a different turn still pops the
        // banner. Set true again inside `ensureDraftOpen` when this turn
        // actually opens a fresh draft (so the user reviewing the draft
        // they're actively watching doesn't get a redundant banner).
        self.userJustTriggeredDraft = false
    }

    /// Called by `AssistantService` right after the tool dispatch loop exits.
    /// Flips the draft to `.awaitingReview` so the chat card and resume
    /// banner know review can begin. No-op when no draft was opened this
    /// turn (read-only scouting turns).
    func finalizeTurn() {
        guard draftOpenedThisTurn else { return }
        draftOpenedThisTurn = false

        guard let run = store.currentDraft, run.status == .drafting else { return }
        store.finalizeDrafting()

        if !userJustTriggeredDraft {
            vmState?.draftResumeBannerShown = true
        }
    }

    // MARK: - Router callbacks

    /// Open a fresh phase in the current draft. If no draft exists yet, open
    /// one against the bound turn so the marker has somewhere to land.
    func handlePhaseMarker(name: String, summary: String) {
        guard isStoreConsistentWithBoundTurn() else {
            BiscuitsLog.assistant.warning(
                "DraftModeCoordinator.handlePhaseMarker: store.currentDraft does not match bound turn; dropping marker to avoid corrupting a different conversation's draft"
            )
            return
        }
        ensureDraftOpen()
        store.startNewPhase(name: name, summary: summary)
        BiscuitsLog.assistant.debug(
            "DraftModeCoordinator: new phase '\(name, privacy: .public)' opened"
        )
    }

    /// Queue a mutating tool call into the current phase. Opens a draft on
    /// the first call of the turn.
    func captureToolCall(_ drafted: DraftToolCall) {
        guard isStoreConsistentWithBoundTurn() else {
            BiscuitsLog.assistant.warning(
                "DraftModeCoordinator.captureToolCall: store.currentDraft does not match bound turn; dropping call to avoid corrupting a different conversation's draft"
            )
            return
        }
        ensureDraftOpen()
        store.appendToolCallToCurrentPhase(drafted, phaseHint: nil)
    }

    /// BUG FIX (audit): if the user switched conversations mid-wake (or
    /// mid-turn), `store.currentDraft` reflects the newly-loaded chat's
    /// draft — NOT the chat whose turn the wake/send was kicked off
    /// against. Writing through the store's mutators in that state would
    /// either corrupt the unrelated chat's draft or — worse — call
    /// `startNewDraft(conversationID: boundConversationID)`, which
    /// overwrites the bound chat's existing on-disk draft file with an
    /// empty replacement (wiping the user's pending phases).
    ///
    /// Returns true when the store is safe to mutate against `bound*`.
    /// Two safe cases:
    ///  - `currentDraft == nil` AND no bound turn (degenerate first turn);
    ///  - `currentDraft.conversationID == boundConversationID` (normal).
    /// Plus a third: no draft yet but a bound turn — that's fine because
    /// `ensureDraftOpen` will create one for the bound conversation.
    private func isStoreConsistentWithBoundTurn() -> Bool {
        guard let bound = boundConversationID else { return false }
        if let existing = store.currentDraft {
            return existing.conversationID == bound
        }
        return true
    }

    // MARK: - User actions

    /// Mark the phase approved, then replay every queued call through the
    /// router. On the first error, wake the agent for ONE recovery turn so
    /// it can propose replacement phases.
    func approve(phaseID: UUID) async {
        guard let run = store.currentDraft,
              let phase = run.phases.first(where: { $0.id == phaseID }) else {
            return
        }
        guard phase.status == .pending else { return }

        store.updatePhaseStatus(phaseID, .approved)
        store.updateRunStatus(.executing)

        guard let router = toolRouter else {
            BiscuitsLog.assistant.error("DraftModeCoordinator.approve: router gone")
            store.updateRunStatus(.failed)
            return
        }

        let executor = DraftExecutor(toolRouter: router, store: store)
        let results = await executor.executePhase(phase)

        // Re-read the phase so we see the status the executor wrote.
        guard let updatedRun = store.currentDraft,
              let updatedPhase = updatedRun.phases.first(where: { $0.id == phaseID }) else {
            return
        }

        if updatedPhase.status == .failed {
            let failedCall = updatedPhase.toolCalls.first(where: { ($0.result?.isError ?? false) })
            let errorContent = failedCall?.result?.content ?? updatedPhase.errorMessage ?? "Unknown error."
            store.updateRunStatus(.failed)
            await wakeAfterFailure(
                phase: updatedPhase,
                failedCallName: failedCall?.name ?? "<unknown>",
                errorContent: errorContent
            )
        } else if remainingPendingPhaseCount(in: updatedRun) > 0 {
            // Drop back into `.awaitingReview` so the next pending phase can
            // be picked up by the user. The run becomes `.completed` only
            // when every phase has reached a terminal state.
            store.updateRunStatus(.awaitingReview)
            _ = results
        } else {
            store.updateRunStatus(.completed)
        }
    }

    /// Mark the phase rejected (with the user's feedback) and wake the agent
    /// for ONE redraft turn.
    func reject(phaseID: UUID, feedback: String?) async {
        guard let run = store.currentDraft,
              let phase = run.phases.first(where: { $0.id == phaseID }) else {
            return
        }
        guard phase.status == .pending else { return }

        store.updatePhaseStatus(phaseID, .rejected, feedback: feedback)
        await wakeAfterRejection(phase: phase, feedback: feedback)
    }

    /// Approve every pending phase in order. Stops on the first failure so
    /// the user can decide what to do with the partial state.
    func approveAll() async {
        guard let run = store.currentDraft else { return }
        let pendingIDs = run.phases.filter { $0.status == .pending }.map(\.id)
        for id in pendingIDs {
            await approve(phaseID: id)
            // Re-read after each approval — wake-on-failure may have flipped
            // the run into `.failed`, in which case we stop walking.
            if store.currentDraft?.status == .failed { return }
        }
    }

    /// Bulk-flip every pending phase to `.rejected` without waking the
    /// agent. Used by the "Reject all" button — the agent stays asleep
    /// until the user types a new prompt.
    func rejectAll() {
        guard let run = store.currentDraft else { return }
        for phase in run.phases where phase.status == .pending {
            store.updatePhaseStatus(phase.id, .rejected)
        }
        // BUG FIX (audit): re-read from the store after the loop. The
        // `run` snapshot was captured BEFORE the loop, so its phases
        // still carry `.pending` even though we just flipped them all to
        // `.rejected`. Counting against the stale snapshot reports a
        // non-zero remaining count and the run never transitions to
        // `.discarded`, leaving an empty review card stuck in
        // `.awaitingReview` forever.
        let updatedRun = store.currentDraft ?? run
        if remainingPendingPhaseCount(in: updatedRun) == 0 {
            store.updateRunStatus(.discarded)
        }
    }

    /// Drop the current draft on disk and clear the in-memory run.
    func discardCurrentDraft() {
        store.discardCurrentDraft()
        vmState?.draftResumeBannerShown = false
        userJustTriggeredDraft = false
    }

    /// Called by `ChatViewModel.selectConversation` BEFORE the new draft is
    /// loaded from disk. Resets `userJustTriggeredDraft` so the resume
    /// banner DOES pop for a loaded draft the user is now returning to (the
    /// flag was true because they finalized the draft on the prior chat
    /// session, and we want a fresh "you have a pending draft" cue on
    /// re-entry).
    func conversationDidChange() {
        userJustTriggeredDraft = false
    }

    // MARK: - Wake flows

    /// Append a `system`-role message to the conversation describing the
    /// failure, then call `assistantService.send(userText: "")` so the agent
    /// can react without the synthetic prompt leaking into the user-visible
    /// turn. The `send` runs with Draft Mode hint still on so any wake
    /// response is itself a draft (replacement phases). Depth-capped at 1.
    private func wakeAfterFailure(
        phase: DraftPhase,
        failedCallName: String,
        errorContent: String
    ) async {
        guard wakeDepth < Self.maxWakeDepth else {
            BiscuitsLog.assistant.warning(
                "DraftModeCoordinator: wake depth exceeded after failure on phase \(phase.id.uuidString, privacy: .public); not waking"
            )
            return
        }
        wakeDepth += 1
        defer { wakeDepth -= 1 }

        let remaining = remainingPhaseNames()
        let remainingClause = remaining.isEmpty
            ? "No further phases were queued."
            : "The remaining queued phases are: \(remaining.joined(separator: "; "))."

        let truncated = errorContent.count > 1024
            ? String(errorContent.prefix(1024)) + "…"
            : errorContent
        let syntheticBody = """
        [Draft execution error] Phase \"\(phase.name)\" failed at tool \(failedCallName): \(truncated). \(remainingClause) Decide whether to redraft replacement phases (emit fresh `\(DraftPhaseMarker.toolName)` markers + replacement mutating tool calls) or stop — if you stop, end the turn with a normal assistant message explaining why.
        """
        await wakeAgent(systemMessageText: syntheticBody)
    }

    private func wakeAfterRejection(phase: DraftPhase, feedback: String?) async {
        guard wakeDepth < Self.maxWakeDepth else {
            BiscuitsLog.assistant.warning(
                "DraftModeCoordinator: wake depth exceeded after rejection on phase \(phase.id.uuidString, privacy: .public); not waking"
            )
            return
        }
        wakeDepth += 1
        defer { wakeDepth -= 1 }

        let toolList = phase.toolCalls.map(\.name).joined(separator: ", ")
        let feedbackClause = feedback?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? "feedback: \(feedback ?? "")"
            : "no specific reason given"
        let remaining = remainingPhaseNames()
        let remainingClause = remaining.isEmpty
            ? "No further phases were queued after the rejected one."
            : "The downstream phases queued after this one are: \(remaining.joined(separator: "; ")). You can keep them, modify them, or drop them by emitting fresh phases in your new draft."

        let syntheticBody = """
        [Draft phase rejected] You drafted phase \"\(phase.name)\" with tools: \(toolList). The user rejected it (\(feedbackClause)). Please redraft this phase using `\(DraftPhaseMarker.toolName)` and emit replacement mutating tool calls. \(remainingClause)
        """
        await wakeAgent(systemMessageText: syntheticBody)
    }

    private func wakeAgent(systemMessageText: String) async {
        guard let assistantService = assistantServiceProvider() else {
            BiscuitsLog.assistant.error("DraftModeCoordinator.wakeAgent: AssistantService unavailable")
            return
        }
        guard let conversationID = boundConversationID,
              let conversation = conversationProvider(conversationID) else {
            BiscuitsLog.assistant.error("DraftModeCoordinator.wakeAgent: bound conversation missing")
            return
        }

        // BUG FIX (audit): reopen the existing draft so wake-emitted tool
        // calls APPEND to it rather than spawning a brand-new draft. By the
        // time we reach the wake, the run is either `.failed` (wake-after-
        // failure) or `.awaitingReview` (wake-after-rejection) — neither
        // matches `ensureDraftOpen`'s `.drafting` reuse gate, so the next
        // `captureToolCall` would call `startNewDraft` and overwrite the
        // existing on-disk file (wiping the user's pending phases A/B/C
        // plus any partial results from approved-but-failed phases). The
        // wake's purpose is to redraft replacement phases INTO the same
        // draft so the user keeps a coherent review timeline; transitioning
        // back to `.drafting` is the minimal change that makes the reuse
        // gate match. Also preset `draftOpenedThisTurn = true` so
        // `finalizeTurn` flips the status back to `.awaitingReview` even
        // when the agent's wake-response emits no mutating calls (a
        // text-only reply must NOT leave the draft stuck in `.drafting`).
        // Plus tag `userJustTriggeredDraft = true` so the resume banner
        // doesn't redundantly pop while the user is actively watching the
        // wake play out — they're already on the review surface.
        var wakeRanInPlace = false
        if let existing = store.currentDraft,
           existing.conversationID == conversationID,
           existing.status != .drafting {
            store.updateRunStatus(.drafting)
            draftOpenedThisTurn = true
            userJustTriggeredDraft = true
            wakeRanInPlace = true
        }

        // Force the prompt-builder + router back to Draft Mode for this
        // wake even if the user toggled it off mid-review. The wake's
        // purpose is to produce a replacement draft, so it must operate
        // under the same rules. We write directly to `vmState.draftMode`
        // (skipping `setDraftMode`) so the activity feed doesn't log a
        // spurious "Draft Mode enabled" entry for the wake. Restored to
        // its pre-wake value in the defer.
        //
        // BUG FIX (audit): also turn Plan Mode OFF for the duration of the
        // wake if it happens to be on (e.g. the user toggled Plan Mode
        // after the draft was finalized). The mutual-exclusion invariant
        // says only one of the two visualization layers is active at a
        // time, and Draft Mode is what the wake needs. Restore both flags
        // in the defer.
        let priorDraftMode = vmState?.draftMode ?? false
        let priorPlanMode = vmState?.planMode ?? false
        SystemPromptBuilder.setDraftModeHint(true)
        SystemPromptBuilder.setPlanModeHint(false)
        if priorDraftMode != true {
            vmState?.draftMode = true
        }
        if priorPlanMode == true {
            vmState?.planMode = false
        }
        defer {
            SystemPromptBuilder.setDraftModeHint(priorDraftMode)
            SystemPromptBuilder.setPlanModeHint(priorPlanMode)
            vmState?.draftMode = priorDraftMode
            vmState?.planMode = priorPlanMode
            // If we transitioned the draft back to `.drafting` for the wake
            // but the wake's `send` neither emitted mutating calls nor
            // finalized for any other reason (defensive: shouldn't happen
            // because `AssistantService.send` always calls `finalizeTurn`,
            // but a future refactor could break that invariant), force a
            // final flip back to `.awaitingReview` so we don't leave the
            // draft stranded in `.drafting`.
            if wakeRanInPlace,
               let run = store.currentDraft,
               run.status == .drafting {
                store.finalizeDrafting()
            }
        }

        var working = conversation
        // BUG FIX (audit): the wake's synthetic body MUST be appended as a
        // user-role message (with `.systemInstruction` provenance), not a
        // system-role message. `ModelRequestBuilder.build{OpenAI,Anthropic,Gemini}Messages`
        // ALL drop `MessageRole.system` entries with `continue` — system
        // messages exist purely for the UI surface (errors, slash-command
        // output). A `role: .system` wake body would never reach the LLM,
        // so the agent would be woken with no idea why and emit a confused
        // empty turn. Routing through `.user + .systemInstruction` matches
        // the same pattern `AssistantService.utilityCompletion` uses for
        // its synthetic-prompt one-shots: the message reaches the model
        // and `provenance: .systemInstruction` keeps the credentials gate
        // closed (`canAuthorizeCredentialsAccess == false`) so the wake
        // cannot reach the vault. The `[Draft execution error] ...` /
        // `[Draft phase rejected] ...` prelude in the body makes the
        // wake's purpose unambiguous to the model.
        working.append(AssistantMessage(role: .user, text: systemMessageText, provenance: .systemInstruction))

        do {
            // skipUserAppend: the synthetic body is appended above so
            // `assistantService.send` should NOT also echo `userText: ""`.
            // The Draft Mode hint stays on so the wake-response is itself
            // a draft. Provenance is `.systemInstruction` to match the
            // synthetic-message provenance — passing `.userChat` would
            // contradict the message's actual origin and weaken the
            // credentials gate.
            try await assistantService.send(
                userText: "",
                conversation: &working,
                skipUserAppend: true,
                provenance: .systemInstruction
            )
        } catch {
            BiscuitsLog.assistant.warning(
                "DraftModeCoordinator.wakeAgent: send failed: \(error.localizedDescription, privacy: .public)"
            )
        }
        // BUG FIX (audit): persist the wake's conversation snapshot.
        // `AssistantService.send`'s delegate stream merges the new messages
        // into `ChatViewModel.activeConversation`, but neither the wake
        // path nor the streaming-merge hook calls `conversationStore.save`
        // — so the wake's history (injected system note + agent redraft
        // response) would be lost on relaunch even though the queued
        // draft tool calls were correctly persisted to `DraftRunStore`.
        // Call the sink unconditionally (success OR failure) because even
        // a partial wake response is worth keeping for context. The sink
        // is fire-and-forget on `ChatViewModel.saveConversation`, so a
        // disk-write failure surfaces through the existing toast pipe.
        conversationSink?(working)
    }

    // MARK: - Helpers

    private func ensureDraftOpen() {
        guard let conversationID = boundConversationID,
              let goal = boundUserGoal else {
            BiscuitsLog.assistant.warning(
                "DraftModeCoordinator.ensureDraftOpen: no bound turn; dropping mutating call"
            )
            return
        }
        // Reuse the existing draft only when it belongs to the same
        // conversation as the in-flight turn. If the user switched
        // conversations between turns, the prior draft is still
        // `.drafting` in memory but conceptually belongs to a different
        // chat; we open a fresh draft for the current conversation.
        if let existing = store.currentDraft,
           existing.status == .drafting,
           existing.conversationID == conversationID {
            draftOpenedThisTurn = true
            return
        }
        userJustTriggeredDraft = true
        store.startNewDraft(
            conversationID: conversationID,
            userGoal: goal,
            messageID: boundMessageID
        )
        draftOpenedThisTurn = true
    }

    private func remainingPendingPhaseCount(in run: DraftRun) -> Int {
        run.phases.filter { $0.status == .pending }.count
    }

    private func remainingPhaseNames() -> [String] {
        guard let run = store.currentDraft else { return [] }
        return run.phases.filter { $0.status == .pending }.map(\.name)
    }
}
