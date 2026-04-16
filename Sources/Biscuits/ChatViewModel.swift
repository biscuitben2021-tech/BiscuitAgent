import Foundation
import Combine

enum AppPhase: Equatable { case setup, chat }

@MainActor
final class ChatViewModel: ObservableObject {
    @Published private(set) var phase: AppPhase
    @Published var conversations: [Conversation] = []
    @Published var activeConversation: Conversation?
    @Published var isProcessing = false
    @Published var inputText = ""
    @Published var errorMessage: String?
    @Published private(set) var streamingText: String = ""
    @Published private(set) var streamingMetrics: StreamingMetrics?
    @Published private(set) var currentActivity: String = ""
    @Published private(set) var sessionTokenTotal: Int = 0
    @Published var pendingMCPApproval: MCPApprovalRequest?
    @Published var isAutonomousMode = false
    /// Mirrors `speechService.state` so ChatView and DesktopView can redraw based on STT state without observing the service directly.
    @Published private(set) var speechState: SpeechState = .idle
    /// Set by the activity panel when the user clicks an event. ChatView observes
    /// this and scrolls the message list to the matching message, then clears it.
    @Published var pendingScrollToMessageID: UUID?
    /// Latest compaction event delivered by `ContextCompactor`. ChatView watches
    /// this so the compaction banner can animate in the moment it fires (the
    /// active conversation's `compactedHistory` is the persistent source of
    /// truth — this published value just gives the UI a transient kick).
    @Published var lastCompactionEvent: CompactionEvent?
    /// Set by ChatView when the user taps the compaction banner. The expand
    /// sheet binds to this; nil = closed.
    @Published var inspectingCompactedSegment: CompactedSegment?
    /// Conversation pair the user has asked to compare side-by-side via the
    /// `/compare <fork_id>` slash command. ChatView binds a sheet to this.
    @Published var pendingComparison: ConversationComparison?
    /// Snapshot the user wants to replay (Feature 20). Set when the user types
    /// `/replay <turnID>` or picks one from the replay browser. ChatView binds
    /// a sheet to this; the sheet hosts `ReplayView` for read-only scrubbing
    /// and the modified-prompt re-run flow.
    @Published var pendingReplay: ReplaySnapshot?
    /// Conversation the user is closing via the "Close fork" flow. The sheet
    /// presents merge / discard / cancel options.
    @Published var closingFork: Conversation?
    /// Set by AppCoordinator after the snapshot capture is built. ChatViewModel
    /// updates `currentBranch` on it whenever the active conversation changes
    /// so file edits made inside a fork are tagged with that fork's branch.
    weak var snapshotCapture: EditSnapshotCapture?
    /// Wired by AppCoordinator. Drives the resume banner: AppCoordinator hands
    /// us the snapshot via `presentResumeBanner`, the user clicks Discard, and
    /// we call `clear()` here so the banner doesn't reappear next launch.
    var autonomousPersistence: AutonomousStatePersistence?
    /// Snapshot of an interrupted autonomous run loaded from disk on launch.
    /// When non-nil, ChatView shows a banner with Resume / Discard / View Plan
    /// buttons. Cleared on any of those actions.
    @Published var pendingResumeSnapshot: AutonomousLoopSnapshot?
    /// Bound to a sheet that shows the persisted plan when the user clicks
    /// "View Plan" on the resume banner. Holds the same snapshot until closed.
    @Published var resumePlanInspection: AutonomousLoopSnapshot?
    @Published var lastExportResult: ExportFeedback?

