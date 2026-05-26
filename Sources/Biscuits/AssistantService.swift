import Foundation
import Combine
import os

private final class SendCancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var modelTask: Task<AssistantMessage, Error>?
    private var toolTask: Task<ToolResultPayload, Error>?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        let model: Task<AssistantMessage, Error>?
        let tool: Task<ToolResultPayload, Error>?
        lock.lock()
        cancelled = true
        model = modelTask
        tool = toolTask
        lock.unlock()
        model?.cancel()
        tool?.cancel()
    }

    func check() throws {
        if Task.isCancelled || isCancelled {
            throw CancellationError()
        }
    }

    func setModelTask(_ task: Task<AssistantMessage, Error>) {
        let shouldCancel: Bool
        lock.lock()
        shouldCancel = cancelled
        if !cancelled {
            modelTask = task
        }
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func clearModelTask() {
        lock.lock()
        modelTask = nil
        lock.unlock()
    }

    func setToolTask(_ task: Task<ToolResultPayload, Error>) {
        let shouldCancel: Bool
        lock.lock()
        shouldCancel = cancelled
        if !cancelled {
            toolTask = task
        }
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func clearToolTask() {
        lock.lock()
        toolTask = nil
        lock.unlock()
    }
}

@MainActor
final class AssistantService: ObservableObject {
    @Published private(set) var isProcessing = false
    @Published var streamingText: String = ""
    @Published var streamingMetrics: StreamingMetrics?
    /// Cumulative tokens used in the current session (persists after streaming ends so the UI can keep showing it).
    @Published var sessionTokenTotal: Int = 0

    /// Live event stream emitted while a model response is streaming. ChatViewModel
    /// (and any other subscriber) listens here to grow the in-progress assistant
    /// message inside the conversation in place — see `StreamingEvent`.
    let streamingEvents = PassthroughSubject<StreamingEvent, Never>()

    /// Multi-subscriber event delivery. Replaces single-closure callbacks.
    let delegates = MulticastDelegate<AssistantServiceDelegate>()
    /// Description of the current activity (e.g. "Running terminal_run"). Empty when idle.
    @Published var currentActivity: String = ""
    /// Timestamp of the last UI update — used by heartbeat watchdog to detect stuck operations.
    @Published var lastActivityAt: Date = Date()

    /// Number of tool calls that have fired in the current `send(...)` turn.
    /// Reset to 0 at the top of every `send(...)` and incremented after each
    /// tool dispatch inside the model→tool loop. Surfaced for Multi-Session
    /// Mode's progress bar — `MultiSessionManager` subscribes to this so the
    /// per-session card can render `(used / maxLoopsPerSend)` as a coarse
    /// progress estimate when no plan is available. Equally available to any
    /// future caller that wants per-turn tool throughput.
    ///
    /// Note this is the *tool-call* count, not the *loop-iteration* count.
    /// One loop iteration may dispatch multiple tool calls in sequence (the
    /// model can return several `tool_use` blocks in a single response), so
    /// this counter rises faster than `loops` in the inner while loop. The
    /// loop iteration cap is `maxLoopsPerSend`; the tool-call count is a
    /// reasonable proxy for "how much work the agent has done this turn"
    /// and is what the progress bar's tool-count source clamps against.
    @Published private(set) var currentTurnToolCallCount: Int = 0

    private let settingsStore: BiscuitsSettingsStore
    let toolRouter: AssistantToolRouter
    private let session: URLSession
    var oauthManager: OAuthManager?
    var apiGateway: APIGateway?
    var eventStore: AgentEventStore?
    var retrievalEngine: MemoryRetrievalEngine?
    var healingExecutor: SelfHealingExecutor?
    var personaManager: PersonaManager?
    var collaborationManager: CollaborationManager?
    /// Optional reference to the planner-side router. Used at prompt-build time
    /// to auto-prefetch codebase RAG hits for IDE-flavored turns so the planner
    /// can ground its tool selection in the right files / functions before any
    /// tool call is issued. Wired by `AppCoordinator` after the intelligence
    /// bootstrap finishes.
    weak var intelligentRouter: IntelligentToolRouter?
    var pluginManager: PluginManager?
    /// User-installed HTTP custom tools. Their manifests are listed in the system
    /// prompt so the model can discover them in addition to seeing them in the
    /// raw tool definitions list.
    var customToolManager: CustomToolManager?
    /// Compresses old conversation turns into a `[Compacted summary of earlier
    /// conversation]` block when the session token total approaches
    /// `maxTokensPerConversation`. Lets the agent keep working past the token
    /// wall instead of throwing. Driven by `BiscuitsSettings.compactionMode`.
    var contextCompactor: ContextCompactor?
    /// Posts native macOS notifications when chat operations exceed a threshold,
    /// so the user can switch away from the app and still be alerted on completion.
    var notificationManager: LongRunningNotificationManager?
    /// Optional user-profile store (soul.md + memories.md). When set, both files
    /// are injected into the system prompt every turn so cross-platform conversations
    /// share the same persistent memory.
    var userProfileStore: UserProfileStore?
    /// Optional per-project context provider. When a conversation carries a
    /// `projectID`, this closure returns the combined biscuit.md + handoff.md
    /// block that should be injected into the prompt for that turn.
    var projectContextProvider: ((UUID) -> String?)?
    /// Optional per-project activity recorder. When set, every project-scoped
    /// tool call result is mirrored into the project's handoff surface without
    /// depending on the model to remember a checkpoint tool call.
    var projectHandoffActivityRecorder: ((UUID, ToolCall, ToolResultPayload) -> Void)?
    /// Optional Self-Learning Loop coordinator. When set, every non-trivial
    /// model call is preceded by `retrieveSkillsForMessage(lastUserMessage)`
    /// so the system prompt picks up:
    ///   - the most relevant SKILL.md body (top semantic match) in the
    ///     dynamic block, and
    ///   - the up-to-date catalog of all skill names + descriptions in the
    ///     cacheable block.
    /// This single hook closes the SLL — without it, captured skills sit on
    /// disk and the model never sees their bodies. See SelfLearningCoordinator
    /// for the rest of the cycle (capture → validate → persist → retrieve).
    weak var selfLearningCoordinator: SelfLearningCoordinator?
    /// Scores agent-emitted clarifying questions before they surface to the
    /// user (necessary / preferable / unnecessary) and records the verdict on
    /// `metrics`. Held here so multi-session per-session `AssistantService`
    /// instances pick up the same shared singleton the main chat uses; without
    /// this slot a per-session turn ran "blind" and either over-asked or
    /// surfaced ignorable questions outside the calibration loop. The
    /// `ChatViewModel` still owns the strong reference and drives the
    /// clarification UI banner; this is a read-side pointer so the service
    /// layer can reach the calibrator from any session context.
    /// See `GOOD_AGENT_LOGIC_MISMATCHES.md` (M2.1) for the audit that drove
    /// adding this slot.
    weak var uncertaintyCalibrator: UncertaintyCalibrator?
    /// Pre-completion verification gate shared with `VerifyCompletionTool`
    /// and `AutonomousAgentLoop`. Held here so multi-session per-session
    /// services can reach the gate from outside the autonomous-loop wrapper.
    /// `AutonomousAgentLoop` still owns the authoritative slot that drives
    /// the loop's completion-blocking semantics; this is a read-side pointer
    /// so the service layer can see the gate from session contexts that
    /// don't run inside an autonomous loop.
    /// See `GOOD_AGENT_LOGIC_MISMATCHES.md` (M6.1) for the audit that drove
    /// adding this slot.
    weak var verificationGate: VerificationGate?
    /// Optional VMState for emitting tool-execution status to the shared UI.
    weak var vmState: VMState?
    /// Per-tool execution timeout in seconds. If a tool takes longer than this, it's cancelled.
    var toolExecutionTimeout: TimeInterval = 60
    /// Maximum tokens per conversation before the loop stops to prevent runaway costs.
    var maxTokensPerConversation: Int = 999_999_999
    /// Maximum number of model→tool→model iterations inside a single `send(...)` call.
    ///
    /// Each iteration is one model round-trip. Most providers serialize tool
    /// calls one-per-iteration, so a routine "create a small website" task
    /// (mkdir → write index.html → write style.css → write app.js → screenshot
    /// → reply) already lands at 6 iterations. We need real headroom for the
    /// model to verify, recover from a failed tool call, or chain a few extra
    /// edits — competing agent apps default to 25–50, so 15 is on the
    /// conservative end of "still gets the job done."
    ///
    /// `standardLoopCap` (15) is the routine ceiling. Deep Mode raises it to
    /// `deepLoopCap` (30) for tasks that chain many tool calls (multi-page
    /// sites, multi-file refactors, longer verification flows). Auto Mode
    /// (autonomous chain-tasks-across-turns) implies Deep Mode.
    ///
    /// Sub-agents and Fast/Wide runners explicitly set `maxLoopsPerSend` for
    /// their own ceilings — those callers continue to override directly and are
    /// not affected by `deepMode`.
    static let standardLoopCap: Int = 15
    static let deepLoopCap: Int = 30
    var maxLoopsPerSend: Int = AssistantService.standardLoopCap
    /// When true, the loop cap is raised from `standardLoopCap` to `deepLoopCap`
    /// for the duration of the next `send(...)`. The chat UI's `+` menu owns the
    /// toggle; `ChatViewModel` writes it before each send. Auto Mode forces this
    /// on. Sub-agents and runners that set `maxLoopsPerSend` explicitly are
    /// unaffected (they bypass `deepMode` by writing the cap directly).
    var deepMode: Bool = false {
        didSet {
            // Keep the cap in lockstep with the toggle so call sites that read
            // `maxLoopsPerSend` directly (warning log, UI projections) reflect
            // the active mode without a second indirection.
            maxLoopsPerSend = deepMode ? AssistantService.deepLoopCap : AssistantService.standardLoopCap
        }
    }
    /// When true, the complexity classifier always returns `.complex`. Used by
    /// `SubAgentRunner` so the sub-agent's call to `allToolDefinitions` includes
    /// every tool in its (already restricted) router instead of being intent-filtered.
    var forceComplexClassification: Bool = false
    /// Optional event tag attached to all tool-call events emitted by this service.
    /// Sub-agents set this so events can be back-linked to the parent task tool call.
    var eventTag: AgentEventTag?
    /// Tracks dollar spend across providers and enforces per-conversation / daily /
    /// monthly caps from `BiscuitsSettings`. Pre-flight checks fire before each
    /// model call inside `send()`; recorded usage feeds the budget dashboard.
    /// Optional so unit tests and sub-agents can run without one.
    var costGovernor: CostGovernor?
    /// Token-budget sibling to `costGovernor`. Enforces a per-task token cap
    /// keyed off `TaskComplexity` plus a rolling monthly token cap. Pre-flight
    /// runs every loop iteration; usage is recorded after each successful model
    /// round-trip with the same `inputTokens + outputTokens` total that bumps
    /// `sessionTokenTotal`. Optional so unit tests and sub-agents can run
    /// without one. When the caller (e.g. `AutonomousAgentLoop`) has already
    /// opened a task scope by calling `beginTask` directly, `send()` leaves it
    /// alone so the per-task counter accumulates across multiple model calls.
    var taskTokenBudget: TaskTokenBudget?
    /// Anti-hallucination ground checker. When set and `settings.groundingMode != .off`,
    /// the final assistant message of each top-level `send(...)` is fed through
    /// this verifier; failed claims become an inline correction note (post-check)
    /// or rewrite the message text outright (pre-send). Sub-agent runs skip this
    /// check — the parent's checker handles the rolled-up summary.
    var groundingChecker: GroundingChecker?
    /// Self-test harness — when wired, the system prompt builder injects the
    /// current baseline summary so the model knows the test counts it must
    /// not regress against. The autonomous loop drives the actual baseline /
    /// diff calls; this is just the read-side reference for prompt building.
    weak var testHarness: TestHarness?
    /// Manus-style live plan file. When set AND a plan is active, the
    /// per-turn `[Plan reminder]` block is injected as the LAST dynamic
    /// system-prompt block on every model call so the goal stays in recent
    /// tokens. Also used to snapshot the plan into `EditSnapshotStore` after
    /// a successful turn so revert covers plan mutations.
    var planFileManager: PlanFileManager?
    /// Optional snapshot store reference for plan-file revert. Wired by
    /// `AppCoordinator`. Independent of `planFileManager` so the snapshot
    /// hook is a no-op when there's no DB.
    weak var editSnapshotStore: EditSnapshotStore?

    /// Credentials vault lock. Wired by `AppCoordinator`. The `relockForTurnEnd()`
    /// call at the end of every turn restores the documented security guarantee
    /// that the vault auto-relocks after each assistant turn.
    weak var credentialsLock: CredentialsLock?

    /// Phase-by-phase shadow-mode preview. When set AND `vmState.planMode`
    /// is on at the top of `send(...)`, one cheap LLM call decomposes the
    /// user's prompt into phases ("Grab API key from www.example.com", "Build
    /// the backend", …) so the chat card and desktop overlay can show what
    /// the agent intends to do BEFORE any tool fires. Wired by
    /// `AppCoordinator`. Optional so unit tests / sub-agents that don't need
    /// the preview can leave it nil.
    var shadowPlanGenerator: ShadowPlanGenerator?
    /// In-flight shadow-plan generation task. Held so back-to-back turns can
    /// cancel the prior turn's planner before it lands and overwrites the
    /// new turn's plan. Cleared opportunistically; the actual cancellation
    /// is checked inside the task itself via `Task.isCancelled`.
    private var shadowPlanTask: Task<Void, Never>?

    /// Cancellation handle for the active `send(...)` turn. This is separate
    /// from the caller's `Task` so higher-level runners that only have access to
    /// `AssistantService.cancel()` can still stop an in-flight model/tool await.
    private var activeSendCancellation: SendCancellationState?

    /// Snapshot of the system prompt that was sent on the most recent model call.
    /// Used by `TrainingDataMiner` to capture the exact prompt that produced the
    /// assistant response when emitting fine-tuning JSONL examples. Plain string
    /// (no cache markers) — that's all the OpenAI fine-tuning format needs.
    var lastSystemPromptSnapshot: String = ""

    /// Persistent per-turn snapshot store (Feature 20: deterministic replay).
    /// When set, every top-level `send(...)` writes a `ReplaySnapshot` capturing
    /// the conversation, agent state, tool catalog, and recorded tool results so
    /// the turn can be reproduced later via the replay viewer or modified-prompt
    /// re-run flow. Sub-agent runs (`eventTag != nil`) deliberately skip
    /// snapshotting — those replays anchor against the parent turn.
    var replayStore: ReplayStore?
    /// User-controlled toggle. Replay snapshotting is OFF by default — every
    /// turn used to be auto-recorded which contributed to per-turn overhead and
    /// fed the white-screen regression. The user must explicitly opt in via UI
    /// to start a replay session.
    var replayRecordingActive: Bool = false
    /// Builder owned by the in-flight `send(...)` call. Tool-loop iterations
    /// push `RecordedToolCall` entries into this; finalize happens in
    /// `saveReplayIfNeeded(conversation:)`.
    private var currentReplayBuilder: ReplaySnapshotBuilder?
    /// Token totals accumulated across the model calls inside one `send(...)`.
    /// Reset at the top of each turn alongside the builder.
    private var replayInputTokens: Int = 0
    private var replayOutputTokens: Int = 0

    init(settingsStore: BiscuitsSettingsStore, toolRouter: AssistantToolRouter,
         session: URLSession = .shared, oauthManager: OAuthManager? = nil) {
        self.settingsStore = settingsStore; self.toolRouter = toolRouter
        self.session = session; self.oauthManager = oauthManager
    }

    private enum TerminalAutoFixObservation {
        case none
        case failed(String)
        case passed
    }

    private struct TerminalAutoFixFailure {
        let command: String
        let normalizedCommand: String
        let outputTail: String
        var nudgeCount: Int = 0
    }

    private struct TerminalAutoFixState {
        private var failure: TerminalAutoFixFailure?

        mutating func observe(call: ToolCall, result: ToolResultPayload) -> TerminalAutoFixObservation {
            guard call.name == "terminal_run",
                  let command = call.arguments["command"]?.stringValue,
                  AssistantService.isBuildTestOrLintTerminalCommand(command) else {
                return .none
            }

            let normalized = AssistantService.normalizedTerminalCommand(command)
            if result.isError {
                let failure = TerminalAutoFixFailure(
                    command: command,
                    normalizedCommand: normalized,
                    outputTail: AssistantService.terminalOutputTail(result.content)
                )
                self.failure = failure
                return .failed(Self.prompt(for: failure, continuation: false))
            }

            if failure?.normalizedCommand == normalized {
                failure = nil
                return .passed
            }
            return .none
        }

        mutating func continuationPromptIfNeeded() -> String? {
            guard var failure else { return nil }
            failure.nudgeCount += 1
            self.failure = failure
            return Self.prompt(for: failure, continuation: true)
        }

        private static func prompt(for failure: TerminalAutoFixFailure, continuation: Bool) -> String {
            let heading = continuation
                ? "[Auto-fix - continue failed build/test/lint repair]"
                : "[Auto-fix - failed build/test/lint command]"
            let output = failure.outputTail.isEmpty ? "(no output captured)" : failure.outputTail
            let nudge = continuation && failure.nudgeCount > 1
                ? "\n\nThis is auto-fix reminder \(failure.nudgeCount)."
                : ""
            return """
            \(heading)
            The command below failed and auto-fix is enabled:
            \(failure.command)

            Last failure output:
            \(output)\(nudge)

            Continue now: inspect the error, edit the relevant files, rerun this same command, and keep iterating until it exits 0. Do not end the turn until the command passes or a concrete external blocker prevents progress.
            """
        }
    }

    nonisolated static func normalizedTerminalCommand(_ command: String) -> String {
        var normalized = command.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let trailingRedirections = [
            #"\s+2>&1\s*$"#,
            #"\s+1>&2\s*$"#,
            #"\s+[12]?>\s*\S+\s*$"#,
            #"\s+[12]>>\s*\S+\s*$"#
        ]
        for _ in 0..<4 {
            var changed = false
            for pattern in trailingRedirections {
                let next = normalized.replacingOccurrences(
                    of: pattern,
                    with: "",
                    options: .regularExpression
                )
                if next != normalized {
                    normalized = next
                    changed = true
                }
            }
            if !changed { break }
        }
        return normalized
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func isBuildTestOrLintTerminalCommand(_ command: String) -> Bool {
        let normalized = normalizedTerminalCommand(command)
        guard !normalized.isEmpty else { return false }

        var segments = [normalized]
        for separator in ["&&", "||", ";", "\n"] {
            segments = segments.flatMap { $0.components(separatedBy: separator) }
        }

        return segments.contains { segment in
            isBuildTestOrLintSegment(segment.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private nonisolated static func isBuildTestOrLintSegment(_ segment: String) -> Bool {
        guard !segment.isEmpty else { return false }
        let patterns = [
            #"\bswift\s+(build|test)\b"#,
            #"\bxcodebuild\b"#,
            #"\bgo\s+(build|test|vet)\b"#,
            #"\bcargo\s+(build|check|clippy|test)\b"#,
            #"\bdotnet\s+(build|test)\b"#,
            #"\bpython[0-9.]*\s+-m\s+(pytest|mypy|ruff|flake8)\b"#,
            #"\b(pytest|tox|jest|vitest|mocha|rspec|phpunit|rubocop|eslint|tsc|mypy|ruff|flake8)\b"#,
            #"\b(npm|pnpm|yarn|bun)\s+(run\s+)?(test|tests|build|lint|check|type[-:]?check|typecheck)([:\w.-]*)?\b"#,
            #"(^|\s)(make|gmake)($|\s+($|[^;&|]*\b(test|tests|build|lint|check)\b))"#,
            #"\bcmake\s+--build\b"#,
            #"(^|\s)ninja($|\s)"#,
            #"\b(bazel|buck)\s+(build|test)\b"#,
            #"(^|\s)(\./)?gradlew\s+.*\b(build|check|lint|test)\b"#,
            #"\bgradle\s+.*\b(build|check|lint|test)\b"#,
            #"(^|\s)(\./)?build\.sh\b"#,
            #"(^|\s)(\./)?(mvn|mvnw)\s+.*\b(test|verify|package|install)\b"#
        ]
        return patterns.contains { pattern in
            segment.range(of: pattern, options: .regularExpression) != nil
        }
    }

    private nonisolated static func terminalOutputTail(_ output: String, limit: Int = 6000) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return "...\n" + String(trimmed.suffix(limit))
    }

    /// Run a turn against the model. By default the user message is appended here;
    /// pass `skipUserAppend: true` when the caller has already inserted it (e.g. so the
    /// chat UI can show the message immediately instead of waiting for the turn to finish).
    ///
    /// `provenance` tags the triggering user input's source. `.userChat` (the
    /// default) means the user typed this in the chat box or sent it through
    /// a paired client — this is the only provenance that allows the agent
    /// to request credentials access this turn. Any other value (a tool-driven
    /// re-run, a file upload that was converted to an auto-prompt, etc.)
    /// routes through the router's credentials gate in
    /// `AssistantToolRouter.execute(_:)`.
    func send(userText: String, conversation: inout Conversation, skipUserAppend: Bool = false,
              provenance: InputProvenance = .userChat) async throws {
        let cancellation = SendCancellationState()
        activeSendCancellation = cancellation
        defer {
            if activeSendCancellation === cancellation {
                activeSendCancellation = nil
            }
        }

        try await withTaskCancellationHandler {
            try await sendImpl(
                userText: userText,
                conversation: &conversation,
                skipUserAppend: skipUserAppend,
                provenance: provenance,
                cancellation: cancellation
            )
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func sendImpl(userText: String,
                          conversation: inout Conversation,
                          skipUserAppend: Bool = false,
                          provenance: InputProvenance = .userChat,
                          cancellation: SendCancellationState) async throws {
        try cancellation.check()
        // Diagnostics signpost — zero overhead unless Instruments is
        // profiling. The "AgentTurn" interval covers the entire send
        // path so Time Profiler / Signpost tracks show exactly which
        // sub-step (model call, tool dispatch, post-turn delegates)
        // blew past the frame budget if the chat pane blanks.
        let diagSignposter = OSSignposter(subsystem: "com.biscuits.app", category: "diagnostics")
        let diagState = diagSignposter.beginInterval("AgentTurn")
        defer { diagSignposter.endInterval("AgentTurn", diagState) }

        let settings = settingsStore.settings
        guard settings.isModelConfigured else { throw AssistantServiceError.noModelConfigured }

        // Tell the router what drove this turn — the credentials gate
        // reads this on every dispatch and rejects `credentials_*` when
        // the provenance isn't `.userChat`.
        toolRouter.beginTurnProvenance(provenance)
        toolRouter.beginTurnProject(conversation.projectID)

        // Phase E: toggle the multi-session coordination block in the
        // dynamic system prompt. When this `send` is running inside a
        // multi-session task (`MultiSessionContext.currentSessionID != nil`),
        // the block instructs the agent to call `coord_announce_intent` /
        // `coord_read_progress` before editing files. When the task-local
        // is nil (single-session main chat, sub-agent runs from the
        // autonomous loop, etc.), the block is cleared so non-multi-session
        // turns aren't billed for ~150 tokens of irrelevant instructions
        // every turn — and so Anthropic's prompt cache doesn't get
        // invalidated by the block flickering on/off mid-conversation.
        //
        // Set/cleared per-turn rather than persistently because the static
        // global is shared across every `AssistantService` instance — a
        // multi-session turn finishing must not leave its block in place
        // for the next main-chat turn from a different service. `nil`
        // sessionID is the correct "off" signal: the setter clears the
        // block regardless of `enabled` when the id is absent.
        if let sessionID = MultiSessionContext.currentSessionID {
            SystemPromptBuilder.setMultiSessionBlock(
                enabled: true,
                sessionID: sessionID,
                recentConflictsBrief: nil
            )
        } else {
            SystemPromptBuilder.setMultiSessionBlock(
                enabled: false,
                sessionID: nil,
                recentConflictsBrief: nil
            )
        }

        // Resolve the effective autonomy level for this turn. Three layers,
        // most-specific first: conversation snapshot > project override >
        // global default. Chat-driven turns do not currently track a per-
        // chat project, so `project` is nil here — the routine runner has
        // its own resolution path that supplies the project.
        //
        // First-turn snapshot: if the conversation has no recorded level
        // yet, freeze the resolved value onto the conversation now so a
        // mid-flight change to the global default cannot retroactively
        // loosen permission for in-flight tool calls.
        let resolvedAutonomy = AutonomyResolver.resolve(
            conversation: conversation,
            project: nil,
            settings: settings
        )
        if conversation.recordedAutonomyLevel == nil {
            conversation.recordedAutonomyLevel = resolvedAutonomy
        }
        toolRouter.beginTurnAutonomy(resolvedAutonomy)

        // Feature 20: deterministic replay. Capture the conversation BEFORE the
        // user message is appended so a modified-prompt re-run can start from
        // the same anchor state. Skipped for sub-agent runs (eventTag != nil)
        // because those replays roll up under the parent turn.
        let replayConversationBefore = conversation
        replayInputTokens = 0
        replayOutputTokens = 0
        currentReplayBuilder = nil
        // Replay snapshotting is now opt-in via `replayRecordingActive` (toggled
        // by user action). Previously every turn auto-recorded, which contributed
        // to per-turn cost and the white-screen regression.
        if replayRecordingActive, replayStore != nil, eventTag == nil {
            let context = await buildReplayContext(settings: settings)
            currentReplayBuilder = ReplaySnapshotBuilder(
                conversationID: conversation.id,
                userMessage: userText,
                conversationBefore: replayConversationBefore,
                context: context
            )
        }

        if !skipUserAppend {
            conversation.append(AssistantMessage(
                role: .user, text: userText, provenance: provenance
            ))
            conversation.autoTitle()
            delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
        }

        // Sticky preamble: build the first time we have any user messages so
        // load-bearing constraints from this turn (and the original ask)
        // survive any later `ContextCompactor` pass. After the first build
        // the value is sticky — the compactor refreshes it during compaction
        // by folding in constraints from the slice it's about to drop, so
        // the prompt cache stays hot on every turn that DOESN'T compact.
        // Done after the user-append above so the very first turn already
        // has its constraints captured (the model never sees a turn whose
        // preamble is staler than the live messages).
        if conversation.stickyPreamble == nil {
            conversation.stickyPreamble = StickyPreambleExtractor.build(from: conversation.messages)
        }

        isProcessing = true
        streamingText = ""
        // Reset per-turn tool-call counter. The Multi-Session card's
        // progress bar (when `progress.source == .toolCount`) reads this
        // via Combine; resetting here means the bar drops to 0 the moment
        // a new turn begins and climbs as tool calls fire below.
        currentTurnToolCallCount = 0
        updateToolStatus(.thinking, task: "Thinking…")

        // Plan Mode preview card. When the user has Plan Mode on
        // (`planMode == true`) and this is a top-level turn (no eventTag —
        // sub-agents shouldn't trigger their own plan card), kick off ONE
        // cheap LLM call to decompose the user prompt into phases. The card
        // renders the moment the plan lands, then the per-tool advance
        // pointer fills in status as REAL tool calls execute below. Failures
        // swallow silently — the absence of a plan must not block the turn.
        //
        // Plan Mode is a VISUALIZATION layer; execution is unconditionally
        // real (see `AgentOSShell`, `AgentOSBridge`, `AssistantToolRouter`
        // — none short-circuit). The plan here is just the HUD outline the
        // executor advances against.
        //
        // Runs as a DETACHED task — never block the main turn waiting on the
        // planner's HTTP call. The planner can take up to ~25 s (its own
        // timeout) and the user shouldn't see the chat freeze for that long.
        // We cancel any prior in-flight generation so back-to-back sends
        // don't pile up zombie tasks fighting to write `vmState.shadowPlan`.
        if vmState?.planMode == true,
           eventTag == nil {
            // Cancel any prior in-flight generator from an earlier turn that
            // hasn't returned yet. Without this the previous Task can still
            // win the race and overwrite the new turn's plan with stale data.
            shadowPlanTask?.cancel()
            // Reset any leftover plan immediately so the card doesn't show
            // stale phases from the prior turn while the new plan is in
            // flight. The card's "no plan" state is invisible.
            vmState?.clearShadowPlan()
            let convID = conversation.id
            let prompt = userText

            // 1. Show an immediate placeholder plan so the card mounts the
            //    moment the user hits send — even if the LLM-driven planner
            //    is slow, fails, or returns nil. The placeholder is replaced
            //    in-place when the real plan arrives. Without this fallback
            //    a network blip / misconfigured provider / strict CORS proxy
            //    silently produced "no card at all," which looked like the
            //    feature was broken.
            let placeholder = Self.makePlaceholderShadowPlan(prompt: prompt, conversationID: convID)
            vmState?.setShadowPlan(placeholder)

            // 2. Kick off the real plan in a detached task. On success it
            //    replaces the placeholder; on failure the placeholder stays.
            //    The conversation-id guard from earlier was dropped — the
            //    cancel() above is the only race-protection we need, and the
            //    guard was silently dropping perfectly good plans whenever
            //    `vmState.currentConversationID` happened to lag a tick
            //    behind the active conversation. Same pattern as the rest of
            //    the streaming pipeline: latest write wins.
            if let generator = shadowPlanGenerator {
                shadowPlanTask = Task { [weak self] in
                    guard let plan = await generator.generate(for: prompt, conversationID: convID) else { return }
                    if Task.isCancelled { return }
                    await MainActor.run {
                        guard let self else { return }
                        guard self.vmState?.planMode == true else { return }
                        self.vmState?.setShadowPlan(plan)
                    }
                }
            }
        }

        // Make the active conversation visible to tools that need it but don't
        // otherwise have a context channel (notably `python_act` / CodeAct,
        // which keys its per-conversation Python state by this ID).
        vmState?.currentConversationID = conversation.id

        // Mark a fresh turn boundary in the tool result cache so the previous
        // turn's `.perTurn` entries get dropped — the model should see fresh
        // file/list reads at the start of each user-initiated request.
        await toolRouter.beginTurn()

        // Begin a long-running notification watchdog. If the turn finishes
        // before the threshold, `complete()` cancels it silently.
        let notifTaskID = "chat-\(UUID().uuidString)"
        let notifThreshold = settings.longRunningNotificationThreshold
        if settings.longRunningNotificationsEnabled {
            let title = "Biscuits: \(userText.prefix(40))"
            notificationManager?.begin(taskID: notifTaskID, title: String(title), threshold: notifThreshold)
        }

        defer {
            isProcessing = false
            streamingText = ""
            updateToolStatus(.idle, task: "")
            currentActivity = ""
            notificationManager?.complete(taskID: notifTaskID)
            // Only clear if we still own the slot — in multi-session, a
            // sibling session may have overwritten it while we were awaiting.
            if vmState?.currentConversationID == conversation.id {
                vmState?.currentConversationID = nil
            }
            // Reset router provenance back to the safe default so the next
            // turn starts from a known state. A concurrent router dispatch
            // could otherwise inherit the current turn's label.
            toolRouter.endTurnProvenance()
            toolRouter.endTurnProject()
            // Symmetric reset for the autonomy gate.
            toolRouter.endTurnAutonomy()
            // Auto-relock the credentials vault at the end of every turn
            // (if user opted in). Closes the documented security guarantee.
            credentialsLock?.relockForTurnEnd()
        }

        // Reset the per-turn cost counter so the streaming pill shows just this turn's spend.
        // The conversation/day/month counters keep accumulating across turns until reset.
        costGovernor?.beginTurn()

        // Start a new task scope for the token budget governor. The autonomous
        // loop owns the scope across multiple send() calls per subtask — when
        // it has already opened one (`activeComplexity != nil`), we leave it
        // alone so the per-task counter accumulates across the initial attempt
        // plus any correction / retry prompts. Otherwise this is a chat-driven
        // turn and we own the scope: classify the user message, open it here,
        // close it in the defer. Sub-agent runs skip the budget entirely —
        // they have their own internal cap and shouldn't double-bill the
        // parent's task budget.
        var ownedTaskScope = false
        if let budget = taskTokenBudget, eventTag == nil, budget.activeComplexity == nil {
            let complexity = TaskTokenBudget.classify(message: userText, autonomousMode: false)
            budget.beginTask(complexity: complexity)
            ownedTaskScope = true
        }
        defer {
            if ownedTaskScope {
                taskTokenBudget?.endTask()
            }
        }

        var loops = 0
        var terminalAutoFixState = TerminalAutoFixState()
        do {
        while loops < maxLoopsPerSend {
            loops += 1
            try cancellation.check()

            // Cost governor pre-flight: refuse / pause the call if a budget cap is hit.
            // Runs every loop iteration so a runaway autonomous tool chain catches the
            // wall mid-task instead of after the next round-trip completes.
            if let governor = costGovernor {
                switch governor.preflightCheck(conversationID: conversation.id) {
                case .ok, .warn:
                    break  // proceed; UI banner handles the warn case
                case .pause(let scope, let current, let limit):
                    throw AssistantServiceError.budgetPaused(scope: scope, current: current, limit: limit)
                case .block(let scope, let current, let limit):
                    throw AssistantServiceError.budgetBlocked(scope: scope, current: current, limit: limit)
                }
            }

            // Token budget pre-flight. Same loop position as the cost governor —
            // catches a runaway tool chain mid-task instead of after the next
            // round-trip burns more tokens. Applies to ALL runs (including
            // sub-agents) so cost governor enforcement cannot be bypassed by
            // spawning sub-agents.
            if let tokenBudget = taskTokenBudget {
                switch tokenBudget.preflightCheck() {
                case .ok:
                    break
                case .taskExceeded(let complexity, let used, let limit):
                    throw AssistantServiceError.taskTokenExceeded(
                        complexity: complexity.displayName, used: used, limit: limit
                    )
                case .monthlyExceeded(let used, let limit):
                    throw AssistantServiceError.monthlyTokenExceeded(used: used, limit: limit)
                }
            }

            // Proactive compaction: trim old turns at 80% of budget so we get
            // ahead of the wall instead of paying a latency spike right when
            // the model is mid-task.
            if let compactor = contextCompactor {
                let didCompact = await compactor.compactIfNeeded(
                    &conversation,
                    sessionTokens: sessionTokenTotal,
                    budget: maxTokensPerConversation
                )
                if didCompact {
                    sessionTokenTotal = MessageWindowUtils.estimateConversationTokens(conversation)
                    delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
                }
            }

            // Cost guard: if we're still over the wall, try one final force-compact
            // before giving up. Only throw if compaction can't help.
            if sessionTokenTotal >= maxTokensPerConversation {
                let didCompact = await contextCompactor?.compact(&conversation) ?? false
                if didCompact {
                    sessionTokenTotal = MessageWindowUtils.estimateConversationTokens(conversation)
                    delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
                } else {
                    throw AssistantServiceError.apiError(
                        "Token budget exceeded (\(sessionTokenTotal)/\(maxTokensPerConversation)). Start a new conversation or raise the limit in Settings."
                    )
                }
            }

            updateToolStatus(.thinking, task: "Thinking…")
            currentActivity = "Waiting for model response"

            // Network-aware model call: catch transient errors and retry once automatically
            var response: AssistantMessage
            do {
                response = try await callModelWithRetry(
                    conversation: conversation,
                    settings: settings,
                    cancellation: cancellation
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw error
            }
            try cancellation.check()

            // Cost governor: bill this turn against the configured budgets, then
            // annotate the response so the bubble metadata shows the dollar cost.
            // Done BEFORE `conversation.append(response)` below so the persisted
            // message carries cost out of the gate.
            if let governor = costGovernor, let meta = response.metadata {
                let inTok = meta.inputTokens ?? 0
                let outTok = meta.outputTokens ?? 0
                let cacheRead = meta.cacheReadInputTokens ?? 0
                let cacheCreation = meta.cacheCreationInputTokens ?? 0
                if inTok + outTok + cacheRead + cacheCreation > 0 {
                    governor.recordUsage(
                        provider: settings.modelProvider.rawValue,
                        model: settings.resolvedModelName,
                        inputTokens: inTok,
                        outputTokens: outTok,
                        cacheReadTokens: cacheRead,
                        cacheCreationTokens: cacheCreation,
                        conversationID: eventTag?.parentConversationID.flatMap { UUID(uuidString: $0) } ?? conversation.id,
                        messageID: response.id
                    )
                    var newMeta = meta
                    newMeta.costUSD = governor.estimateCost(
                        provider: settings.modelProvider.rawValue,
                        model: settings.resolvedModelName,
                        inputTokens: inTok,
                        outputTokens: outTok,
                        cacheReadTokens: cacheRead,
                        cacheCreationTokens: cacheCreation
                    )
                    response.metadata = newMeta
                }
            }

            // Accumulate tokens for the cost guard and UI display
            if let meta = response.metadata {
                let delta = (meta.inputTokens ?? 0) + (meta.outputTokens ?? 0)
                if delta > 0 { sessionTokenTotal += delta }
                // Bill the same delta against the per-task token budget so the
                // next loop iteration's preflight sees the updated counter.
                // Sub-agent runs skip this — they have their own cap.
                if eventTag == nil {
                    taskTokenBudget?.recordUsage(tokens: delta)
                }
                // Replay snapshot bookkeeping (Feature 20). The builder records
                // *cumulative* token totals for the whole turn so the bundle
                // viewer can show "this turn cost N input + M output" without
                // re-walking every model call.
                if currentReplayBuilder != nil {
                    replayInputTokens += meta.inputTokens ?? 0
                    replayOutputTokens += meta.outputTokens ?? 0
                }

                // Record per-turn LLM usage including the prompt-cache breakdown so the
                // tool audit panel can show the cache hit rate. We log unconditionally
                // when usage data is present — even with zero cache reads, this lets the
                // averaging window cover misses too.
                if let store = eventStore,
                   (meta.inputTokens ?? 0) + (meta.outputTokens ?? 0) +
                   (meta.cacheCreationInputTokens ?? 0) + (meta.cacheReadInputTokens ?? 0) > 0 {
                    let inTok = meta.inputTokens ?? 0
                    let outTok = meta.outputTokens ?? 0
                    let cacheCreation = meta.cacheCreationInputTokens ?? 0
                    let cacheRead = meta.cacheReadInputTokens ?? 0
                    let billedInput = inTok + cacheCreation + cacheRead
                    let logEnd = Date()
                    let logStart = logEnd.addingTimeInterval(-((meta.latencyMs ?? 0) / 1000))
                    var metadata: [String: String] = [
                        "provider": settings.modelProvider.rawValue,
                        "model": settings.resolvedModelName,
                        "inputTokens": "\(inTok)",
                        "outputTokens": "\(outTok)",
                        "cacheCreationTokens": "\(cacheCreation)",
                        "cacheReadTokens": "\(cacheRead)",
                        "billedInputTokens": "\(billedInput)",
                        "depth": eventTag == nil ? "0" : "1",
                        "startEpochMs": String(format: "%.0f", logStart.timeIntervalSince1970 * 1000),
                        "endEpochMs": String(format: "%.0f", logEnd.timeIntervalSince1970 * 1000)
                    ]
                    if let tag = eventTag {
                        metadata["parentToolCallID"] = tag.parentToolCallID
                        if let slot = tag.slotID { metadata["slotID"] = slot }
                        if let label = tag.slotLabel { metadata["slotLabel"] = label }
                    }
                    // (Plan Mode rebrand — `metadata["shadow"]` tag dropped;
                    // execution is unconditionally real, so the audit panel
                    // no longer needs a [SHADOW] chip.)
                    store.log(AgentEvent(
                        type: .apiCall,
                        level: .debug,
                        toolName: "llm:\(settings.modelProvider.rawValue)",
                        outputStatus: true,
                        durationMs: meta.latencyMs,
                        tokensUsed: inTok + outTok + cacheRead + cacheCreation,
                        metadata: metadata,
                        conversationID: eventTag?.parentConversationID ?? conversation.id.uuidString,
                        messageID: eventTag?.parentMessageID ?? response.id.uuidString
                    ))
                }
            }

            // The streaming path has already mirrored this message into ChatViewModel's
            // activeConversation via streamingEvents. Append it to our local working
            // copy so the next loop iteration / agent loop sees it. Skip if a streaming
            // subscriber has already been mutating the same id directly.
            // (Plan Mode rebrand — wasShadow stamp removed; execution is real now.)
            conversation.append(response)
            delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
            guard let calls = response.toolCalls, !calls.isEmpty else {
                if let autoFixPrompt = terminalAutoFixState.continuationPromptIfNeeded() {
                    updateToolStatus(.thinking, task: "Auto-fixing failed check...")
                    currentActivity = "Auto-fixing failed check"
                    conversation.append(AssistantMessage(
                        role: .user,
                        text: autoFixPrompt,
                        provenance: .systemInstruction
                    ))
                    delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
                    continue
                }
                break
            }

            var autoFixPromptForCompletedBatch: String?
            for (index, call) in calls.enumerated() {
                try cancellation.check()

                // ── Visible status update BEFORE the tool runs ──────────────
                let friendly = friendlyToolDescription(for: call)
                updateToolStatus(statusForTool(named: call.name), task: friendly, appID: toolRouter.appID(for: call.name))
                currentActivity = "\(friendly) (\(index + 1)/\(calls.count))"
                vmState?.logActivity(.appOpened, appID: toolRouter.appID(for: call.name), title: friendly,
                                     detail: "Tool: \(call.name)")

                // Plan Mode arrow advance. Move the active-phase pointer to
                // whichever phase claims this tool name BEFORE the (real)
                // tool runs, so the chat card / desktop overlay show the
                // arrow on the correct phase while the user watches the
                // turn execute. Only does anything when a plan exists; in
                // Plan-Mode-off turns the plan is nil so this is a cheap
                // nil-check. Plan Mode is a visualization layer — this call
                // is the only knob that drives the arrow, and it fires on
                // REAL tool calls (no synthetic/dry-run path exists).
                if vmState?.shadowPlan != nil {
                    vmState?.advanceShadowPlan(forToolCall: call.name)
                }

                let callStart = Date()
                let result: ToolResultPayload

                // Wrap tool execution in a timeout so a hung tool doesn't freeze the agent
                let timeout = toolExecutionTimeout
                do {
                    result = try await executeToolCall(
                        call,
                        timeout: timeout,
                        cancellation: cancellation
                    )
                } catch is AssistantTimeoutError {
                    let msg = "Tool '\(call.name)' timed out after \(Int(timeout))s and was cancelled."
                    BiscuitsLog.assistant.warning("\(msg)")
                    result = ToolResultPayload(toolCallID: call.id, content: msg, isError: true)
                } catch is CancellationError {
                    // Propagate cancellation instead of demoting it to a tool-error
                    // result — otherwise the conversation persists a misleading
                    // "Tool error: cancelled" that confuses replays and retries.
                    throw CancellationError()
                } catch {
                    result = ToolResultPayload(toolCallID: call.id, content: "Tool error: \(error.localizedDescription)", isError: true)
                }

                // Bump the per-turn tool-call counter. Counts every dispatch
                // including timeouts and errors — those still consumed a
                // turn-slot's worth of work, and the Multi-Session progress
                // bar's tool-count source should reflect that. We're already
                // on the main actor here (the whole `send(...)` runs on
                // MainActor), so the `@Published` assignment is safe and
                // any Combine subscribers fan out on the next runloop tick.
                currentTurnToolCallCount += 1

                let callDuration = Date().timeIntervalSince(callStart) * 1000
                if let projectID = conversation.projectID {
                    projectHandoffActivityRecorder?(projectID, call, result)
                }

                switch terminalAutoFixState.observe(call: call, result: result) {
                case .none:
                    break
                case .failed(let prompt):
                    autoFixPromptForCompletedBatch = prompt
                case .passed:
                    autoFixPromptForCompletedBatch = nil
                }

                // Replay snapshot bookkeeping (Feature 20). Record the full,
                // pre-truncation result so a mocked re-run sees what the model
                // actually saw — the truncation below is purely a history-cost
                // optimization for the next loop iteration.
                currentReplayBuilder?.recordToolCall(
                    call: call,
                    result: result,
                    durationMs: callDuration
                )

                // Provenance classification for tool result messages. File-read,
                // browser-read, and similar "ingestion" tools feed content that
                // was written by another party — mark those `.sourceRead` /
                // `.webFetch` so any downstream scanner or policy layer can tell
                // the shape of what's entering context. Everything else is a
                // generic `.toolResult`. Errors skip the untrusted wrap — the
                // content is our own error message, not third-party data.
                let resultProvenance = Self.provenanceForToolResult(of: call.name)

                // Prompt-injection defense (April 2026 Task 6): wrap untrusted
                // tool output in UNTRUSTED CONTENT markers BEFORE the content
                // enters the model's context. The scanner runs inside the
                // wrapper and escalates the prelude if it matches patterns.
                // Errors and credentials tool results are passed through
                // unchanged — error text is our own and credentials content
                // is already redacted elsewhere.
                let wrappedContent: String
                if result.isError || call.name.hasPrefix("credentials_") || call.name == "history_read" {
                    wrappedContent = result.content
                } else {
                    wrappedContent = PromptInjectionScanner.wrapUntrusted(
                        result.content,
                        tool: call.name,
                        provenance: resultProvenance
                    )
                }

                // Truncate large tool results before they enter conversation history.
                // The full unmodified result is still available via the audit log / event store.
                let truncated = MessageWindowUtils.truncatedToolResultForHistory(wrappedContent)
                let historyResult = ToolResultPayload(toolCallID: result.toolCallID, content: truncated, isError: result.isError)
                let toolMeta = MessageMetadata(appUsed: toolRouter.appID(for: call.name))
                conversation.append(AssistantMessage(role: .tool, text: truncated, toolResult: historyResult,
                    metadata: toolMeta, provenance: resultProvenance))
                delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }

                // Log to structured event store. Tag with the conversation + the
                // assistant message that issued this tool call so the activity panel
                // can scroll the chat back to the originating message on click.
                // If `eventTag` is set (sub-agent runs), override the conversation/message
                // IDs so the events back-link to the parent's task call instead of the
                // throwaway sub-conversation, and stash the parent tool call ID in
                // metadata so the bubble view can group children under their parent task.
                let convIDForEvent = eventTag?.parentConversationID ?? conversation.id.uuidString
                let msgIDForEvent = eventTag?.parentMessageID ?? response.id.uuidString
                // Build metadata for the trace view: input/output byte sizes, depth
                // (0 = top-level, 1 = inside a sub-agent), the wall-clock start so the
                // waterfall chart can position bars without subtracting durationMs from
                // the log timestamp, and the originating tool call ID so the trace can
                // jump back to the precise tool badge in the chat row.
                var metaForEvent: [String: String] = [:]
                if let tag = eventTag {
                    metaForEvent["parentToolCallID"] = tag.parentToolCallID
                    metaForEvent["depth"] = "1"
                    if let slot = tag.slotID { metaForEvent["slotID"] = slot }
                    if let label = tag.slotLabel { metaForEvent["slotLabel"] = label }
                } else {
                    metaForEvent["depth"] = "0"
                }
                metaForEvent["toolCallID"] = call.id
                metaForEvent["inputBytes"] = "\(MessageWindowUtils.estimateToolInputBytes(call.arguments))"
                metaForEvent["outputBytes"] = "\(result.content.utf8.count)"
                metaForEvent["startEpochMs"] = String(format: "%.0f", callStart.timeIntervalSince1970 * 1000)
                metaForEvent["endEpochMs"] = String(format: "%.0f", Date().timeIntervalSince1970 * 1000)
                // (Plan Mode rebrand — `metadata["shadow"]` audit chip is gone.
                // Tools execute for real, so no [SHADOW] badge is needed.)
                // Cache hits are pre-logged from `AssistantToolRouter.execute`
                // with `cached: true`. Skip the rich event in that case so the
                // audit log doesn't double-count cached reads.
                // NOTE: This guard relies on `ToolResultPayload.cached` being
                // set by the router. Results from code paths that bypass the
                // router (e.g., CodeAct) should NOT set `cached = true` unless
                // they're genuinely from a cache, to avoid suppressing the event.
                if !result.cached {
                    eventStore?.log(AgentEvent(
                        type: .toolCall,
                        level: .userFacing,
                        toolName: call.name,
                        outputStatus: !result.isError,
                        durationMs: callDuration,
                        errorCode: result.isError ? "TOOL_ERROR" : nil,
                        metadata: metaForEvent,
                        conversationID: convIDForEvent,
                        messageID: msgIDForEvent
                    ))
                }
            }

            if let autoFixPromptForCompletedBatch {
                updateToolStatus(.thinking, task: "Auto-fixing failed check...")
                currentActivity = "Auto-fixing failed check"
                conversation.append(AssistantMessage(
                    role: .user,
                    text: autoFixPromptForCompletedBatch,
                    provenance: .systemInstruction
                ))
                delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
            }
        }

        // Warn the user if the loop hit its iteration cap — this means the model
        // kept making tool calls and may not have finished its task. Without this
        // warning, the model just silently stops responding.
        if loops >= self.maxLoopsPerSend {
            BiscuitsLog.assistant.warning("Tool loop hit maxLoopsPerSend (\(self.maxLoopsPerSend)) — response may be incomplete")
            let warning = AssistantMessage(role: .system, text: "⚠️ Reached the maximum number of tool steps (\(self.maxLoopsPerSend)). The response may be incomplete — try asking again or break the task into smaller steps.")
            conversation.append(warning)
            delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }
        }

        // Land the plan arrow on the final phase + mark every remaining
        // phase done so the card reads as "completed" instead of "stalled
        // mid-plan". Only does anything when a plan was created above.
        if vmState?.planMode == true, vmState?.shadowPlan != nil {
            vmState?.finalizeShadowPlan()
        }

        // Plan Mode persists across turns — it's a visualization toggle,
        // not a single-shot dry-run. The user can leave it on for an
        // entire session if they like the plan card UX, since real
        // execution still happens. The previous auto-disable was
        // necessary when shadow mode replaced execution with dry-run
        // responses; that path is gone.

        // Draft Mode finalize: if this top-level turn opened a draft, flip
        // it from `.drafting` to `.awaitingReview` so the review card and
        // resume banner know review can begin. Sub-agent runs (eventTag !=
        // nil) skip this — the parent turn owns the draft lifecycle.
        if eventTag == nil {
            toolRouter.draftCoordinator?.finalizeTurn()
        }

        } catch {
            // Feature 20: even failed turns get snapshotted so the user can
            // replay-and-tweak the broken one. Re-throw after persistence.
            await saveReplayIfNeeded(conversationAfter: conversation)
            // Draft Mode finalize on error too — the user should still see
            // whatever phases got drafted before the failure so they can
            // decide whether to approve them anyway.
            if eventTag == nil {
                toolRouter.draftCoordinator?.finalizeTurn()
            }
            throw error
        }
        await saveReplayIfNeeded(conversationAfter: conversation)

        // Anti-hallucination ground check. Runs at most one cheap LLM
        // extraction call plus a handful of deterministic VM/event lookups.
        // Skipped for sub-agent runs (eventTag != nil) — the parent's checker
        // handles the rolled-up summary.
        await runGroundingCheckIfEnabled(conversation: &conversation, settings: settings)

        // Fire post-turn hook (used by MemoryExtractor). Find the last assistant text
        // (skip tool result messages and pure tool-call messages with empty text).
        let assistantText = conversation.messages.reversed()
            .first(where: { $0.role == .assistant && !$0.text.trimmedBiscuitsValue.isEmpty })?
            .text ?? ""

        // Skip post-turn memory extraction for trivial interactions — there's nothing
        // worth extracting from "thanks" / "ok", and the extractor is itself an LLM call.
        // Trigger only when the user message is meaningful AND the assistant produced
        // either tool calls or substantive output (>200 chars).
        let userWordCount = userText.split(whereSeparator: { $0.isWhitespace }).count
        let lastAssistantHadTools = conversation.messages.reversed()
            .first(where: { $0.role == .assistant })?
            .toolCalls?.isEmpty == false
        let isWorthExtracting = userWordCount >= 4 && (lastAssistantHadTools || assistantText.count >= 200)

        // Post-turn hooks fire sequentially. Each delegate must not launch detached
        // tasks here — heavy work belongs in IdleLearningScheduler.
        if !assistantText.isEmpty && isWorthExtracting {
            // Skip the extractor entirely for ephemeral / incognito chats —
            // those modes promise no memory writes for any turn (including
            // tool-heavy ones the heuristic above would otherwise flag as
            // "worth extracting"). Privacy is sourced from the conversation
            // value first, then the registry as a fallback for callers that
            // didn't tag the conversation in the registry yet.
            let convPrivacy: ConversationPrivacy = {
                if conversation.privacy != .normal { return conversation.privacy }
                return PrivacyRegistry.shared.privacy(for: conversation.id)
            }()
            if convPrivacy == .normal {
                // BUG FIX (audit 28, CRITICAL): suppress the MemoryExtractor
                // hook (`turnCompletedWith`) when the turn called any
                // credentials-gated tool successfully. The extractor takes
                // `assistantText` verbatim and feeds it into a downstream LLM
                // whose paraphrased output is appended to memories.md, which
                // is loaded into EVERY future turn's system prompt. If the
                // user just asked the agent to read a vault secret and the
                // agent echoed it ("your OpenAI key is sk-proj-..."), the
                // extractor would persist that secret as a "fact about the
                // user" — same threat model fixes #98/#99/#150 closed for the
                // replay store and the SLL pipelines, but reached through a
                // third independent persistence path. ConversationExporter's
                // scrubSensitiveContent applies the same conservative gate.
                // The SLL hook (`turnCompletedFor`) keeps firing because it
                // has its own per-message redaction in
                // SelfLearningCoordinator.renderMessageTextRedacted (fix #150,
                // extended this audit to also redact assistant-role echoes).
                let conversationTouchedCredentials = toolRouter.codeActNestedCredentialsTouched || conversation.messages.contains { msg in
                    (msg.toolCalls ?? []).contains { call in
                        AssistantToolRouter.isCredentialsGatedTool(call.name)
                    }
                }
                if !conversationTouchedCredentials {
                    delegates.invoke { $0.assistantService(self, turnCompletedWith: userText, assistantText: assistantText) }
                    // Gate turnCompletedFor behind the same credentials check.
                    // WorkflowTracker (a turnCompletedFor subscriber) persists
                    // raw userText into its pattern store and vector index with
                    // no redaction — letting it fire on credentials-touched turns
                    // leaks secrets like API keys into retrievable embeddings.
                    delegates.invoke { $0.assistantService(self, turnCompletedFor: conversation, userText: userText) }
                }
            }
        }

        // Plan-file revert support: snapshot the live plan into the edit
        // snapshot store at the end of every successful top-level turn so
        // mid-run plan mutations show up in the revert UI alongside any
        // workspace file edits made in the same turn. Sub-agent runs
        // (eventTag != nil) skip this — the parent turn's snapshot covers them.
        if eventTag == nil,
           let pm = planFileManager, pm.hasActivePlan,
           let store = editSnapshotStore {
            pm.snapshot(into: store, conversationID: conversation.id.uuidString)
        }

        // Auto-organize `<workspace>/Documents/` after the turn settles.
        // The agent is encouraged to write authored content there, but the
        // user expects the folder to stay tidy on its own — this is a
        // deterministic, non-LLM sweep that moves loose top-level files
        // into kind-named subfolders (Code/, Notes/, Images/, Data/,
        // Papers/, Other/). Sub-agent runs skip this — the parent turn's
        // sweep covers any sub-agent-authored content.
        //
        // Fire-and-forget on a detached task so a slow disk cannot block
        // the assistant loop. Failures inside `organize` are logged but
        // never thrown — the task swallows them silently.
        if eventTag == nil {
            let workspacePath = settings.workspaceRootPath.trimmedBiscuitsValue
            if !workspacePath.isEmpty {
                let workspaceURL = URL(fileURLWithPath: workspacePath, isDirectory: true)
                Task.detached(priority: .utility) {
                    await DocumentsAutoOrganizer.shared.organize(workspaceRoot: workspaceURL)
                }
            }
        }
    }

    func cancel() {
        activeSendCancellation?.cancel()
        isProcessing = false
        updateToolStatus(.idle, task: "")
        currentActivity = ""
        // Cancel any pending shadow plan generation so a long-running planner
        // HTTP call doesn't keep firing after the user explicitly cancelled.
        shadowPlanTask?.cancel()
        shadowPlanTask = nil
    }

    /// Build a synchronous placeholder ShadowPlan that mounts the card
    /// immediately when the user sends a prompt in Plan Mode, BEFORE the
    /// real LLM-driven planner returns. Without this, a slow, failed, or
    /// misconfigured provider call silently produces no card at all —
    /// which looked like the whole Plan Mode feature was broken.
    ///
    /// The placeholder shows a single "Planning…" phase. The full LLM plan
    /// replaces it in-place when (if) it returns. The class names still say
    /// "ShadowPlan" because the data shape is unchanged from the pre-2026-04
    /// dry-run feature; only the semantics moved (execution is real now —
    /// Plan Mode is a visualization layer).
    static func makePlaceholderShadowPlan(prompt: String, conversationID: UUID?) -> ShadowPlan {
        let goal = prompt
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        let phase = ShadowPlanPhase(
            title: "Planning the steps",
            detail: "Generating a phase-by-phase preview of what the agent is about to do…",
            tools: []
        )
        return ShadowPlan(
            goal: goal.isEmpty ? "Plan Mode" : goal,
            phases: [phase],
            currentPhaseIndex: 0,
            createdAt: Date(),
            conversationID: conversationID
        )
    }

    func resetSessionTokens() {
        sessionTokenTotal = 0
    }

    /// Recompute `sessionTokenTotal` from a conversation snapshot. Called by
    /// `ChatViewModel.restoreCompactedSegment` after the user re-inflates a
    /// previously compacted slice so the cost guard reflects the new size.
    func recomputeSessionTokens(from conversation: Conversation) {
        sessionTokenTotal = MessageWindowUtils.estimateConversationTokens(conversation)
    }

    // MARK: - Grounding (anti-hallucination)

    /// Run the ground checker against the last assistant message in the
    /// conversation, then either annotate or rewrite that message based on
    /// `settings.groundingMode`. Updates the message metadata so the chat
    /// bubble can render the verified pill or correction note. No-op when
    /// the checker is unwired, the mode is `.off`, this is a sub-agent run,
    /// or the last assistant message has no text body.
    private func runGroundingCheckIfEnabled(conversation: inout Conversation, settings: BiscuitsSettings) async {
        let mode = settings.groundingMode
        guard mode != .off, let checker = groundingChecker else { return }
        if eventTag != nil { return }

        // BUG FIX (2026-05-18 audit, HIGH): GroundingChecker.appendLesson
        // persists raw assistant text into `<workspace>/.biscuits/lessons.md`
        // which then survives across sessions. Every other persistence channel
        // (ReplayStore, ConversationExporter, FTS5, MemoryExtractor,
        // MemoryIngestionPipeline, ContextCompactor, SkillReflector,
        // SkillEvolver, SelfLearningCoordinator) gates assistant-text writes
        // behind `conversationTouchedCredentials`. Lessons was the only one
        // missing the gate — pass it through so the checker can redact.
        let conversationTouchedCredentials = toolRouter.codeActNestedCredentialsTouched || conversation.messages.contains { msg in
            (msg.toolCalls ?? []).contains { call in
                AssistantToolRouter.isCredentialsGatedTool(call.name)
            }
        }

        // BUG FIX (grounding-check crash): previously captured `lastIdx`
        // BEFORE the `await checker.check(...)` below and then subscripted
        // `conversation.messages[lastIdx]` AFTER it. Between those lines
        // another code path (ContextCompactor replacing old messages with
        // a summary, the new streaming-router mirror merge, or any other
        // async delegate) could mutate `conversation.messages` — shifting
        // or removing the assistant message we were trying to annotate.
        // Subscripting a stale index on a Swift Array is a hard trap:
        //   Fatal error: Index out of range
        // Capture the message's `id` instead, then re-resolve the index
        // immediately before every mutation. On missing-id (message was
        // deleted) the function becomes a no-op — the grounding metadata
        // is lost for this turn, but the chat doesn't crash.
        guard let preAwaitIdx = conversation.messages.lastIndex(where: { $0.role == .assistant }) else { return }
        let targetMessageID = conversation.messages[preAwaitIdx].id
        let originalText = conversation.messages[preAwaitIdx].text
        let trimmed = originalText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }

        updateToolStatus(.thinking, task: "Verifying claims…")
        currentActivity = "Grounding check"

        let outcome = await checker.check(messageText: trimmed, conversationTouchedCredentials: conversationTouchedCredentials)

        // Re-resolve by id — the pre-await index may no longer be valid.
        guard let idx = conversation.messages.firstIndex(where: { $0.id == targetMessageID }) else {
            BiscuitsLog.assistant.info("Grounding: target assistant message vanished during check — skipping annotation")
            return
        }

        var meta = conversation.messages[idx].metadata ?? MessageMetadata()

        // Apply path corrections that the checker resolved on its own (the
        // file existed but at a different path than the agent claimed). We
        // patch the assistant message text in place so the user gets the
        // right reference, and we DO NOT trigger an auto-retry — the file
        // is already on disk, just at a different location.
        let pathCorrections = outcome.results.compactMap { $0.corrected }
        if !pathCorrections.isEmpty {
            var rewritten = conversation.messages[idx].text
            for (claimed, actual) in pathCorrections {
                rewritten = rewritten.replacingOccurrences(of: claimed, with: actual)
            }
            conversation.messages[idx].text = rewritten
        }

        // Self-heal hints — the checker found a claim that's genuinely
        // false AND knows which tool the agent should have called. Stash
        // them on the side so we can fire `requestsAutoRetry` AFTER we've
        // updated the bubble metadata below.
        let healHints = outcome.results.compactMap { $0.selfHealHint }

        switch outcome.status {
        case .verified:
            meta.groundingStatus = "verified"
        case .corrected:
            meta.groundingStatus = "corrected"
            meta.groundingNote = outcome.note
            if let note = outcome.note {
                switch mode {
                case .preSend:
                    // Rewrite the message text outright. The original streamed
                    // version was already shown via streaming events, but the
                    // canonical history (and any future render) sees only the
                    // corrected version.
                    conversation.messages[idx].text =
                        "I incorrectly stated something. Verified state:\n\(note)\n\nOriginal reply:\n\(originalText)"
                case .postCheck:
                    // Append a small correction footer. When self-heal hints
                    // are present, also tell the user we're auto-retrying so
                    // the "[✗ Grounding check failed]" line isn't a dead end.
                    var footer = "\n\n[✗ Grounding check failed]\n\(note)"
                    if !healHints.isEmpty {
                        footer += "\n\nAuto-retrying to actually create the missing file…"
                    }
                    conversation.messages[idx].text = originalText + footer
                case .off:
                    break
                }
            }
        case .unknown:
            meta.groundingStatus = "unknown"
        }
        conversation.messages[idx].metadata = meta
        delegates.invoke { $0.assistantService(self, conversationDidChange: conversation) }

        // Auto-retry. Concatenate every self-heal hint into a single
        // synthetic prompt and ask the host (ChatViewModel) to re-enter
        // the agent loop with it. The model receives a concrete next-step
        // instruction in its conversation history rather than the user
        // having to read "Grounding check failed" and re-issue manually.
        // Skipped when grounding mode is `.off`; preserved across all
        // other modes since the failure is always actionable.
        if !healHints.isEmpty, mode != .off {
            // Find the user message that triggered this turn so the
            // delegate can tag the retry for telemetry.
            let originalUser = conversation.messages
                .last(where: { $0.role == .user })?.text ?? ""
            let combined = healHints.joined(separator: "\n\n")
            delegates.invoke {
                $0.assistantService(self, requestsAutoRetry: combined, originalUserText: originalUser)
            }
        }
    }

    // MARK: - Replay snapshot helpers (Feature 20)

    /// Snapshot the agent state that's not in the conversation: persona,
    /// collaboration agent, soul.md, memories.md, the tool catalog, and the
    /// model/provider settings (sanitized of credentials). Called once at the
    /// top of `send(...)` before the user message is appended.
    private func buildReplayContext(settings: BiscuitsSettings) async -> ReplayContext {
        let persona = personaManager?.activePersona
        let collab = collaborationManager?.activeAgent
        let soul = await userProfileStore?.loadSoul()
        let memories = await userProfileStore?.loadMemories()
        let toolNames = toolRouter.allToolNames().sorted()
        // Capture the Anthropic-format definitions because that format is the
        // canonical "what the model saw" — it includes input_schema directly.
        let rawDefs = toolRouter.allToolDefinitions(format: .anthropic)
        var defsJSON: [String] = []
        defsJSON.reserveCapacity(rawDefs.count)
        for def in rawDefs {
            if let data = try? JSONSerialization.data(withJSONObject: def),
               let str = String(data: data, encoding: .utf8) {
                defsJSON.append(str)
            }
        }
        return ReplayContext(
            activePersonaID: persona?.id,
            activePersonaName: persona?.name,
            activeCollaborationAgentID: collab?.id,
            activeCollaborationAgentName: collab?.name,
            soulContent: soul,
            memoriesContent: memories,
            toolNames: toolNames,
            toolCatalogHash: ReplayToolHash.hash(toolNames: toolNames),
            toolDefinitionsJSON: defsJSON,
            sanitizedSettings: settings.sanitizedForReplay()
        )
    }

    /// Finalize the in-flight replay builder (if any) and persist the snapshot
    /// to `replayStore`. Called from both the success and error paths of
    /// `send(...)`. Failures during persistence are logged and swallowed —
    /// snapshotting is best-effort and must never break a real turn.
    private func saveReplayIfNeeded(conversationAfter: Conversation) async {
        guard let store = replayStore, let builder = currentReplayBuilder else { return }
        currentReplayBuilder = nil
        let inTok = replayInputTokens > 0 ? replayInputTokens : nil
        let outTok = replayOutputTokens > 0 ? replayOutputTokens : nil
        do {
            _ = try await store.save(
                builder: builder,
                conversationAfter: conversationAfter,
                inputTokens: inTok,
                outputTokens: outTok
            )
        } catch {
            BiscuitsLog.assistant.warning("ReplayStore.save failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Utility Completion (no tools, no streaming)

    /// Lightweight one-shot completion used for utility tasks like memory extraction.
    /// Skips tool definitions, streaming, and the system prompt builder so it costs
    /// the minimum tokens. Returns the assistant's text reply, or nil on failure.
    func utilityCompletion(system: String, user: String) async -> String? {
        let settings = settingsStore.settings
        guard settings.isModelConfigured else { return nil }
        let stub = Conversation(messages: [
            AssistantMessage(role: .user, text: user, provenance: .systemInstruction)
        ])
        // Build a minimal request via the existing provider routers but bypass the
        // global system-prompt builder by overriding it through a temporary captured value.
        do {
            let credential = try await resolveAuthCredential(settings)
            let messages: [[String: Any]]
            if settings.modelProvider.usesAnthropicAPI {
                messages = ModelRequestBuilder.buildAnthropicMessages(stub.messages)
            } else {
                messages = ModelRequestBuilder.buildOpenAIMessages(stub.messages)
            }
            let req: URLRequest
            if settings.modelProvider.usesAnthropicAPI {
                req = try ModelRequestBuilder.buildAnthropicRequest(messages: messages, tools: [], settings: settings, system: system, credential: credential)
            } else if settings.modelProvider.usesGoogleAPI {
                req = try ModelRequestBuilder.buildGoogleRequest(messages: stub.messages, tools: [], settings: settings, system: system, credential: credential)
            } else {
                req = try ModelRequestBuilder.buildOpenAIRequest(messages: messages, tools: [], settings: settings, system: system, credential: credential)
            }
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            let parsed: AssistantMessage
            let argParser: StreamParser.ToolArgumentParser = { [toolRouter] name, rawJSON in
                await toolRouter.parseToolArguments(name: name, rawJSON: rawJSON)
            }
            if settings.modelProvider.usesAnthropicAPI {
                parsed = try await StreamParser.parseAnthropic(data, start: Date(), model: settings.resolvedModelName, parseToolArguments: argParser)
            } else if settings.modelProvider.usesGoogleAPI {
                parsed = try await StreamParser.parseGoogle(data, start: Date(), model: settings.resolvedModelName, parseToolArguments: argParser)
            } else {
                parsed = try await StreamParser.parseOpenAI(data, start: Date(), model: settings.resolvedModelName, parseToolArguments: argParser)
            }
            return parsed.text
        } catch {
            BiscuitsLog.assistant.warning("utilityCompletion failed: \(error.localizedDescription)")
            return nil
        }
    }

    // Closure callbacks removed — replaced by `delegates` (MulticastDelegate<AssistantServiceDelegate>).

    // MARK: - Network-Aware Model Call with Automatic Retry

    private func executeToolCall(_ call: ToolCall,
                                 timeout: TimeInterval,
                                 cancellation: SendCancellationState) async throws -> ToolResultPayload {
        try cancellation.check()
        let task = Task { @MainActor [toolRouter, healingExecutor] () throws -> ToolResultPayload in
            if let healer = healingExecutor {
                return await healer.executeWithHealing(call, using: toolRouter)
            } else {
                return await toolRouter.execute(call)
            }
        }
        cancellation.setToolTask(task)
        defer {
            task.cancel()
            cancellation.clearToolTask()
        }

        do {
            return try await withTaskCancellationHandler {
                try await withThrowingTimeoutThrows(seconds: timeout) {
                    try await task.value
                }
            } onCancel: {
                cancellation.cancel()
            }
        } catch {
            task.cancel()
            if cancellation.isCancelled || Task.isCancelled || Self.isCancellationTransportError(error) {
                throw CancellationError()
            }
            throw error
        }
    }

    /// Calls the model, transparently retrying on transient network failures
    /// (Wi-Fi disconnect, DNS hiccup, temporary server 5xx, 429 rate-limit).
    /// Uses exponential backoff with jitter via `RetryPolicy`.
    private func callModelWithRetry(conversation: Conversation,
                                    settings: BiscuitsSettings,
                                    cancellation: SendCancellationState) async throws -> AssistantMessage {
        try cancellation.check()
        let task = Task { @MainActor [weak self] () throws -> AssistantMessage in
            guard let self else { throw CancellationError() }
            return try await self.callModelWithRetryImpl(
                conversation: conversation,
                settings: settings,
                cancellation: cancellation
            )
        }
        cancellation.setModelTask(task)
        defer {
            task.cancel()
            cancellation.clearModelTask()
        }
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                cancellation.cancel()
            }
        } catch {
            if cancellation.isCancelled || Task.isCancelled || Self.isCancellationTransportError(error) {
                throw CancellationError()
            }
            throw error
        }
    }

    private func callModelWithRetryImpl(conversation: Conversation,
                                        settings: BiscuitsSettings,
                                        cancellation: SendCancellationState) async throws -> AssistantMessage {
        let policy = RetryPolicy.default
        var attempts = 0
        var lastError: Error?

        while attempts < policy.maxAttempts {
            try cancellation.check()
            attempts += 1
            do {
                if settings.supportsStreaming {
                    streamingText = ""
                    let response = try await callModelStreaming(conversation: conversation, settings: settings, cancellation: cancellation) { [weak self] partial in
                        self?.streamingText = partial
                        self?.lastActivityAt = Date()
                    }
                    // Don't clear streamingText here — the `defer` in send() clears it after
                    // the assistant response has been appended to the conversation, which
                    // avoids a one-frame flicker between "streaming bubble disappears" and
                    // "final message appears".
                    return response
                } else {
                    return try await callModel(conversation: conversation, settings: settings, cancellation: cancellation)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if cancellation.isCancelled || Task.isCancelled || Self.isCancellationTransportError(error) {
                    throw CancellationError()
                }
                lastError = error

                // Determine if this error is retryable
                let shouldRetry: Bool
                var retryAfterOverride: TimeInterval?

                if policy.isRetryable(error: error) {
                    shouldRetry = true
                } else if let serviceError = error as? AssistantServiceError,
                          case .apiError(let message) = serviceError {
                    // Try to extract an HTTP status code from the error message
                    if let code = Self.extractHTTPStatusCode(from: message),
                       policy.isRetryable(statusCode: code) {
                        shouldRetry = true
                        // For 429, try to parse a Retry-After hint from the message
                        if code == 429, let ra = Self.extractRetryAfter(from: message) {
                            retryAfterOverride = ra
                        }
                    } else if Self.isRetryableAnthropicStreamError(message) {
                        // Mid-stream Anthropic error events (overloaded_error,
                        // rate_limit_error, api_error) carry no HTTP status code
                        // but represent the same retryable conditions as HTTP 429/529/5xx.
                        shouldRetry = true
                    } else {
                        shouldRetry = false
                    }
                } else {
                    shouldRetry = false
                }

                guard shouldRetry, attempts < policy.maxAttempts else {
                    throw error
                }

                let delay = retryAfterOverride ?? policy.delay(forAttempt: attempts)
                BiscuitsLog.assistant.warning("Transient error on attempt \(attempts)/\(policy.maxAttempts); retrying in \(String(format: "%.1f", delay))s — \(error.localizedDescription)")
                currentActivity = "Network issue — retrying (\(attempts)/\(policy.maxAttempts))"
                updateToolStatus(.thinking, task: "Retrying after transient error…")
                streamingEvents.send(.retryProgress(attempt: attempts, maxAttempts: policy.maxAttempts, delaySeconds: delay))

                let delayNanos = UInt64(delay * 1_000_000_000)
                try await Task.sleep(nanoseconds: delayNanos)
                try cancellation.check()
            }
        }

        // All retries exhausted — throw the last error (should not normally reach here
        // because the guard inside the loop throws, but acts as a safety net).
        throw lastError ?? AssistantServiceError.networkError("All \(policy.maxAttempts) retry attempts exhausted")
    }

    private static func isCancellationTransportError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    // MARK: - Provenance classification for tool results

    /// Map a tool's name to the provenance tag its result should carry in
    /// conversation history. Driven by prefix because tool names follow the
    /// `app_action` convention — `files_read` is a filesystem read,
    /// `browser_read_page` is a web fetch, etc. Unknown tools fall back to
    /// the generic `.toolResult`.
    ///
    /// This is a static helper so it can be exercised from tests without
    /// spinning up a full service instance.
    static func provenanceForToolResult(of toolName: String) -> InputProvenance {
        // File-read / notes-read / code-view all pull content off the
        // workspace disk. Mark `.sourceRead` — the bytes may have been
        // written by a prior turn or a user import.
        let sourceReadPrefixes = ["files_read", "files_search", "notes_read",
                                  "notes_open", "code_view", "code_open",
                                  "code_read"]
        if sourceReadPrefixes.contains(where: { toolName.hasPrefix($0) }) {
            return .sourceRead
        }
        // Browser tools and web search pull text the user never
        // approved. Classic prompt-injection surface.
        if toolName.hasPrefix("browser_") || toolName == "web_search" {
            return .webFetch
        }
        // Everything else — database queries, terminal output, email
        // bodies, MCP resource fetches, custom HTTP tools. All of these
        // carry third-party data in their payload.
        return .toolResult
    }

    /// Try to extract an HTTP status code from an error message string.
    /// Looks for patterns like "HTTP 429", "status 503", "status_code: 500".
    private static func extractHTTPStatusCode(from message: String) -> Int? {
        let patterns = [
            #"(?i)HTTP\s+(\d{3})"#,
            #"(?i)status[\s_:]+(\d{3})"#,
            #"(?i)(\d{3})\s+(Too Many Requests|Internal Server Error|Bad Gateway|Service Unavailable)"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
               let range = Range(match.range(at: 1), in: message),
               let code = Int(message[range]) {
                return code
            }
        }
        return nil
    }

    /// Try to parse a Retry-After value (in seconds) from an error message.
    /// Looks for "Retry-After: 5" or "retry_after: 2.5" style hints.
    private static func extractRetryAfter(from message: String) -> TimeInterval? {
        let pattern = #"(?i)retry[\-_\s]*after[\s:]+(\d+\.?\d*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
              let range = Range(match.range(at: 1), in: message),
              let seconds = Double(message[range]) else { return nil }
        // Clamp to a sane range: at least 1s, at most 120s
        return max(1.0, min(seconds, 120.0))
    }

    /// Detect retryable Anthropic mid-stream error events that arrive as
    /// `apiError("Anthropic overloaded_error: ...")` without an HTTP status code.
    /// These are the streaming equivalents of HTTP 429/529/5xx and should be retried.
    private static func isRetryableAnthropicStreamError(_ message: String) -> Bool {
        let retryableKinds = ["overloaded_error", "rate_limit_error", "api_error"]
        let lower = message.lowercased()
        return retryableKinds.contains { lower.contains($0) }
    }

    private func callModel(conversation: Conversation,
                           settings: BiscuitsSettings,
                           cancellation: SendCancellationState) async throws -> AssistantMessage {
        try cancellation.check()
        let start = Date()
        let lastUserMessage = conversation.messages.last(where: { $0.role == .user })?.text
        // Complexity classifier was simplified — see ComplexityClassifier.swift.
        // Autonomous turns get `.complex`; everything else gets `.standard`. The
        // `.trivial` path was removed because it skipped soul/memories (risky)
        // and the per-turn classification work was contributing to the white-screen
        // regression.
        let complexity: RequestComplexity = forceComplexClassification ? .complex : .standard
        let soul = await userProfileStore?.loadSoul()
        let memories = await userProfileStore?.loadMemories()
        let projectContext = conversation.projectID.flatMap { projectContextProvider?($0) }
        // SLL per-turn skill retrieval was REMOVED here — `retrieveSkillsForMessage`
        // launches embedding + vector-search work on every send, which contributed
        // to the white-screen regression. Skill retrieval / catalog rebuild is now
        // handled exclusively by `IdleLearningScheduler` calling
        // `SelfLearningCoordinator.runIdleCycle()`.
        let promptBlocks = SystemPromptBuilder.buildSystemPromptBlocks(settings, userMessage: lastUserMessage, soul: soul, memories: memories, stickyPreamble: conversation.stickyPreamble, projectContext: projectContext, complexity: complexity, personaManager: personaManager, collaborationManager: collaborationManager, pluginManager: pluginManager, customToolManager: customToolManager, retrievalEngine: retrievalEngine, testHarness: testHarness, planFileManager: planFileManager, intelligentRouter: intelligentRouter)
        let system = promptBlocks.flatString
        lastSystemPromptSnapshot = system

        // Tool definitions: standard → intent-filtered (OpenAI) or full (Anthropic
        // for cache-prefix stability), complex → all.
        let format: ToolDefinitionFormat = settings.modelProvider.usesAnthropicAPI ? .anthropic : .openAI
        var tools: [[String: Any]]
        switch complexity {
        case .complex:
            tools = toolRouter.allToolDefinitions(format: format)
        case .standard:
            if settings.modelProvider.usesAnthropicAPI {
                tools = toolRouter.allToolDefinitions(format: format)
            } else {
                tools = toolRouter.relevantToolDefinitions(
                    for: lastUserMessage ?? "",
                    format: format,
                    recentToolCallNames: ComplexityClassifier.recentToolCallNames(in: conversation)
                )
            }
        case .trivial:
            // Kept for source-compat with the enum — folded into standard/intent-filtered.
            tools = toolRouter.relevantToolDefinitions(
                for: lastUserMessage ?? "",
                format: format,
                recentToolCallNames: ComplexityClassifier.recentToolCallNames(in: conversation)
            )
        }
        // Credentials + `history_read` are EXCLUDED from the default
        // catalog (see `AssistantToolRouter.removeGatedCredentialTools`)
        // so Claude cannot speculatively call `history_read` every turn,
        // fire the credentials unlock scrim, and wedge the UI. Union
        // them back in ONLY when the user's current message explicitly
        // asks for credential or history operations.
        if let msg = lastUserMessage, toolRouter.messageHasCredentialIntent(msg) {
            let credDefs = toolRouter.credentialToolDefinitions(format: format)
            if !credDefs.isEmpty {
                let existingNames: Set<String> = Set(tools.compactMap { def in
                    if let fn = def["function"] as? [String: Any], let n = fn["name"] as? String {
                        return n
                    }
                    return def["name"] as? String
                })
                var addedCredNames: Set<String> = []
                for def in credDefs {
                    let name: String? = {
                        if let fn = def["function"] as? [String: Any], let n = fn["name"] as? String { return n }
                        return def["name"] as? String
                    }()
                    if let n = name, !existingNames.contains(n) {
                        tools.append(def)
                        addedCredNames.insert(n)
                    }
                }
                // Re-cap after the union — `allToolDefinitions` and
                // `relevantToolDefinitions` both stop at 128 for OpenAI, but
                // appending credentials/history on top can push the count to
                // 129+ and trip the API's `array_above_max_length` 400 the
                // user sees as "Status 400: Invalid 'tools': array too long".
                if format == .openAI {
                    tools = AssistantToolRouter.enforceOpenAIToolCap(tools, priorityNames: addedCredNames)
                }
            }
        }

        // Sliding window over the conversation history. Keep the last 6 turn pairs.
        let windowedMsgs = MessageWindowUtils.windowedMessages(conversation.messages, maxTurnPairs: 6)

        // Build messages in the right format for the provider
        let messages: [[String: Any]]
        if settings.modelProvider.usesAnthropicAPI {
            messages = ModelRequestBuilder.buildAnthropicMessages(windowedMsgs)
        } else {
            messages = ModelRequestBuilder.buildOpenAIMessages(windowedMsgs)
        }

        // Resolve the auth credential — API key or OAuth token
        let authCredential = try await resolveAuthCredential(settings)

        let request: URLRequest
        if settings.modelProvider.usesAnthropicAPI {
            request = try ModelRequestBuilder.buildAnthropicRequest(messages: messages, tools: tools, settings: settings, system: system, credential: authCredential, systemContent: promptBlocks.anthropicSystemContent, pluginManager: pluginManager)
        } else if settings.modelProvider.usesGoogleAPI {
            request = try ModelRequestBuilder.buildGoogleRequest(messages: windowedMsgs, tools: tools, settings: settings, system: system, credential: authCredential)
        } else {
            request = try ModelRequestBuilder.buildOpenAIRequest(messages: messages, tools: tools, settings: settings, system: system, credential: authCredential)
        }

        let data: Data
        let http: HTTPURLResponse
        try cancellation.check()
        if let apiGateway {
            (data, http) = try await apiGateway.execute(service: "llm", request: request)
        } else {
            let (d, resp) = try await session.data(for: request)
            data = d
            guard let r = resp as? HTTPURLResponse else {
                throw AssistantServiceError.networkError("Non-HTTP response")
            }
            http = r
        }
        try cancellation.check()
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if http.statusCode == 401 { throw AssistantServiceError.apiError("Authentication failed (401). Check your API key or re-login with OAuth.") }
            throw AssistantServiceError.apiError("Status \(http.statusCode): \(String(body.prefix(400)))")
        }

        let argParser: StreamParser.ToolArgumentParser = { [toolRouter] name, rawJSON in
            await toolRouter.parseToolArguments(name: name, rawJSON: rawJSON)
        }
        try cancellation.check()
        let parsed: AssistantMessage
        if settings.modelProvider.usesAnthropicAPI {
            parsed = try await StreamParser.parseAnthropic(data, start: start, model: settings.resolvedModelName, parseToolArguments: argParser)
        } else if settings.modelProvider.usesGoogleAPI {
            parsed = try await StreamParser.parseGoogle(data, start: start, model: settings.resolvedModelName, parseToolArguments: argParser)
        } else {
            parsed = try await StreamParser.parseOpenAI(data, start: start, model: settings.resolvedModelName, parseToolArguments: argParser)
        }

        // Emit streaming events so the UI displays the response in the chat
        // bubble even when the non-streaming path is used (e.g. streamingEnabled
        // is off). Without these events the ChatViewModel never inserts a
        // placeholder message and the response can appear missing.
        streamingEvents.send(.started(messageID: parsed.id))
        if !parsed.text.isEmpty {
            streamingEvents.send(.contentDelta(messageID: parsed.id, delta: parsed.text))
        }
        if let toolCalls = parsed.toolCalls {
            for call in toolCalls {
                streamingEvents.send(.toolCallReady(messageID: parsed.id, call: call))
            }
        }
        streamingEvents.send(.done(messageID: parsed.id))

        return parsed
    }

    // MARK: - Streaming

    private func callModelStreaming(
        conversation: Conversation,
        settings: BiscuitsSettings,
        cancellation: SendCancellationState,
        onDelta: @escaping (String) -> Void
    ) async throws -> AssistantMessage {
        try cancellation.check()
        let start = Date()
        let lastUserMessage = conversation.messages.last(where: { $0.role == .user })?.text
        // Complexity classifier was simplified — autonomous → .complex, else .standard.
        // SLL per-turn retrieval was removed; runs only on idle now.
        let complexity: RequestComplexity = forceComplexClassification ? .complex : .standard
        let soul = await userProfileStore?.loadSoul()
        let memories = await userProfileStore?.loadMemories()
        let projectContext = conversation.projectID.flatMap { projectContextProvider?($0) }
        let promptBlocks = SystemPromptBuilder.buildSystemPromptBlocks(settings, userMessage: lastUserMessage, soul: soul, memories: memories, stickyPreamble: conversation.stickyPreamble, projectContext: projectContext, complexity: complexity, personaManager: personaManager, collaborationManager: collaborationManager, pluginManager: pluginManager, customToolManager: customToolManager, retrievalEngine: retrievalEngine, testHarness: testHarness, planFileManager: planFileManager, intelligentRouter: intelligentRouter)
        let system = promptBlocks.flatString
        lastSystemPromptSnapshot = system

        // For Anthropic, send the full tool catalog so the cache prefix stays stable
        // across turns. relevantToolDefinitions varies with the user message and would
        // otherwise invalidate the prompt cache on every request.
        let format: ToolDefinitionFormat = settings.modelProvider.usesAnthropicAPI ? .anthropic : .openAI
        var tools: [[String: Any]]
        switch complexity {
        case .complex:
            tools = toolRouter.allToolDefinitions(format: format)
        case .standard:
            if settings.modelProvider.usesAnthropicAPI {
                tools = toolRouter.allToolDefinitions(format: format)
            } else {
                tools = toolRouter.relevantToolDefinitions(
                    for: lastUserMessage ?? "",
                    format: format,
                    recentToolCallNames: ComplexityClassifier.recentToolCallNames(in: conversation)
                )
            }
        case .trivial:
            tools = toolRouter.relevantToolDefinitions(
                for: lastUserMessage ?? "",
                format: format,
                recentToolCallNames: ComplexityClassifier.recentToolCallNames(in: conversation)
            )
        }
        // Credentials + `history_read` are EXCLUDED from the default
        // catalog (see `AssistantToolRouter.removeGatedCredentialTools`)
        // so Claude cannot speculatively call `history_read` every turn,
        // fire the credentials unlock scrim, and wedge the UI. Union
        // them back in ONLY when the user's current message explicitly
        // asks for credential or history operations.
        if let msg = lastUserMessage, toolRouter.messageHasCredentialIntent(msg) {
            let credDefs = toolRouter.credentialToolDefinitions(format: format)
            if !credDefs.isEmpty {
                let existingNames: Set<String> = Set(tools.compactMap { def in
                    if let fn = def["function"] as? [String: Any], let n = fn["name"] as? String {
                        return n
                    }
                    return def["name"] as? String
                })
                var addedCredNames: Set<String> = []
                for def in credDefs {
                    let name: String? = {
                        if let fn = def["function"] as? [String: Any], let n = fn["name"] as? String { return n }
                        return def["name"] as? String
                    }()
                    if let n = name, !existingNames.contains(n) {
                        tools.append(def)
                        addedCredNames.insert(n)
                    }
                }
                if format == .openAI {
                    tools = AssistantToolRouter.enforceOpenAIToolCap(tools, priorityNames: addedCredNames)
                }
            }
        }

        let windowedMsgs = MessageWindowUtils.windowedMessages(conversation.messages, maxTurnPairs: 6)
        let authCredential = try await resolveAuthCredential(settings)

        let request: URLRequest
        if settings.modelProvider.usesAnthropicAPI {
            let messages = ModelRequestBuilder.buildAnthropicMessages(windowedMsgs)
            request = try ModelRequestBuilder.buildAnthropicRequest(messages: messages, tools: tools, settings: settings, system: system, credential: authCredential, stream: true, systemContent: promptBlocks.anthropicSystemContent, pluginManager: pluginManager)
        } else if settings.modelProvider.usesGoogleAPI {
            request = try ModelRequestBuilder.buildGoogleStreamRequest(messages: windowedMsgs, tools: tools, settings: settings, system: system, credential: authCredential)
        } else {
            let messages = ModelRequestBuilder.buildOpenAIMessages(windowedMsgs)
            request = try ModelRequestBuilder.buildOpenAIRequest(messages: messages, tools: tools, settings: settings, system: system, credential: authCredential, stream: true)
        }

        // SSRF: settings-derived host (LLM provider URL chosen by the user
        // in settings, not by the agent). Out of scope for SSRFGuardedFetcher.
        try cancellation.check()
        let (bytes, resp) = try await session.bytes(for: request)
        guard let http = resp as? HTTPURLResponse else {
            throw AssistantServiceError.networkError("Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            // Collect error body from stream
            var errorData = Data()
            for try await byte in bytes {
                try cancellation.check()
                errorData.append(byte)
                if errorData.count > 2000 { break }
            }
            let body = String(data: errorData, encoding: .utf8) ?? ""
            if http.statusCode == 401 { throw AssistantServiceError.apiError("Authentication failed (401). Check your API key or re-login with OAuth.") }
            throw AssistantServiceError.apiError("Status \(http.statusCode): \(String(body.prefix(400)))")
        }

        var accumulatedText = ""
        // Accumulator for OpenAI-format reasoning_content streams (DeepSeek
        // V3.2 thinking mode, OpenRouter routes that pass it through). Stays
        // empty for providers that don't surface CoT — so attaching it to
        // the final AssistantMessage is a no-op when not in use.
        var accumulatedReasoning = ""
        var accumulatedToolCalls: [ToolCall] = []
        // Partial tool call accumulators (OpenAI sends tool calls in chunks)
        var partialToolCalls: [Int: (id: String, name: String, args: String)] = [:]
        // Anthropic tool block accumulators (Anthropic streams tool input via input_json_delta)
        var anthropicPartialBlocks: [Int: (id: String, name: String, args: String)] = [:]
        // Token metrics tracking
        var metrics = StreamingMetrics(startTime: start)
        streamingMetrics = metrics

        // Stable id for the in-progress assistant message. ChatViewModel inserts a
        // placeholder with this id on `.started`, then mutates its text in place as
        // `.contentDelta` events arrive — so the bubble grows token-by-token in the
        // real conversation rather than a separate ghost view.
        let messageID = UUID()
        streamingEvents.send(.started(messageID: messageID))

        // Local closures the parsers call for each text fragment / tool call. They
        // both forward to the live event stream AND drive the cumulative-text
        // callback so existing subscribers (e.g. AppCoordinator throttled broadcast
        // to local web/gateway) keep working unchanged.
        let emitDelta: (String) -> Void = { [streamingEvents] delta in
            streamingEvents.send(.contentDelta(messageID: messageID, delta: delta))
        }
        let emitToolReady: (ToolCall) -> Void = { [streamingEvents] call in
            streamingEvents.send(.toolCallReady(messageID: messageID, call: call))
        }
        let sseArgParser: StreamParser.ToolArgumentParser = { [toolRouter] name, rawJSON in
            await toolRouter.parseToolArguments(name: name, rawJSON: rawJSON)
        }

        // Hard cap on accumulated streaming bytes to prevent OOM from a
        // malicious or buggy provider that never sends [DONE]. 16 MiB is
        // generous — normal model outputs top out well under 1 MiB.
        let maxStreamingBytes = 16 * 1024 * 1024

        for try await line in bytes.lines {
            try cancellation.check()
            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst(6))
            if payload == "[DONE]" { break }

            // Bound-check: abort if accumulated text + reasoning exceeds the cap.
            let totalBytes = accumulatedText.utf8.count + accumulatedReasoning.utf8.count
            if totalBytes > maxStreamingBytes {
                BiscuitsLog.assistant.error("Streaming response exceeded \(maxStreamingBytes) byte cap — aborting stream")
                throw AssistantServiceError.apiError("Streaming response exceeded maximum size (\(maxStreamingBytes / (1024*1024)) MiB). The response may be from a stuck or malicious endpoint.")
            }

            guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
                // Surface dropped chunks for debugging — silent skips here used to mask
                // provider format mismatches and partial-frame bugs.
                BiscuitsLog.assistant.debug("Dropped SSE chunk (provider: \(settings.modelProvider.rawValue, privacy: .public)): \(payload.prefix(200), privacy: .private)")
                continue
            }

            if settings.modelProvider.usesAnthropicAPI {
                try await StreamParser.parseAnthropicSSE(json, text: &accumulatedText, toolCalls: &accumulatedToolCalls,
                                        partialBlocks: &anthropicPartialBlocks, metrics: &metrics,
                                        onTextDelta: emitDelta, onToolReady: emitToolReady, parseToolArguments: sseArgParser)
            } else if settings.modelProvider.usesGoogleAPI {
                await StreamParser.parseGoogleSSE(json, text: &accumulatedText, toolCalls: &accumulatedToolCalls,
                                     metrics: &metrics, onTextDelta: emitDelta, onToolReady: emitToolReady, parseToolArguments: sseArgParser)
            } else {
                StreamParser.parseOpenAISSE(json, text: &accumulatedText, reasoningContent: &accumulatedReasoning,
                               partialToolCalls: &partialToolCalls,
                               metrics: &metrics, onTextDelta: emitDelta)
            }

            streamingMetrics = metrics
            streamingEvents.send(.metricsUpdate(metrics))
            onDelta(accumulatedText)
            try cancellation.check()
        }
        try cancellation.check()

        // Finalize OpenAI partial tool calls. OpenAI doesn't have a "block_stop"
        // event so we collect them once at the end and emit toolCallReady here.
        // Argument JSON is routed through `toolRouter.parseToolArguments` so the
        // self-repair layer can fix malformed payloads from weak models.
        if !settings.modelProvider.usesAnthropicAPI && !settings.modelProvider.usesGoogleAPI {
            for (_, partial) in partialToolCalls.sorted(by: { $0.key < $1.key }) {
                let args = await toolRouter.parseToolArguments(name: partial.name, rawJSON: partial.args)
                let call = ToolCall(id: partial.id, name: partial.name, arguments: args)
                accumulatedToolCalls.append(call)
                streamingEvents.send(.toolCallReady(messageID: messageID, call: call))
            }
        }

        // If the stream completed but we got nothing — no text, no tool calls — at least
        // surface a placeholder so the assistant bubble isn't an invisible blank.
        if accumulatedText.isEmpty && accumulatedToolCalls.isEmpty {
            BiscuitsLog.assistant.warning("Stream completed with empty response (no text, no tool calls) — provider: \(settings.modelProvider.rawValue, privacy: .public), model: \(settings.resolvedModelName, privacy: .public)")
            accumulatedText = "(model returned an empty response)"
            streamingEvents.send(.contentDelta(messageID: messageID, delta: accumulatedText))
        }

        streamingMetrics = nil
        streamingEvents.send(.done(messageID: messageID))
        return AssistantMessage(
            id: messageID,
            role: .assistant,
            text: accumulatedText,
            toolCalls: accumulatedToolCalls.isEmpty ? nil : accumulatedToolCalls,
            metadata: MessageMetadata(
                modelUsed: settings.resolvedModelName,
                tokensUsed: metrics.totalTokens > 0 ? metrics.totalTokens : nil,
                latencyMs: Date().timeIntervalSince(start) * 1000,
                inputTokens: metrics.inputTokens > 0 ? metrics.inputTokens : nil,
                outputTokens: metrics.outputTokens > 0 ? metrics.outputTokens : nil,
                cacheCreationInputTokens: metrics.cacheCreationInputTokens > 0 ? metrics.cacheCreationInputTokens : nil,
                cacheReadInputTokens: metrics.cacheReadInputTokens > 0 ? metrics.cacheReadInputTokens : nil
            ),
            reasoningContent: accumulatedReasoning.isEmpty ? nil : accumulatedReasoning
        )
    }


    /// Resolve the authentication credential based on settings.
    /// Returns the bearer token or API key string. Throws an actionable error
    /// if no credential is available — local providers (Ollama, LM Studio, custom)
    /// are exempt because they don't require auth.
    private func resolveAuthCredential(_ settings: BiscuitsSettings) async throws -> String {
        if settings.usesOAuth, let oauth = oauthManager, let provider = settings.modelProvider.oauthProvider {
            let token = try await oauth.validToken(for: provider, googleClientID: settings.googleClientID)
            return token.accessToken
        }
        // Try the in-memory settings key first
        let key = settings.apiKey.trimmedBiscuitsValue
        if !key.isEmpty { return key }
        // Fallback: try the Keychain (key saved during setup but may not have been persisted to settings JSON)
        if let keychainKey = CredentialStore.shared.loadAPIKey(for: settings.modelProvider.rawValue),
           !keychainKey.trimmedBiscuitsValue.isEmpty {
            return keychainKey
        }
        // Local providers don't need a credential — let them through with empty.
        let provider = settings.modelProvider
        if provider == .ollama || provider == .lmStudio || provider == .custom || provider == .none {
            return ""
        }
        BiscuitsLog.assistant.warning("No credential for \(provider.rawValue, privacy: .public) — checked in-memory settings + Keychain")
        throw AssistantServiceError.apiError(
            "No API key configured for \(provider.title). Open Settings → AI Provider and paste your key."
        )
    }


    /// Auto-select the best collaboration agent based on the user's message.
    /// Personas are user-controlled only — they must be activated explicitly via
    /// the UI or by the user saying "ask my lawyer", "switch to ..." etc.
    /// Keyword-based auto-detection of personas is disabled.
    private func autoSelectAgent(for message: String) {
        // Skip if something is already active
        if collaborationManager?.activeAgent != nil { return }
        if personaManager?.activePersona != nil { return }

        // Check for explicit persona switch ("ask my lawyer", "switch to ...")
        // This is user-initiated — they're deliberately requesting a persona.
        if let persona = personaManager?.detectExplicitSwitch(message: message) {
            personaManager?.activate(persona)
            return
        }

        // Score collaboration agents if available
        if let catalog = collaborationManager?.catalog, !catalog.agents.isEmpty {
            let lower = message.lowercased()
            let words = Set(lower.split(separator: " ").map(String.init))

            var bestAgent: CollaborationAgent?
            var bestScore = 0

            for agent in catalog.agents {
                var score = 0
                let fields = [agent.name, agent.description, agent.vibe, agent.division]
                for field in fields {
                    let fieldWords = Set(field.lowercased().split(separator: " ").map(String.init))
                    score += words.intersection(fieldWords).count
                }
                // Bonus for substring match in description/vibe
                if agent.description.lowercased().split(separator: " ").contains(where: { lower.contains($0) && $0.count > 3 }) {
                    score += 1
                }
                if score > bestScore {
                    bestScore = score
                    bestAgent = agent
                }
            }

            // Require at least 2 word overlaps to activate
            if bestScore >= 2, let agent = bestAgent {
                collaborationManager?.activate(agentID: agent.id)
                return
            }
        }
    }


}
