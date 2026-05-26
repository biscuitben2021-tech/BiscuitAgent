import Foundation
import Combine

enum AppPhase: Equatable { case setup, chat }

@MainActor
final class ChatViewModel: ObservableObject, ConversationIDProvider {
    var currentConversationID: String? {
        activeConversation?.id.uuidString
    }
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
    /// Deep Mode toggle — exposed via the chat bar's `+` menu. When ON, the
    /// next `assistantService.send(...)` runs with `AssistantService.deepLoopCap`
    /// (15) iterations instead of the default `standardLoopCap` (6). Auto Mode
    /// implies Deep Mode (an autonomous chain-tasks-across-turns flow needs
    /// the higher ceiling). The effective flag is computed at send time as
    /// `isDeepMode || isAutonomousMode` so toggling Auto Mode on automatically
    /// unlocks the deeper cap without the user having to flip both switches.
    @Published var isDeepMode = false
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
    /// Git-control-style timeline of file edits made by the active chat.
    /// Populated from `EditSnapshotStore` after turns finish and when the user
    /// switches conversations.
    @Published var changeControlStages: [ChangeControlStage] = []
    @Published var selectedChangeControlStageID: String?
    @Published var isRewindingChangeControl = false
    @Published var changeControlMessage: String?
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
    /// Owner of the parallel "Multitask Mode" sessions. Constructed by
    /// `AppCoordinator` (which knows how to build per-session services and
    /// routers) and passed in here so views observing the chat view-model
    /// can reach the manager via `chatVM.multiSessionManager`.
    ///
    /// Phase A: this view-model just holds the reference. `send()` is NOT
    /// yet routed through the manager — that's Phase B, gated on
    /// `BiscuitsSettings.multiSessionModeEnabled` AND `manager.isEnabled`.
    let multiSessionManager: MultiSessionManager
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
    /// Projects/routines coordinator. Set by AppCoordinator. Enables chat
    /// creation of workflow-backed routines via `/workflow`.
    weak var projectsCoordinator: ProjectsCoordinator?
    /// Fast Mode runner. Set by AppCoordinator. Enables the `/fast` slash
    /// command and the lightning bolt button in the chat input toolbar.
    /// `weak` because the runner is owned by `AppCoordinator` and outlives
    /// the chat VM by construction; we don't want the chat VM to extend its
    /// lifetime.
    weak var fastModeRunner: FastModeRunner?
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

    /// Set by AppCoordinator. Drives every Draft Mode user action — approve,
    /// reject, discard, resume. The UI dispatches to `ChatViewModel` methods
    /// below; those forward to the coordinator. Weak so the chat view-model
    /// does not extend the coordinator's lifetime (the coordinator is owned
    /// by `AppCoordinator`).
    weak var draftCoordinator: DraftModeCoordinator?

    /// Set by AppCoordinator. Used on conversation switch to mirror the
    /// stored draft for the newly-selected conversation into
    /// `vmState.currentDraftRun` via the store's `currentDraft` published
    /// pipe in `AppCoordinator`. Weak — owned by `AppCoordinator`.
    weak var draftRunStore: DraftRunStore?
    /// Wired by AppCoordinator after the CodeAct executor is built. Held weakly
    /// so the chat view-model doesn't extend its lifetime — the executor is
    /// owned by AppCoordinator. Used by `deleteConversation` to wipe a
    /// conversation's Python pickle state, and by `appendCodeActOutput` only
    /// for nil-safety on tests / gateway-only paths.
    weak var codeActExecutor: CodeActExecutor?
    /// BUG FIX (HIGH): weak reference to the markdown exporter so
    /// deleteConversation can cancel pending debounced writes that would
    /// otherwise re-create the deleted conversation's on-disk markdown.
    weak var chatHistoryExporter: ChatHistoryMarkdownExporter?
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

    /// Most recent user message that triggered a grounding self-heal
    /// auto-retry. Compared against the next would-be retry's
    /// `originalUserText` so a model that keeps fabricating the same
    /// missing file in a loop can't pin the agent in an infinite retry —
    /// it gets exactly one auto-fix pass per user prompt. Cleared lazily
    /// on the next user-initiated send, so a different prompt that hits
    /// the same hint still gets its own retry.
    private var lastAutoRetryUserText: String?