    let settingsStore: BiscuitsSettingsStore
    let assistantService: AssistantService
    let toolRouter: AssistantToolRouter
    let critiqueService: SelfCritiqueService
    let autonomousLoop: AutonomousAgentLoop
    /// Manus-style live plan file (`plan.md`). Built here so SwiftUI views can
    /// `@ObservedObject` it directly; the `LinuxBridge` is wired in later by
    /// `AppCoordinator` after `WorkspaceBootstrap` runs. Until that happens
    /// the manager is in-memory only — fine for tests / gateway-only paths.
    let planFileManager: PlanFileManager
    /// Hierarchical goal stack injected by `AppCoordinator`. Same instance is
    /// shared with `GoalStackProvider` (registered with `toolRouter` so the
    /// model can drive sub-goals via `goal_*` tools) and with the autonomous
    /// loop (which mirrors `tasks` 1:1 into it and triggers in-process
    /// backtracks on per-task error-budget exhaustion).
    let goalStack: GoalStack
    let speechService: SpeechToTextService
    /// Wired by AppCoordinator. Scores agent-emitted clarifying questions
    /// before they reach the user, suppressing unnecessary ones and surfacing
    /// the borderline ones with a one-click "Skip & assume" affordance.
    var uncertaintyCalibrator: UncertaintyCalibrator?
    var ingestionPipeline: MemoryIngestionPipeline?
    /// Set by AppCoordinator / IntelligenceBootstrap. Pre-send workflow
    /// similarity matcher for the learning cycle.
    var workflowMatcher: WorkflowMatcher?
    /// Set by AppCoordinator / IntelligenceBootstrap. Post-turn workflow
    /// recorder for the learning cycle.
    var workflowTracker: WorkflowTracker?
    /// Set by AppCoordinator. Passive collector that exports high-quality
    /// finished turns as fine-tuning JSONL when the user opts in. Optional so
    /// gateway/test paths can construct the view-model without it.
    var trainingDataMiner: TrainingDataMiner?
    /// Autonomous task runner for long-running AGI-style tasks.
    /// Set by AppCoordinator. Enables the `/auto` slash command.
    var taskRunner: AutonomousTaskRunner?
    /// Scheduled task manager. Set by AppCoordinator. Enables the
    /// `/schedule`, `/schedules`, and `/unschedule` slash commands.
    var taskScheduler: TaskScheduler?
    /// Latest single-turn self-critique score, captured during the critique
    /// loop and consumed by the training data miner once the turn finishes.
    /// Cleared at the start of every new send. `nil` means self-critique is
    /// disabled or did not run for this turn.
    var lastTurnCritiqueScore: Double?
    /// Non-blocking workflow suggestion shown as a banner. The user can accept
    /// or dismiss without interrupting the normal send flow.
    @Published var pendingWorkflowSuggestion: WorkflowSuggestion?

    struct WorkflowSuggestion: Identifiable, Equatable {
        let id = UUID()
        let patternName: String
        let pattern: WorkflowPattern

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }
    /// Set by AppCoordinator after MCPConnectionTool is registered. Allows the gateway
    /// to swap the approval delegate temporarily for platform-initiated turns.
    weak var mcpConnectionTool: MCPConnectionTool?
    /// Set by AppCoordinator. Used by `exportConversation` to drop the rendered
    /// payload into `/root/Workspace/Exports/`. Optional so the gateway/test
    /// paths that don't have a workspace can still construct the view-model.
    weak var workspaceOrganizer: WorkspaceOrganizer?
    /// Set by AppCoordinator. Used by `send()` to record the user's prompt into
    /// the shadow run buffer when shadow mode is on, and by
    /// `replayLastShadowRun()` to read the captured prompts back out. Optional
    /// for the same reason as above — non-app callers (gateway, tests) can
    /// construct the view-model without a VMState.
    weak var vmState: VMState?
    /// Wired by AppCoordinator after the CodeAct executor is built. Held weakly
    /// so the chat view-model doesn't extend its lifetime — the executor is
    /// owned by AppCoordinator. Used by `deleteConversation` to wipe a
    /// conversation's Python pickle state, and by `appendCodeActOutput` only
    /// for nil-safety on tests / gateway-only paths.
    weak var codeActExecutor: CodeActExecutor?
    /// Live stdout/stderr per in-flight `python_act` call, keyed by
    /// `toolCallID`. Mutated by `appendCodeActOutput` (driven by the executor's
    /// Combine subject) and read by `CodeActCallView` to render the live
    /// output card. Stale entries are not actively cleaned up — once the
    /// matching message is no longer on screen, the dict entry is harmless.
    @Published private(set) var codeActLiveOutputs: [String: CodeActLiveOutput] = [:]

    /// Per-call live output buffer. Two strings instead of an interleaved log
    /// so the UI can colour stderr separately without re-parsing.
    struct CodeActLiveOutput: Equatable {
        var stdout: String = ""
        var stderr: String = ""
    }
    /// Self-test harness — wired by AppCoordinator. Surfaces the chat header
    /// "Tests: X/Y" pill and provides the read-side reference for the
    /// system-prompt baseline summary. Optional so the gateway/test paths can
    /// construct the view-model without a workspace.
    weak var testHarness: TestHarness?
    let conversationStore: ConversationStore

    // MARK: - Sidebar search state
    /// Bound to the sidebar search field. Mutated directly from the view; the
    /// view's `.task(id:)` modifier debounces it before calling `runSearch()`.
    @Published var searchQuery: String = ""
    /// Most recent set of FTS hits, ordered by relevance. Empty when the
    /// search field is empty or when nothing matched.
    @Published var searchResults: [SearchHit] = []
    /// True while a debounced search is in flight — drives the spinner in the
    /// search bar so the user knows typing is being processed.
    @Published var isSearching: Bool = false
    private var cancellables = Set<AnyCancellable>()
    var sendTask: Task<Void, Never>?

    // Self-critique single-turn state
    struct PendingSingleTurnCritique: Identifiable, Equatable {
        let id = UUID()
        let result: CritiqueResult
        let originalUserText: String
    }
    @Published var pendingSingleTurnCritique: PendingSingleTurnCritique?
    @Published var isCritiquing: Bool = false
    var singleTurnCritiqueIterations: Int = 0
    var pendingContinueContinuation: CheckedContinuation<ContinueDecision, Never>?

    // MARK: - Calibrator Question State

    /// A clarifying question the agent emitted that the calibrator scored as
    /// `.preferable` or `.necessary`. ChatView binds `ClarificationBannerView`
    /// to this; nil = no pending question. `.unnecessary` verdicts are
    /// suppressed before they ever reach this property.
    struct PendingClarification: Identifiable, Equatable {
        let id = UUID()
        let messageID: UUID
        let conversationID: UUID
        let question: String
        let assumption: String
        let reasoning: String
        let verdict: CalibratorVerdict
        let userGoal: String
    }
    @Published var pendingClarification: PendingClarification?
    /// Tracks whether the user typed a reply to the most recent clarification
    /// (vs. dismissed it via Skip & Assume). Used by `recordTurnForMining` and
    /// the calibrator metrics so the answer-rate stays accurate.
    var awaitingClarificationAnswer: Bool = false

    init(settingsStore: BiscuitsSettingsStore, conversationStore: ConversationStore = .shared,
         eventStore: AgentEventStore? = nil, permissionMatrix: PermissionMatrix? = nil,
         goalStack: GoalStack) {
        self.settingsStore = settingsStore
        self.conversationStore = conversationStore
        self.goalStack = goalStack
        self.toolRouter = AssistantToolRouter(settingsStore: settingsStore)
        self.toolRouter.permissionMatrix = permissionMatrix
        // Hand the router its event-store reference so cache hits get logged
        // with `cached: true` directly from `execute(_:)` (skipping
        // `AssistantService`'s normal toolCall log on cache hits).
        self.toolRouter.eventStore = eventStore
        self.assistantService = AssistantService(settingsStore: settingsStore, toolRouter: toolRouter)
        self.critiqueService = SelfCritiqueService(settingsStore: settingsStore)
        self.autonomousLoop = AutonomousAgentLoop(
            assistantService: assistantService,
            settingsStore: settingsStore,
            critiqueService: critiqueService,
            goalStack: goalStack
        )
        // Plan file manager. Bridge is nil for now; AppCoordinator wires it in
        // step 5 (after WorkspaceBootstrap creates the LinuxBridge), and also
        // hands the manager to AssistantService and AutonomousAgentLoop so the
        // system-prompt re-read injection and the loop's task transitions can
        // both go through the same source of truth.
        self.planFileManager = PlanFileManager()
        self.assistantService.planFileManager = self.planFileManager
        self.autonomousLoop.planFileManager = self.planFileManager
        let lang = settingsStore.settings.whisperLanguage
        self.speechService = SpeechToTextService(
            modelName: settingsStore.settings.whisperModel,
            language: lang.isEmpty ? nil : lang
        )
        self.phase = settingsStore.settings.hasCompletedSetup ? .chat : .setup
        loadConversations()

        speechService.$state
            .receive(on: RunLoop.main)
            .assign(to: &$speechState)

        // Forward streaming text and metrics from assistant service
        assistantService.$streamingText
            .receive(on: RunLoop.main)
            .assign(to: &$streamingText)
        assistantService.$streamingMetrics
            .receive(on: RunLoop.main)
            .assign(to: &$streamingMetrics)
        assistantService.$currentActivity
            .receive(on: RunLoop.main)
            .assign(to: &$currentActivity)
        assistantService.$sessionTokenTotal
            .receive(on: RunLoop.main)
            .assign(to: &$sessionTokenTotal)

        // True token-by-token streaming. The assistant service emits a stream of
        // StreamingEvents (started / contentDelta / toolCallReady / metricsUpdate /
        // done). We mutate the in-progress AssistantMessage inside activeConversation
        // in place — no separate "ghost" bubble — so SwiftUI can diff and animate the
        // single message growing instead of swapping a placeholder for the final one
        // at end-of-stream.
        assistantService.streamingEvents
            .receive(on: RunLoop.main)
            .sink { [weak self] event in self?.handleStreamingEvent(event) }
            .store(in: &cancellables)

        // The assistant service mutates a local working copy of the conversation as
        // tools run. Mirror those mutations into activeConversation immediately so
        // tool messages appear live alongside the streaming assistant text instead
        // of all popping in at end-of-turn.
        assistantService.delegates.add(self)
    }