    // BUG FIX: streaming-event routing by conversation ID.
    //
    // Previously `handleStreamingEvent` read and wrote `self.activeConversation`
    // unconditionally. If the user switched to a different conversation mid-
    // stream, every subsequent `.contentDelta` / `.toolCallReady` event was
    // appended to the newly-selected conversation instead of the one that
    // started the run — the "response follows the sidebar selection" bug.
    //
    // These two properties pin the in-flight run to its originating conversation.
    // `runningConversationID` is the stable lookup key set at send time. The
    // off-screen mirror `runningConversation` accumulates streaming mutations
    // when the user is viewing a different conversation, so switching back
    // hydrates `activeConversation` with the latest streamed state (see
    // `selectConversation`). Both are cleared in the send Task's `defer`.
    //
    // Module-private (default) access instead of file-private so the
    // `+ConversationCRUD` extension in a sibling file can read them when
    // `selectConversation` re-hydrates `activeConversation` after a tab switch.
    var runningConversationID: UUID?
    var runningConversation: Conversation?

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
         goalStack: GoalStack,
         multiSessionManager: MultiSessionManager) {
        self.settingsStore = settingsStore
        self.conversationStore = conversationStore
        self.goalStack = goalStack
        self.multiSessionManager = multiSessionManager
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

        // Forward streaming text and metrics from assistant service.
        //
        // BUG FIX (the project guardrails UI anti-pattern #4): `streamingMetrics` is
        // reassigned on AssistantService by every SSE chunk — once per
        // text-delta event, ~30-40 Hz on a fast provider (see
        // AssistantService.swift:1281). Forwarding it verbatim here fires
        // `ChatViewModel.objectWillChange` at that same rate, and ChatView
        // observes chatVM directly (the AppCoordinator throttle at
        // AppCoordinator+Subscriptions.swift:34 only covers ContentView's
        // own observation of the coordinator). The per-chunk `activeConversation`
        // reassignment from `.contentDelta` is unavoidable — the message
        // bubble has to grow. But the metrics pill doesn't need >20 Hz; the
        // human eye can't tell the difference between a 50 ms vs 1000 ms
        // tokens-per-sec display. Throttling here removes the second
        // per-chunk publisher from the invalidation path without affecting
        // the streaming text.
        // BUG FIX (the project guardrails UI anti-pattern #4 — second offender alongside
        // the metrics throttle below): `streamingText` is reassigned on every
        // SSE chunk (~30-40 Hz on a fast provider). The previous `.receive
        // (on: RunLoop.main).assign(...)` forwarded EVERY chunk into a
        // `@Published` on `ChatViewModel`, which fires `objectWillChange`
        // at that same rate. Every view that observes the chat VM (chat
        // header, status pill, autonomy badge, etc.) re-invalidates per
        // chunk — the second per-chunk publisher hidden inside the streaming
        // path. Throttle to the same 100ms cadence as the metrics; this
        // affects only the legacy `streamingText` pill consumers — the live
        // assistant bubble grows via the `streamingEvents` path which mutates
        // `activeConversation` directly (unavoidable, documented).
        assistantService.$streamingText
            .throttle(for: .milliseconds(100), scheduler: RunLoop.main, latest: true)
            .assign(to: &$streamingText)
        assistantService.$streamingMetrics
            .throttle(for: .milliseconds(100), scheduler: RunLoop.main, latest: true)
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

    /// Apply a streaming event to the *running* conversation (the one that
    /// initiated the current send), **not** to whatever conversation the user
    /// currently has selected. Called on the main actor.
    /// - `.started` inserts an empty placeholder with the stable message id.
    /// - `.contentDelta` appends the new text fragment in place.
    /// - `.toolCallReady` attaches the tool call as it finishes streaming.
    /// - `.metricsUpdate` / `.done` are no-ops here (metrics flow via $streamingMetrics;
    ///   .done is handled when assistantService appends the final message).
    ///
    /// BUG FIX: every mutation is routed by `runningConversationID`, never by
    /// the currently-selected `activeConversation`. When the user switches
    /// conversations mid-stream the tokens accumulate into the off-screen
    /// `runningConversation` mirror and `activeConversation` (= the new
    /// selection) is left untouched, so the response lands in the conversation
    /// that started the run.
    private func handleStreamingEvent(_ event: StreamingEvent) {
        switch event {
        case .started(let id):
            mutateRunningConversation { conv in
                if !conv.messages.contains(where: { $0.id == id }) {
                    conv.messages.append(AssistantMessage(id: id, role: .assistant, text: ""))
                }
            }
        case .contentDelta(let id, let delta):
            let delivered = mutateRunningConversation { conv in
                if let idx = conv.messages.firstIndex(where: { $0.id == id }) {
                    conv.messages[idx].text += delta
                } else {
                    // The .started event may not have been processed yet (e.g. non-streaming
                    // path or Combine scheduling). Insert the placeholder now so the delta
                    // isn't silently dropped.
                    BiscuitsLog.assistant.debug("contentDelta for unknown message \(id) — inserting placeholder")
                    conv.messages.append(AssistantMessage(id: id, role: .assistant, text: delta))
                }
            }
            if !delivered {
                BiscuitsLog.assistant.warning("contentDelta arrived but no running conversation to attach to — delta lost")
            }
        case .toolCallReady(let id, let call):
            let delivered = mutateRunningConversation { conv in
                if let idx = conv.messages.firstIndex(where: { $0.id == id }) {
                    var calls = conv.messages[idx].toolCalls ?? []
                    if !calls.contains(where: { $0.id == call.id }) {
                        calls.append(call)
                        conv.messages[idx].toolCalls = calls
                    }
                } else {
                    // Insert placeholder with the tool call attached.
                    BiscuitsLog.assistant.debug("toolCallReady for unknown message \(id) — inserting placeholder")
                    conv.messages.append(AssistantMessage(id: id, role: .assistant, text: "", toolCalls: [call]))
                }
            }
            if !delivered {
                BiscuitsLog.assistant.warning("toolCallReady arrived but no running conversation to attach to — call lost")
            }
        case .metricsUpdate, .done:
            break
        case .retryProgress:
            // Retry banner is driven by AssistantService.currentActivity; no
            // conversation-level side-effect needed here.
            break
        }
    }

    /// Run `mutate` against the conversation that owns the in-flight run
    /// (identified by `runningConversationID`). If no run is in flight the
    /// mutation is dropped and the function returns false.
    ///
    /// When the user is currently viewing the running conversation, the
    /// mutation is applied to `activeConversation` too so SwiftUI redraws
    /// the streaming bubble in place. When the user has navigated away, the
    /// mutation only lands on the off-screen `runningConversation` mirror;
    /// the user's current selection is NOT touched.
    @discardableResult
    private func mutateRunningConversation(_ mutate: (inout Conversation) -> Void) -> Bool {
        guard let runID = runningConversationID else { return false }
        if activeConversation?.id == runID, var conv = activeConversation {
            mutate(&conv)
            activeConversation = conv
            runningConversation = conv
            return true
        }
        if var mirror = runningConversation, mirror.id == runID {
            mutate(&mirror)
            runningConversation = mirror
            return true
        }
        // Mirror hadn't been seeded yet (e.g. the send Task hadn't set it
        // because it's still waiting to start): seed an empty mirror with
        // the known ID so the streamed delta isn't lost. This only happens
        // when activeConversation was nil at send time, which is rare.
        var mirror = Conversation(id: runID, profileID: settingsStore.activeProfileID)
        mutate(&mirror)
        runningConversation = mirror
        return true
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

    /// Merge a fresh `Conversation` snapshot from `assistantService` into the
    /// running conversation's state without clobbering an in-progress streaming
    /// message. Streaming messages live in the running mirror first (they were
    /// inserted by `.started`); the assistant service's local copy may not
    /// have the same message yet (or may be lagging behind). For any message
    /// id that exists in the mirror but not in the incoming snapshot, we keep
    /// our in-flight version. For messages present in both, the incoming wins
    /// (it's the canonical post-tool version with finalized metadata).
    ///
    /// BUG FIX: the merge targets the running conversation by ID. If the user
    /// is currently viewing that conversation `activeConversation` is updated
    /// too; otherwise only the off-screen mirror is. Never routes a mutation
    /// to a conversation other than the one that started the run.
    private func mergeStreamingMessages(into incoming: Conversation) {
        // Decide which local copy the merge should anchor on. Prefer the
        // mirror (authoritative for the running run); fall back to
        // `activeConversation` only when the user is currently viewing the
        // matching conversation. If neither matches the incoming id we have
        // nothing to merge into and drop the snapshot — it'll be refreshed
        // when the run completes and calls `saveConversation` / `refreshList`.
        let targetsActive = activeConversation?.id == incoming.id
        let targetsRunning = runningConversation?.id == incoming.id
        guard targetsActive || targetsRunning else { return }

        var current: Conversation
        if targetsRunning, let mirror = runningConversation {
            current = mirror
        } else if let active = activeConversation {
            current = active
        } else {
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

        if targetsRunning {
            runningConversation = merged
        }
        if targetsActive {
            activeConversation = merged
        }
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
        // Resuming an autonomous run implies Deep Mode (the loop chains tasks
        // across turns). Set the cap explicitly here since this path bypasses
        // the regular `send(...)` entry point that does the same thing.
        assistantService.deepMode = true
        SystemPromptBuilder.setDeepModePlanHint(true)

        // BUG FIX: pin the resume run to the snapshot's conversation ID so
        // streaming events land there even if the user navigates away mid-run.
        runningConversationID = snapshot.conversationID

        sendTask = Task { [weak self] in
            guard let self else { return }
            defer { Task { @MainActor in
                self.isProcessing = false
                self.runningConversationID = nil
                self.runningConversation = nil
                self.refreshList()
            } }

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
            self.runningConversation = conv
            self.updateSnapshotCaptureContext(for: conv)
            self.refreshChangeControl()

            await self.autonomousLoop.resume(from: snapshot, conversation: &conv)

            self.commitFinishedConversation(conv)
            self.ingestionPipeline?.ingest(conversation: conv)
            self.adjustSTTLanguageIfNeeded(from: conv)
        }
    }

    func send() {
        let text = inputText.trimmedBiscuitsValue
        guard !text.isEmpty else { return }

        // Multi-Session Mode routing (Phase B). When the manager's master
        // switch is on, the chat body is rendering `MultiSessionGridView`
        // instead of the conversation timeline; the composer's text must
        // dispatch to the manager's per-session pipeline rather than the
        // chat view-model's normal `send()` chain. The manager handles
        // "new session vs. selected session" itself: `targetSessionID` of
        // `nil` always spawns a fresh session, otherwise the message goes
        // to the selected card (see `MULTI_SESSION_PLAN.md` §4).
        //
        // We deliberately bypass the `!isProcessing` guard below — that
        // gate is for the chat view-model's own in-flight turn, but in
        // Multi-Session Mode each session has its own service + router so
        // the chat VM's `isProcessing` is irrelevant to whether a new
        // session can start. The manager applies its own concurrency cap
        // via `multiSessionMaxConcurrent` (enforced once Phase B finishes).
        //
        // Clear `inputText` ONLY when the manager actually accepted the
        // send. `sendMessage` returns false when it had to reject the
        // message — e.g. the selected session is already mid-stream and
        // the manager's per-session in-flight guard fired. In that case
        // the user's draft must stay in the composer so they can retry
        // (after the session finishes or with a different target).
        if multiSessionManager.isEnabled {
            let accepted = multiSessionManager.sendMessage(
                text,
                targetSessionID: multiSessionManager.selectedSessionID
            )
            if accepted {
                inputText = ""
            } else {
                // The manager rejected the send. Either the selected session
                // is already mid-stream, or the multi-session concurrency
                // cap (`multiSessionMaxConcurrent`, default 4) is full.
                // Either way, the user's draft is preserved so they can
                // retry once a session finishes or after cancelling one.
                errorMessage = "Couldn't start that session right now — either it's still working or you've hit the parallel-session cap. Wait for one to finish, cancel one, or raise the limit in Settings."
            }
            return
        }

        guard !isProcessing else {
            errorMessage = "An agent is still running. Please wait for it to finish before sending another message."
            return
        }

        // Reset the grounding-auto-retry guard whenever the user sends a
        // genuinely new prompt. We only suppress the guard when the
        // message is itself a retry (the prefix is the marker the
        // grounding hook prepends), so a fresh user message always gets
        // its own one-shot self-heal budget.
        if !text.hasPrefix("[Auto-retry — grounding self-heal]") {
            lastAutoRetryUserText = nil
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
        updateSnapshotCaptureContext(for: conv)

        // (Plan Mode rebrand — the prompt-capture buffer that fed the
        // "Replay for real" banner is gone. Plan Mode now runs tools for
        // real, so there's nothing to replay.)

        // Set isProcessing BEFORE the task is created so a follow-up call to send() in the
        // same run-loop tick is correctly rejected by the guard above.
        isProcessing = true

        // BUG FIX: pin the in-flight run to this conversation by ID.
        // `handleStreamingEvent` and `mergeStreamingMessages` route all
        // streaming-event mutations through `runningConversationID` so the
        // user switching the sidebar selection mid-stream cannot re-route
        // the response to a different chat.
        runningConversationID = conv.id
        runningConversation = conv

        // Apply the Deep Mode cap to the assistant service for this turn.
        // Auto Mode implies Deep Mode (autonomous chain-tasks runs need the
        // higher ceiling). The didSet on `deepMode` keeps `maxLoopsPerSend`
        // in lockstep with the toggle.
        assistantService.deepMode = isDeepMode || isAutonomousMode
        // Tell the system-prompt builder to inject the plan-first hint when
        // Deep or Auto Mode is on so the agent leads with a `Plan:` summary
        // for the user. Informational — the agent does not pause for approval.
        SystemPromptBuilder.setDeepModePlanHint(isDeepMode || isAutonomousMode)
        // Tell the agent it's in shadow mode so it stops claiming to have
        // done things that didn't actually happen. Without this the agent
        // sees [SHADOW] tool results and still writes "I created the file"
        // — which is a lie because no file was actually written.
        SystemPromptBuilder.setPlanModeHint(vmState?.planMode == true)
        SystemPromptBuilder.setDraftModeHint(vmState?.draftMode == true)

        // Draft Mode: bind the in-flight turn so the coordinator knows
        // which conversation + user goal a freshly-opened draft belongs to
        // when the first mutating tool call lands. The bind runs even when
        // Draft Mode is OFF — it costs nothing and keeps the coordinator
        // safe against a mid-conversation toggle that flips draft on after
        // `send()` has already been called.
        draftCoordinator?.bindTurn(
            conversationID: conv.id,
            userGoal: text,
            messageID: nil
        )

        let thisRunID = conv.id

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
                defer {
                    // BUG FIX (HIGH): only clear state when this run is still the
                    // current one. A rapid cancel+re-send could have already set a
                    // new runningConversationID; clobbering it with nil would drop
                    // streaming events from the new run. Run directly on the main
                    // actor (no nested Task) to avoid deferred-cleanup race.
                    if self.runningConversationID == thisRunID {
                        self.isProcessing = false
                        self.runningConversationID = nil
                        self.runningConversation = nil
                    }
                    self.refreshList()
                }
                let activated = await autonomousLoop.startFromUserInput(text: text, conversation: &conv)
                if !activated {
                    // Single-step — fall through to normal send.
                    // NOTE: per-turn `runSingleTurnCritiqueLoop` and `recordTurnForMining`
                    // were removed from this path — both are deferred to the idle
                    // scheduler (`IdleLearningScheduler`) to fix the white-screen
                    // regression caused by too many systems firing post-turn.
                    do {
                        try await assistantService.send(userText: text, conversation: &conv, skipUserAppend: true)
                    } catch is CancellationError {
                    } catch {
                        self.setErrorIfStillWatching(runID: conv.id, message: error.localizedDescription)
                        conv.append(AssistantMessage(role: .system, text: "Error: \(error.localizedDescription)"))
                    }
                }
                self.commitFinishedConversation(conv)
                ingestionPipeline?.ingest(conversation: conv)
                adjustSTTLanguageIfNeeded(from: conv)
            }
        } else {
            sendTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    // BUG FIX (HIGH): guard cleanup on thisRunID so a rapid
                    // cancel+re-send doesn't clobber the new run's state.
                    if self.runningConversationID == thisRunID {
                        self.isProcessing = false
                        self.runningConversationID = nil
                        self.runningConversation = nil
                    }
                    self.refreshList()
                }

                // Workflow learning cycle: check for similar past workflows.
                // Non-blocking — set a suggestion banner but continue with the normal send.
                if let matcher = workflowMatcher,
                   let match = await matcher.findMatch(for: text) {
                    await MainActor.run { [weak self] in
                        self?.pendingWorkflowSuggestion = WorkflowSuggestion(
                            patternName: match.pattern.intentSummary,
                            pattern: match.pattern
                        )
                    }
                }

                do {
                    try await assistantService.send(userText: text, conversation: &conv, skipUserAppend: true)
                    // NOTE: per-turn `runSingleTurnCritiqueLoop` and `recordTurnForMining`
                    // were removed — both are deferred to `IdleLearningScheduler` to
                    // fix the white-screen regression. `runCalibrator` is kept (no LLM
                    // call). Memory ingestion stays per-turn (lightweight).
                    await runCalibrator(originalUserText: text, conv: &conv)
                    // Smart auto-title: now that we've got a real assistant
                    // response (possibly with tool calls) we can produce a
                    // title that reflects the actual exchange, not just the
                    // first 60 chars of user text. Idempotent — only runs
                    // when the title still looks auto-generated.
                    conv.autoTitleSmart()
                    self.commitFinishedConversation(conv)
                    ingestionPipeline?.ingest(conversation: conv)
                    adjustSTTLanguageIfNeeded(from: conv)
                } catch is CancellationError {
                    self.commitFinishedConversation(conv)
                } catch {
                    self.setErrorIfStillWatching(runID: conv.id, message: error.localizedDescription)
                    conv.append(AssistantMessage(role: .system, text: "Error: \(error.localizedDescription)"))
                    self.commitFinishedConversation(conv)
                }
            }
        }
    }

    /// Persist a freshly-finished conversation to disk and update
    /// `activeConversation` only when the user is still viewing that
    /// conversation — never stomps on the user's current selection with
    /// output from an unrelated background run.
    private func commitFinishedConversation(_ conv: Conversation) {
        if activeConversation?.id == conv.id {
            activeConversation = conv
            updateSnapshotCaptureContext(for: conv)
        }
        saveConversation(conv)
        refreshChangeControl()
    }

    /// Surface an error only when the user is still watching the conversation
    /// that produced it. An error from a background run that the user has
    /// navigated away from is still logged/appended to the source conversation,
    /// but the toast on the currently-selected chat stays silent.
    private func setErrorIfStillWatching(runID: UUID, message: String) {
        if activeConversation?.id == runID {
            errorMessage = message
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
        // BUG FIX (HIGH): resolve any pending MCP approval continuation so the
        // awaiting agent task doesn't hang forever. The `.cancelled` case is
        // already defined in MCPApprovalResult for exactly this path.
        if let approval = pendingMCPApproval {
            pendingMCPApproval = nil
            approval.continuation?.resume(returning: .cancelled)
        }
        assistantService.cancel()
        autonomousLoop.cancel()
    }

    func transitionToChat() { phase = .chat }

    // MARK: - Draft Mode actions
    //
    // Surface a stable set of methods the chat UI binds to: the +-menu
    // toggle, the per-phase Approve / Reject / Edit buttons, the review
    // card's bulk actions, the resume banner. All of them forward to
    // `DraftModeCoordinator`; the chat view-model is the only @MainActor
    // entry point the UI knows about, so we keep the API surface here.

    /// Toggle entry point for the +-menu Draft Mode button. Routes through
    /// `VMState.setDraftMode` so the planMode ↔ draftMode mutual exclusion
    /// is enforced in one place; also persists the user's choice.
    func setDraftMode(_ enabled: Bool) {
        vmState?.setDraftMode(enabled)
        settingsStore.settings.draftModeEnabled = enabled
        settingsStore.save()
    }

    /// Approve a single phase. The coordinator replays the queued calls
    /// through the router (with `bypassMatrix: true`) and wakes the agent
    /// for one recovery turn if any call errors.
    func approveDraftPhase(_ id: UUID) async {
        await draftCoordinator?.approve(phaseID: id)
    }

    /// Reject a single phase, optionally with feedback. Wakes the agent
    /// for one redraft turn so it can propose replacement phases.
    func rejectDraftPhase(_ id: UUID, feedback: String?) async {
        await draftCoordinator?.reject(phaseID: id, feedback: feedback)
    }

    /// Approve every pending phase in order. Stops at the first failure
    /// so the user can decide what to do with the partial state.
    func approveAllDraftPhases() async {
        await draftCoordinator?.approveAll()
    }

    /// Bulk-reject every pending phase. Does NOT wake the agent — the
    /// user has signalled they want to stop and write a new prompt.
    func rejectAllDraftPhases() {
        draftCoordinator?.rejectAll()
    }

    /// Drop the current draft on disk + clear the in-memory run + close
    /// the resume banner.
    func discardCurrentDraft() {
        draftCoordinator?.discardCurrentDraft()
    }

    /// Close the resume banner without acting on the draft. The user can
    /// still review the draft later — the banner just goes away for now.
    func dismissResumeBanner() {
        vmState?.draftResumeBannerShown = false
    }

    /// Close the resume banner so the underlying review card becomes the
    /// user's surface for the pending draft. The draft itself is preserved
    /// (use `discardCurrentDraft()` to drop it). The chat banner's "Resume"
    /// button binds here.
    ///
    /// BUG FIX: the previous implementation set `draftResumeBannerShown =
    /// true` — re-popping a banner that was already shown. The chat banner's
    /// Resume button therefore did nothing, leaving Discard as the only way
    /// to close the banner. Dismissing it is what the spec describes and
    /// what every other call site expects.
    func resumeDraft() {
        vmState?.draftResumeBannerShown = false
    }

    /// Re-run a previously captured deterministic-replay snapshot.
    /// `modifiedPrompt` lets the user tweak the original prompt before
    /// resending; `live` toggles whether the assistant should actually
    /// re-fire the model + tools (`true`) or just open the snapshot in
    /// read-only mode (`false`, handled by `ReplayView` itself — this
    /// method is only invoked for the live re-run path).
    func runReplay(snapshot: ReplaySnapshot, modifiedPrompt: String?, live: Bool) {
        guard live else { return }
        let trimmed = modifiedPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let prompt = trimmed.isEmpty ? snapshot.userMessage : trimmed
        // Prefer the snapshot's source conversation if it still exists;
        // otherwise fall back to the active one. Falling back keeps the
        // re-run from silently failing for users whose conversation was
        // deleted or archived after capture.
        let convID = snapshot.conversationID
        if let target = conversations.first(where: { $0.id == convID }) {
            activeConversation = target
        }
        pendingReplay = nil
        inputText = prompt
        send()
    }

    /// `/replay <turnID-prefix>` slash command. Loads a deterministic-replay
    /// snapshot and stuffs it into `pendingReplay` so the bound sheet
    /// presents `ReplayView`. With no argument, opens the newest snapshot
    /// for the active conversation; falls back to the global newest if the
    /// active conversation has none. Used to be defined in
    /// `ChatViewModel+ShadowReplay.swift` alongside the (now-removed)
    /// shadow-replay sequencing — kept here as a standalone method so
    /// deletion of the shadow surface didn't take it down too.
    func openReplay(argument: String?) async {
        let store = ReplayStore.shared
        let prefix = argument?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var resolvedTurnID: UUID?
        if !prefix.isEmpty {
            if let header = await store.resolve(prefix: prefix) {
                resolvedTurnID = header.turnID
            }
        } else {
            // No argument — pick the newest snapshot for the active conversation,
            // falling back to the global newest.
            let headers = await store.listHeaders()
            if let convID = activeConversation?.id,
               let header = headers.first(where: { $0.conversationID == convID }) {
                resolvedTurnID = header.turnID
            } else if let header = headers.first {
                resolvedTurnID = header.turnID
            }
        }

        guard let turnID = resolvedTurnID else {
            BiscuitsLog.assistant.warning("openReplay: no snapshot matched argument='\(prefix, privacy: .public)'")
            return
        }
        do {
            let snapshot = try await store.load(turnID: turnID)
            await MainActor.run { self.pendingReplay = snapshot }
        } catch {
            BiscuitsLog.assistant.error("openReplay: failed to load snapshot \(turnID): \(error.localizedDescription, privacy: .public)")
        }
    }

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
            applyLoadedConversations(loaded)
        }
    }
    func refreshList() {
        Task {
            let loaded = await conversationStore.loadAll(profileID: settingsStore.activeProfileID)
            applyLoadedConversations(loaded)
        }
    }

    private func applyLoadedConversations(_ loaded: [Conversation]) {
        // Mirror loaded conversations into the privacy registry so writers
        // that hold only an ID (event store, edit snapshots) honor the
        // mode without waiting for selectConversation. Persisted entries
        // are always `.normal` (private modes never reach disk), but the
        // explicit register() keeps the contract symmetric.
        for c in loaded {
            PrivacyRegistry.shared.register(c.id, privacy: c.privacy)
        }

        conversations = loaded

        guard phase == .chat else { return }

        if let active = activeConversation {
            // Keep the current in-memory draft/private conversation when it
            // isn't part of the persisted list yet, but refresh the selected
            // value when a saved copy exists on disk.
            // BUG FIX (HIGH): skip the disk-snapshot overwrite when the active
            // conversation is the one currently streaming. The disk copy is
            // stale (it doesn't contain in-flight tokens), so replacing
            // activeConversation would blank the streaming bubble.
            if runningConversationID == active.id {
                updateSnapshotCaptureContext(for: active)
            } else if let refreshed = loaded.first(where: { $0.id == active.id }) {
                activeConversation = refreshed
                updateSnapshotCaptureContext(for: refreshed)
            } else {
                updateSnapshotCaptureContext(for: active)
            }
            PrivacyRegistry.shared.register(active.id, privacy: active.privacy)
            PrivacyRegistry.shared.setActiveConversation(active.id)
            refreshChangeControl()
            return
        }

        if let mostRecent = loaded.first {
            selectConversation(mostRecent)
        } else {
            // No persisted history yet: create an in-memory placeholder so
            // the detail pane always has a concrete conversation to render.
            newConversation()
        }
    }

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

    // MARK: - Fast Mode

    /// Kick off a Fast Mode run from the chat UI (slash command or lightning
    /// bolt button). Differs from a normal `send()` in three ways:
    ///   1. It bypasses `AssistantService.send` — there is no model loop,
    ///      the request goes directly to `FastModeRunner.runForUser`.
    ///   2. It appends a placeholder assistant message to the active
    ///      conversation that the progress view binds to AND that the
    ///      caller fills in with the merged result on completion.
    ///   3. It does NOT count against the `isProcessing` flag because the
    ///      runner has its own concurrency model — but we DO check that
    ///      flag so a second kick-off while a normal turn is mid-stream
    ///      is rejected with a clear error.
    ///
    /// Validates `fastModeEnabled` and rejects with `errorMessage` when
    /// disabled, no model is configured, or no API key is set.
    func startFastMode(task: String) {
        let trimmedTask = task.trimmedBiscuitsValue
        guard !trimmedTask.isEmpty else {
            errorMessage = "Fast Mode needs a task description. Try `/fast code out a small website`."
            return
        }
        guard settingsStore.settings.fastModeEnabled else {
            errorMessage = "Fast Mode is currently disabled. Turn it back on under Settings → Agent → Fast Mode and try again."
            return
        }
        guard settingsStore.settings.isModelConfigured else {
            errorMessage = "No model is configured. Set up a provider in Settings before running Fast Mode."
            return
        }
        guard let runner = fastModeRunner else {
            errorMessage = "Fast Mode is still initializing — try again in a moment."
            return
        }
        guard !isProcessing else {
            errorMessage = "An agent run is in progress. Wait for it to finish before starting Fast Mode."
            return
        }
        // Reject if a previous Fast Mode run is still active. The runner
        // mutates `activeRun` to nil only on `clearActiveRun()`, so a
        // completed-but-undismissed run is fine — we only reject when the
        // status is still in flight.
        if let activeStatus = runner.activeRun?.status {
            switch activeStatus {
            case .decomposing, .running, .merging:
                errorMessage = "A Fast Mode run is already in progress. Cancel it before starting another."
                return
            case .completed, .failed:
                break  // Stale terminal state — discard and proceed.
            }
        }

        // Make sure we have a conversation to attach the placeholder to.
        if activeConversation == nil { newConversation() }
        guard var conv = activeConversation else { return }

        // Append a user-role message so the chat thread shows what was asked,
        // followed by the placeholder assistant message that the progress
        // view will bind to and that the runner's completion callback will
        // fill in with the merged result.
        conv.append(AssistantMessage(role: .user, text: "/fast \(trimmedTask)"))
        // Seed the placeholder with a non-empty body. MessageBubbleView
        // would otherwise render the empty bubble as "(no reply — model
        // produced no output)" while the team is still working, which
        // is misleading. The completion callback overwrites this with
        // the merged result on success.
        let rosterNames = FastModeRunner.defaultRoster
            .compactMap { SubagentRegistry.find($0)?.name }
            .joined(separator: " + ")
        let placeholderBody = rosterNames.isEmpty
            ? "Fast Mode running — sub-agents working on your task. The progress card above shows live status."
            : "Fast Mode running — \(rosterNames) working on your task in parallel. The progress card above shows live status."
        let placeholder = AssistantMessage(
            role: .assistant,
            text: placeholderBody
        )
        let placeholderID = placeholder.id
        let conversationID = conv.id
        conv.append(placeholder)
        conv.autoTitle()
        activeConversation = conv
        saveConversation(conv)

        // Read the team-size setting at start time so the runner doesn't
        // race against subsequent settings edits.
        let teamSize = settingsStore.settings.fastModeDefaultTeamSize

        // Spawn the run. The completion callback hops back to MainActor
        // (annotated on the closure) and replaces the placeholder's `text`
        // with the merged result — or an error message on failure.
        runner.startManagedRun(
            task: trimmedTask,
            teamSize: teamSize,
            placeholderMessageID: placeholderID,
            conversationID: conversationID
        ) { [weak self] mergedResult, isError in
            guard let self = self else { return }
            self.fillFastModePlaceholder(
                conversationID: conversationID,
                messageID: placeholderID,
                text: mergedResult,
                isError: isError
            )
        }
    }

    /// Replace the placeholder assistant message that `startFastMode` created
    /// with the runner's merged result (or an error message on failure).
    /// Called from the runner's completion callback on the main actor.
    @MainActor
    private func fillFastModePlaceholder(
        conversationID: UUID,
        messageID: UUID,
        text: String,
        isError: Bool
    ) {
        // The user may have switched conversations or even the active
        // conversation may have been replaced via streaming. Look up by
        // ID rather than assuming `activeConversation` still matches.
        guard var conv = conversations.first(where: { $0.id == conversationID })
            ?? (activeConversation?.id == conversationID ? activeConversation : nil)
        else {
            // Conversation got deleted — drop the result.
            return
        }
        guard let idx = conv.messages.firstIndex(where: { $0.id == messageID }) else {
            return
        }
        // Mutate the message's text in place. AssistantMessage.text is `var`
        // so this works for the streaming path too.
        var msg = conv.messages[idx]
        msg.text = text
        // Stamp metadata so future readers can tell this came from Fast Mode.
        var meta = msg.metadata ?? MessageMetadata()
        meta.appUsed = "fast_mode"
        msg.metadata = meta
        conv.messages[idx] = msg
        // Re-publish: if this is the active conversation, the chat view
        // re-renders the message body. If not, the next selectConversation
        // hydrates it from disk.
        if activeConversation?.id == conversationID {
            activeConversation = conv
        }
        if let listIdx = conversations.firstIndex(where: { $0.id == conversationID }) {
            conversations[listIdx] = conv
        }
        saveConversation(conv)

        if isError {
            errorMessage = text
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
            // BUG FIX (HIGH): if a prior approval is still pending, resume its
            // continuation with `.cancelled` before overwriting. Otherwise the
            // prior awaiter hangs forever (CheckedContinuation doesn't cooperate
            // with Task cancellation).
            if let prior = pendingMCPApproval {
                pendingMCPApproval = nil
                prior.continuation?.resume(returning: .cancelled)
            }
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
        updateSnapshotCaptureContext(for: conv)
        refreshChangeControl()

        isProcessing = true
        // BUG FIX: pin the workflow-suggestion run to this conversation so
        // streaming events route correctly even if the user switches sidebars.
        runningConversationID = conv.id
        runningConversation = conv
        // Apply the Deep Mode cap for the workflow-suggestion send too.
        assistantService.deepMode = isDeepMode || isAutonomousMode
        let workflowRunID = conv.id
        sendTask = Task { [weak self] in
            guard let self else { return }
            defer {
                // BUG FIX (HIGH): guard cleanup on workflowRunID.
                if self.runningConversationID == workflowRunID {
                    self.isProcessing = false
                    self.runningConversationID = nil
                    self.runningConversation = nil
                }
                self.refreshList()
            }
            do {
                try await assistantService.send(userText: suggestion.pattern.promptExemplar, conversation: &conv, skipUserAppend: true)
                self.commitFinishedConversation(conv)
            } catch is CancellationError {
                self.commitFinishedConversation(conv)
            } catch {
                self.setErrorIfStillWatching(runID: conv.id, message: error.localizedDescription)
                // BUG FIX (HIGH): persist partial state on error so the workflow
                // context and prompt exemplar aren't silently lost.
                self.commitFinishedConversation(conv)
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
        // BUG FIX: also merge when this is the *running* conversation even if
        // the user has navigated away. `mergeStreamingMessages` routes the
        // snapshot into `runningConversation` (the off-screen mirror) so the
        // tool messages streamed by this delegate call accumulate in the
        // originating conversation — and land on screen the moment the user
        // switches back via `selectConversation`.
        let isActiveMatch = self.activeConversation?.id == conversation.id
        let isRunningMatch = self.runningConversationID == conversation.id
        if isActiveMatch || isRunningMatch {
            self.mergeStreamingMessages(into: conversation)
        }
    }

    /// Grounding-driven auto-retry. The checker found a claim that's
    /// genuinely false AND knows which tool the agent should have called
    /// (e.g., "you said you wrote `/Documents/x.pdf` but it's not on
    /// disk; call `document_create_pdf` with `filename: \"x.pdf\"`").
    /// We feed `hint` straight back through `send()` like the user typed
    /// it, so the agent re-enters the loop with concrete next steps and
    /// the missing file actually appears. Capped to one retry per turn
    /// via `lastAutoRetryUserText` so a model that keeps fabricating the
    /// same path in a loop can't pin the agent forever.
    func assistantService(_ service: AssistantService, requestsAutoRetry hint: String, originalUserText: String) {
        // One-shot guard: if the same originating user message has already
        // triggered an auto-retry in this conversation, fall through silently
        // — the user will see the standard "[✗ Grounding check failed]"
        // footer and can decide whether to continue manually.
        if !originalUserText.isEmpty,
           lastAutoRetryUserText == originalUserText {
            return
        }
        lastAutoRetryUserText = originalUserText.isEmpty ? nil : originalUserText

        // CRITICAL FIX: the original implementation called `send()` synchronously
        // here, but `requestsAutoRetry` fires from a post-turn delegate hook
        // that is still inside the outer `send()`'s wrapping Task — meaning
        // `isProcessing` is still true. The inner `send()` would hit the
        // `guard !isProcessing` and silently return, leaving the user with
        // a misleading "auto-retrying…" footer and no actual retry.
        //
        // Wait for the outer turn to finish releasing `isProcessing`, then
        // dispatch the retry. Bounded retry budget so a wedged turn doesn't
        // pin the auto-retry task forever.
        let prefixed = "[Auto-retry — grounding self-heal]\n\(hint)"
        Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(20)
            while self.isProcessing && Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000) // 50 ms
            }
            if self.isProcessing {
                // Outer turn never released — surface a clean error rather
                // than silently dropping the retry.
                self.errorMessage = "Grounding auto-retry was skipped — previous turn is still running."
                return
            }
            self.inputText = prefixed
            self.send()
        }
    }
}