    /// Apply a streaming event to `activeConversation`. Called on the main actor.
    /// - `.started` inserts an empty placeholder with the stable message id.
    /// - `.contentDelta` appends the new text fragment in place.
    /// - `.toolCallReady` attaches the tool call as it finishes streaming.
    /// - `.metricsUpdate` / `.done` are no-ops here (metrics flow via $streamingMetrics;
    ///   .done is handled when assistantService appends the final message).
    private func handleStreamingEvent(_ event: StreamingEvent) {
        switch event {
        case .started(let id):
            guard var conv = activeConversation else { return }
            if !conv.messages.contains(where: { $0.id == id }) {
                conv.messages.append(AssistantMessage(id: id, role: .assistant, text: ""))
                activeConversation = conv
            }
        case .contentDelta(let id, let delta):
            guard var conv = activeConversation else {
                BiscuitsLog.assistant.warning("contentDelta arrived but activeConversation is nil — delta lost")
                return
            }
            if let idx = conv.messages.firstIndex(where: { $0.id == id }) {
                conv.messages[idx].text += delta
                activeConversation = conv
            } else {
                // The .started event may not have been processed yet (e.g. non-streaming
                // path or Combine scheduling). Insert the placeholder now so the delta
                // isn't silently dropped.
                BiscuitsLog.assistant.debug("contentDelta for unknown message \(id) — inserting placeholder")
                conv.messages.append(AssistantMessage(id: id, role: .assistant, text: delta))
                activeConversation = conv
            }
        case .toolCallReady(let id, let call):
            guard var conv = activeConversation else {
                BiscuitsLog.assistant.warning("toolCallReady arrived but activeConversation is nil — call lost")
                return
            }
            if let idx = conv.messages.firstIndex(where: { $0.id == id }) {
                var calls = conv.messages[idx].toolCalls ?? []
                if !calls.contains(where: { $0.id == call.id }) {
                    calls.append(call)
                    conv.messages[idx].toolCalls = calls
                    activeConversation = conv
                }
            } else {
                // Insert placeholder with the tool call attached.
                BiscuitsLog.assistant.debug("toolCallReady for unknown message \(id) — inserting placeholder")
                conv.messages.append(AssistantMessage(id: id, role: .assistant, text: "", toolCalls: [call]))
                activeConversation = conv
            }
        case .metricsUpdate, .done:
            break
        case .retryProgress:
            // Retry banner is driven by AssistantService.currentActivity; no
            // conversation-level side-effect needed here.
            break
        }
    }

    /// Append a single live stdout/stderr chunk from a running `python_act`
    /// call into the `codeActLiveOutputs` dict so the matching
    /// `CodeActCallView` can render it as it arrives. Wired by AppCoordinator
    /// to `CodeActExecutor.outputStream`. The chunk is keyed by `toolCallID`
    /// because a single message may host multiple `python_act` calls.
    func appendCodeActOutput(chunk: CodeActOutputChunk) {
        var entry = codeActLiveOutputs[chunk.toolCallID] ?? CodeActLiveOutput()
        if chunk.isStderr {
            entry.stderr += chunk.text
        } else {
            entry.stdout += chunk.text
        }
        codeActLiveOutputs[chunk.toolCallID] = entry
    }

    /// Merge a fresh `Conversation` snapshot from `assistantService` into `activeConversation`
    /// without clobbering an in-progress streaming message. Streaming messages live in
    /// `activeConversation` first (they were inserted by `.started`); the assistant service's
    /// local copy may not have the same message yet (or may be lagging behind). For any message
    /// id that exists in `activeConversation` but not in the incoming snapshot, we keep our
    /// in-flight version. For messages present in both, the incoming wins (it's the canonical
    /// post-tool version with finalized metadata).
    private func mergeStreamingMessages(into incoming: Conversation) {
        guard var current = activeConversation, current.id == incoming.id else {
            activeConversation = incoming
            return
        }
        var merged = incoming
        // Preserve any streaming-only messages that haven't been folded back yet.
        let incomingIDs = Set(incoming.messages.map(\.id))
        for msg in current.messages where !incomingIDs.contains(msg.id) {
            merged.messages.append(msg)
        }
        // Sort by timestamp to keep ordering stable when an in-flight message is preserved.
        merged.messages.sort { $0.timestamp < $1.timestamp }
        current = merged
        activeConversation = current
    }

    func toggleVoiceInput() {
        Task {
            switch speechService.state {
            case .recording:
                let text = await speechService.stopRecordingAndTranscribe()
                if !text.isEmpty {
                    inputText = inputText.isEmpty ? text : inputText + " " + text
                }
            case .transcribing:
                // Don't interrupt an in-flight transcription.
                return
            case .loading:
                // Let the HUD stop button handle cancellation.
                return
            default:
                // .idle, .ready, .error — kick off load (if needed) then record.
                if speechService.state == .idle || speechService.isError {
                    await speechService.loadModel()
                }
                guard speechService.state == .ready else {
                    if case .error(let msg) = speechService.state {
                        errorMessage = msg
                    }
                    return
                }
                await speechService.startRecording()
            }
        }
    }

    /// Auto-switch STT language to match agent output (EN / ZH). Called after
    /// every committed turn so future voice input uses the same language the
    /// agent just replied in.
    private func adjustSTTLanguageIfNeeded(from conv: Conversation) {
        guard let last = conv.messages.last(where: { $0.role == .assistant })?.text,
              !last.isEmpty else { return }
        speechService.adjustLanguageForAgentOutput(last)
    }

    /// Called when the user taps the stop/cancel button in the floating
    /// recording HUD. Does the right thing for whichever state the HUD is in.
    func handleSpeechHUDStop() {
        switch speechService.state {
        case .recording:
            // Route through toggleVoiceInput so transcription runs.
            toggleVoiceInput()
        case .loading:
            speechService.cancelLoad()
        case .error:
            speechService.dismissError()
        default:
            break
        }
    }

    // MARK: - Autonomous Resume Banner

    /// Called by `AppCoordinator` after launch when an unfinished autonomous
    /// snapshot was loaded from disk. Stores it on a published property so the
    /// chat view can render the resume banner.
    func presentResumeBanner(snapshot: AutonomousLoopSnapshot) {
        pendingResumeSnapshot = snapshot
    }

    /// User clicked "Discard" on the resume banner. Drops the on-disk snapshot
    /// and clears the banner so it doesn't reappear next launch.
    func discardResumeBanner() {
        autonomousPersistence?.clear()
        pendingResumeSnapshot = nil
        resumePlanInspection = nil
    }

    /// User clicked "View Plan" on the resume banner. Opens an inspector sheet
    /// (the banner stays in place behind it).
    func viewResumePlan() {
        resumePlanInspection = pendingResumeSnapshot
    }

    /// User clicked "Resume" on the resume banner. Switches to (or loads) the
    /// conversation referenced by the snapshot, hands the snapshot to the
    /// autonomous loop, and lets the loop continue from `currentIndex`.
    func acceptResumeBanner() {
        guard let snapshot = pendingResumeSnapshot else { return }
        pendingResumeSnapshot = nil
        resumePlanInspection = nil

        sendTask?.cancel()
        sendTask = nil
        isProcessing = true
        isAutonomousMode = true

        sendTask = Task { [weak self] in
            guard let self else { return }
            defer { Task { @MainActor in self.isProcessing = false; self.refreshList() } }

            // Load the conversation referenced by the snapshot. If it isn't in
            // the cached list, fall through to the conversationStore. As a last
            // resort (the conversation was deleted between runs) build a fresh
            // one with the snapshot's title so the resume primer has somewhere
            // to land.
            var conv: Conversation
            if let cached = self.conversations.first(where: { $0.id == snapshot.conversationID }) {
                conv = cached
            } else if let loaded = await self.conversationStore.load(id: snapshot.conversationID) {
                conv = loaded
            } else {
                conv = Conversation(
                    id: snapshot.conversationID,
                    title: snapshot.conversationTitle,
                    profileID: self.settingsStore.activeProfileID
                )
            }
            self.activeConversation = conv

            await self.autonomousLoop.resume(from: snapshot, conversation: &conv)

            self.activeConversation = conv
            self.saveConversation(conv)
            self.ingestionPipeline?.ingest(conversation: conv)
            self.adjustSTTLanguageIfNeeded(from: conv)
        }
    }

    func send() {
        let text = inputText.trimmedBiscuitsValue
        guard !text.isEmpty else { return }
        guard !isProcessing else {
            errorMessage = "An agent is still running. Please wait for it to finish before sending another message."
            return
        }

        // Slash-command interception. `/compare <fork_id>` opens the
        // side-by-side diff sheet without round-tripping to the model.
        if text.hasPrefix("/"), handleSlashCommand(text) {
            inputText = ""
            return
        }

        // Cancel any orphaned previous task before starting a new one — protects against
        // rapid-send races where two clicks would otherwise leak two parallel tasks
        // mutating the same conversation.
        sendTask?.cancel()
        sendTask = nil
        inputText = ""; errorMessage = nil

        // If the user is replying to a calibrator-surfaced clarifying question,
        // count it as an answer (vs a dismissal) so the calibrator's
        // answer-rate metric stays accurate. Then clear the pending banner so
        // the next turn isn't gated by stale state.
        if awaitingClarificationAnswer {
            uncertaintyCalibrator?.recordUserAnswered()
            awaitingClarificationAnswer = false
            pendingClarification = nil
        }

        // Workflow learning cycle: clear any pending suggestion when the user
        // sends a new message — they've moved on.
        pendingWorkflowSuggestion = nil

        // Training data miner: scan this brand new user message for frustration
        // markers BEFORE we mutate the conversation. If the prior turn is still
        // buffered, this is what decides whether it gets promoted to JSONL or
        // dropped — we have to do it before recordTurn fires for the new turn.
        if let active = activeConversation {
            trainingDataMiner?.evaluateFollowUp(conversationID: active.id, newUserText: text)
        }
        // Reset the per-turn critique score so the miner doesn't carry over a
        // stale score from the previous turn.
        lastTurnCritiqueScore = nil

        if activeConversation == nil { newConversation() }
        guard var conv = activeConversation else { return }

        // Append the user message and publish it BEFORE spawning the task. Without this,
        // the value-type `var conv` copy below means the user's own message stays invisible
        // until the entire turn (and any tool loop) completes — which looks like the app
        // ate the message. We pass skipUserAppend: true below so the assistant service
        // doesn't double-append.
        conv.append(AssistantMessage(role: .user, text: text))
        conv.autoTitle()
        activeConversation = conv

        // Feature 15: capture this prompt into the shadow run buffer if shadow
        // mode is on. The buffer feeds the "Replay for real" banner that
        // appears once the user toggles shadow off — re-running these exact
        // prompts with shadow disabled gives the model a chance to re-plan
        // against real state while reproducing the same intent.
        if let vm = vmState, vm.shadowMode {
            vm.recordShadowPrompt(text, conversationID: conv.id)
        }

        // Set isProcessing BEFORE the task is created so a follow-up call to send() in the
        // same run-loop tick is correctly rejected by the guard above.
        isProcessing = true

        if isAutonomousMode {
            // Capture this message as a mid-run redirection if the loop is in
            // a state where it could meaningfully consume one. Idle / completed /
            // failed loops will treat the next send() as a fresh start; only
            // executing / paused / reviewing / awaitingContinueApproval should
            // record steers. The redirection is also persisted (via the loop)
            // so a force-quit between this send and the loop reading it doesn't
            // lose the steer.
            switch autonomousLoop.state {
            case .executing, .paused, .reviewing, .awaitingContinueApproval:
                autonomousLoop.recordUserRedirection(text)
            default:
                break
            }

            sendTask = Task { [weak self] in
                guard let self else { return }
                defer { Task { @MainActor in self.isProcessing = false; self.refreshList() } }
                let activated = await autonomousLoop.startFromUserInput(text: text, conversation: &conv)
                if !activated {
                    // Single-step — fall through to normal send (still gets self-critique)
                    do {
                        try await assistantService.send(userText: text, conversation: &conv, skipUserAppend: true)
                        try await runSingleTurnCritiqueLoop(originalUserText: text, conv: &conv)
                    } catch is CancellationError {
                    } catch {
                        errorMessage = error.localizedDescription
                        conv.append(AssistantMessage(role: .system, text: "Error: \(error.localizedDescription)"))
                    }
                }
                activeConversation = conv; saveConversation(conv)
                ingestionPipeline?.ingest(conversation: conv)
                adjustSTTLanguageIfNeeded(from: conv)
                recordTurnForMining(conv: conv)
            }
        } else {
            sendTask = Task { [weak self] in
                guard let self else { return }
                defer { Task { @MainActor in self.isProcessing = false; self.refreshList() } }

                // Workflow learning cycle: check for similar past workflows.
                // Non-blocking — set a suggestion banner but continue with the normal send.
                if let matcher = workflowMatcher,
                   let match = await matcher.findMatch(for: text) {
                    await MainActor.run {
                        pendingWorkflowSuggestion = WorkflowSuggestion(
                            patternName: match.pattern.intentSummary,
                            pattern: match.pattern
                        )
                    }
                }

                do {
                    try await assistantService.send(userText: text, conversation: &conv, skipUserAppend: true)
                    try await runSingleTurnCritiqueLoop(originalUserText: text, conv: &conv)
                    await runCalibrator(originalUserText: text, conv: &conv)
                    activeConversation = conv; saveConversation(conv)
                    ingestionPipeline?.ingest(conversation: conv)
                    adjustSTTLanguageIfNeeded(from: conv)
                    recordTurnForMining(conv: conv)
                } catch is CancellationError {
                    activeConversation = conv; saveConversation(conv)
                } catch {
                    errorMessage = error.localizedDescription
                    conv.append(AssistantMessage(role: .system, text: "Error: \(error.localizedDescription)"))
                    activeConversation = conv; saveConversation(conv)
                }
            }
        }
    }

    /// Forward the freshly-finished turn to `TrainingDataMiner`. Wired into
    /// every successful path of `send()` so the miner sees one buffered turn
    /// per conversation regardless of which path produced it. Cheap (no disk
    /// I/O) — promotion to disk happens later when the next user message
    /// arrives or when the staleness flush fires.
    func recordTurnForMining(conv: Conversation) {
        guard let miner = trainingDataMiner, miner.isEnabled else { return }
        miner.recordTurn(
            conversation: conv,
            systemPrompt: assistantService.lastSystemPromptSnapshot,
            critiqueScore: lastTurnCritiqueScore
        )
    }

    func cancel() {
        sendTask?.cancel()
        sendTask = nil
        isProcessing = false
        isCritiquing = false
        // Resolve any parked self-critique decision so the awaiting task unblocks
        if let cont = pendingContinueContinuation {
            pendingContinueContinuation = nil
            cont.resume(returning: .stop)
        }
        pendingSingleTurnCritique = nil
        assistantService.cancel()
        autonomousLoop.cancel()
    }

    func transitionToChat() { phase = .chat }

    var canSend: Bool { !inputText.trimmedBiscuitsValue.isEmpty && !isProcessing && settingsStore.settings.isModelConfigured }

    var currentMessages: [AssistantMessage] {
        activeConversation?.messages ?? []
    }

    var assistantName: String {
        settingsStore.settings.assistantName
    }

    private func loadConversations() {
        Task {
            let loaded = await conversationStore.loadAll(profileID: settingsStore.activeProfileID)
            // Mirror loaded conversations into the privacy registry so writers
            // that hold only an ID (event store, edit snapshots) honor the
            // mode without waiting for selectConversation. Persisted entries
            // are always `.normal` (private modes never reach disk), but the
            // explicit register() keeps the contract symmetric.
            for c in loaded {
                PrivacyRegistry.shared.register(c.id, privacy: c.privacy)
            }
            conversations = loaded
        }
    }
    func refreshList() { Task { conversations = await conversationStore.loadAll(profileID: settingsStore.activeProfileID) } }
    func saveConversation(_ c: Conversation) {
        Task { [weak self] in
            guard let self = self else { return }
            do {
                try await self.conversationStore.save(c)
            } catch {
                BiscuitsLog.storage.error("Failed to save conversation \(c.id): \(error.localizedDescription)")
                await MainActor.run {
                    // Surface to the UI so the user knows their messages are not being persisted to disk
                    self.errorMessage = "Conversation could not be saved: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - MCP Connection Approval

/// Request shown to the user when the agent wants to connect an MCP service.
struct MCPApprovalRequest: Identifiable {
    let id = UUID()
    let service: MCPServiceEntry
    let reason: String
    var continuation: CheckedContinuation<MCPApprovalResult, Never>?
}

extension ChatViewModel: MCPApprovalDelegate {
    func requestApproval(for service: MCPServiceEntry, reason: String) async -> MCPApprovalResult {
        await withCheckedContinuation { continuation in
            pendingMCPApproval = MCPApprovalRequest(
                service: service, reason: reason, continuation: continuation
            )
        }
    }

    func resolveApproval(_ result: MCPApprovalResult) {
        guard let approval = pendingMCPApproval else { return }
        pendingMCPApproval = nil
        approval.continuation?.resume(returning: result)
    }

    // MARK: - Workflow Suggestion (non-blocking banner)

    func acceptWorkflowSuggestion() {
        guard let suggestion = pendingWorkflowSuggestion else { return }
        pendingWorkflowSuggestion = nil

        guard var conv = activeConversation else { return }
        let steps = suggestion.pattern.toolSequence.map { "\($0.order + 1). \($0.description)" }.joined(separator: "\n")
        let contextMsg = AssistantMessage(
            role: .system,
            text: "The user wants to follow a previously learned workflow: \"\(suggestion.pattern.intentSummary)\". Follow these steps:\n\(steps)"
        )
        conv.append(contextMsg)
        conv.append(AssistantMessage(role: .user, text: suggestion.pattern.promptExemplar))
        activeConversation = conv

        isProcessing = true
        sendTask = Task { [weak self] in
            guard let self else { return }
            defer { Task { @MainActor in self.isProcessing = false; self.refreshList() } }
            do {
                try await assistantService.send(userText: suggestion.pattern.promptExemplar, conversation: &conv, skipUserAppend: true)
                activeConversation = conv; saveConversation(conv)
            } catch is CancellationError {
                activeConversation = conv; saveConversation(conv)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func dismissWorkflowSuggestion() {
        pendingWorkflowSuggestion = nil
    }
}

// MARK: - AssistantServiceDelegate

extension ChatViewModel: AssistantServiceDelegate {
    func assistantService(_ service: AssistantService, conversationDidChange conversation: Conversation) {
        if self.activeConversation?.id == conversation.id {
            self.mergeStreamingMessages(into: conversation)
        }
    }
}
