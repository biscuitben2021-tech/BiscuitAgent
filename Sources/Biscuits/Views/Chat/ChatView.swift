import SwiftUI
import AppKit

// MARK: - ChatView (Main Chat Interface)

struct ChatView: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var vmState: VMState
    @ObservedObject var collaborationManager: CollaborationManager
    @ObservedObject var agentCatalog: AgentCatalog
    /// Optional event store. When provided, assistant message rows show a
    /// "Trace" button that opens a per-turn waterfall view.
    var eventStore: AgentEventStore? = nil
    /// Drives the streaming-pill cost rows and the "Budget paused — resume?"
    /// banner. Threaded through from `AppCoordinator` via `ContentView`.
    @ObservedObject var costGovernor: CostGovernor

    @State private var scrollProxy: ScrollViewProxy?
    @State private var showAgentPicker = false
    /// When set, presents `TraceView` for the given (conversationID, turnID).
    /// `turnID` is the assistant message id of the turn the user clicked Trace on.
    @State private var tracingTurn: TracingTurn?

    /// Identifiable wrapper so `.sheet(item:)` re-presents on every click.
    private struct TracingTurn: Identifiable, Equatable {
        let id: UUID  // = turnID
        let conversationID: UUID
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color(nsColor: .windowBackgroundColor).ignoresSafeArea()

            // Resume banner: shown above any content (empty state or live chat)
            // when a previous run was interrupted mid-autonomous-task. Sits on top
            // of the ZStack so it appears regardless of which branch below renders.
            if let snapshot = viewModel.pendingResumeSnapshot {
                VStack(spacing: 0) {
                    AutonomousResumeBannerView(
                        snapshot: snapshot,
                        onResume: { viewModel.acceptResumeBanner() },
                        onDiscard: { viewModel.discardResumeBanner() },
                        onViewPlan: { viewModel.viewResumePlan() }
                    )
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    Spacer(minLength: 0)
                }
                .zIndex(1)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            if viewModel.currentMessages.isEmpty && !viewModel.isProcessing {
                VStack(spacing: 0) {
                    // Even on the empty state, surface the privacy strip so the
                    // user can tell they're in incognito / ephemeral mode before
                    // they start typing.
                    if let priv = viewModel.activeConversation?.privacy, priv.isPrivate {
                        PrivacyHeaderStrip(privacy: priv)
                            .padding(.top, 8)
                            .padding(.horizontal, 12)
                    }
                    emptyState
                }
                .transition(.opacity)
            } else {
                VStack(spacing: 0) {
                    // Privacy strip — distinct red/orange dot + tooltip listing
                    // exactly what the active mode skips. Sits at the very top
                    // so it's the first thing visible whenever a private chat
                    // is in focus.
                    if let priv = viewModel.activeConversation?.privacy, priv.isPrivate {
                        PrivacyHeaderStrip(privacy: priv)
                            .padding(.top, 8)
                            .padding(.horizontal, 12)
                    }

                    // Status pill
                    if viewModel.isProcessing {
                        StatusPillView(
                            status: vmState.session.agentState.status,
                            task: vmState.session.agentState.currentTask,
                            activity: viewModel.currentActivity,
                            sessionTokens: viewModel.sessionTokenTotal
                        )
                        .padding(.top, 8)
                    }

                    // Test harness pill — surfaces "Tests: X/Y" when a baseline
                    // has been recorded for the current coding session. Goes
                    // red when there are net new failures vs the baseline.
                    if let harness = viewModel.testHarness {
                        TestHarnessPillView(harness: harness)
                            .padding(.top, 4)
                    }

                    // Emergency stop bar — persistent and prominent whenever the
                    // autonomous loop or scheduled task runner is active. Always
                    // visible so the user can halt everything with one click.
                    if viewModel.isAutonomousMode || viewModel.taskRunner?.isBusy == true {
                        HStack(spacing: 8) {
                            Image(systemName: "bolt.fill")
                                .foregroundStyle(.orange)
                                .font(.system(size: 11))
                            Text(viewModel.taskRunner?.isBusy == true ? "Autonomous task running" : "Autonomous mode")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if viewModel.isAutonomousMode {
                                Button(action: { viewModel.autonomousLoop.pause() }) {
                                    Label("Pause", systemImage: "pause.fill")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            Button(action: {
                                viewModel.cancel()
                                viewModel.taskRunner?.cancel()
                            }) {
                                Label("Stop All", systemImage: "stop.fill")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .buttonStyle(.bordered)
                            .tint(.red)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    // Autonomous task progress
                    if viewModel.isAutonomousMode && !viewModel.autonomousLoop.tasks.isEmpty {
                        TaskProgressView(
                            loop: viewModel.autonomousLoop,
                            goalStack: viewModel.autonomousLoop.goalStack,
                            onPause: { viewModel.autonomousLoop.pause() },
                            onCancel: { viewModel.cancel() }
                        )
                        .padding(.top, 4)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    // Budget pause banner — internally observes the autonomous
                    // loop's `pendingBudgetPause` and renders only when the
                    // loop is parked on the budget continuation. Patterned on
                    // TaskProgressView so the parent doesn't have to re-render
                    // when the pause toggles.
                    BudgetPauseBannerView(loop: viewModel.autonomousLoop)
                        .padding(.top, 4)
                        .padding(.horizontal, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))

                    // Compaction banner — only the most recent compacted segment
                    // is surfaced. Tap to expand the verbatim turns + restore.
                    if let segment = viewModel.activeConversation?.compactedHistory?.last {
                        CompactionBannerView(
                            segment: segment,
                            onTap: { viewModel.inspectingCompactedSegment = segment }
                        )
                        .padding(.top, 4)
                        .padding(.horizontal, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .id(segment.id)
                    }

                    // Feature 15: shadow-mode "Replay for real" banner. Surfaces
                    // when a shadow run has finished (the user toggled shadow
                    // off) so they can re-execute the same prompts against real
                    // state with one click. Hidden while shadow mode is still
                    // active so it doesn't compete with the dock toggle.
                    if !vmState.shadowMode, let lastRun = vmState.lastShadowRun {
                        ShadowReplayBannerView(
                            run: lastRun,
                            onReplay: { viewModel.replayLastShadowRun() },
                            onDismiss: { vmState.clearLastShadowRun() }
                        )
                        .padding(.top, 4)
                        .padding(.horizontal, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .id(lastRun.id)
                    }

                    // Message list
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 12) {
                                ForEach(viewModel.currentMessages) { message in
                                    ChatMessageRow(
                                        message: message,
                                        assistantName: viewModel.assistantName,
                                        agentStatus: vmState.session.agentState.status,
                                        agentCatalog: agentCatalog,
                                        onShowTrace: eventStore == nil ? nil : { msg in
                                            if let conv = viewModel.activeConversation {
                                                tracingTurn = TracingTurn(id: msg.id, conversationID: conv.id)
                                            }
                                        },
                                        onBranch: { msgID in
                                            viewModel.branchConversation(at: msgID)
                                        }
                                    )
                                    .id(message.id)
                                }

                                // Live token metrics shown beneath the in-progress
                                // assistant message. The message itself now grows in
                                // place inside `currentMessages` (no separate ghost
                                // bubble) — see ChatViewModel.handleStreamingEvent.
                                if viewModel.isProcessing, let metrics = viewModel.streamingMetrics {
                                    StreamingMetricsView(
                                        metrics: metrics,
                                        costGovernor: costGovernor,
                                        calibratorMetrics: viewModel.uncertaintyCalibrator?.metrics
                                    )
                                        .padding(.leading, 12)
                                        .transition(.opacity)
                                        .id("streaming-metrics")
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                        }
                        .onAppear { scrollProxy = proxy }
                        .onChange(of: viewModel.currentMessages.count) { _ in
                            scrollToBottom()
                        }
                        .onChange(of: viewModel.isProcessing) { _ in
                            scrollToBottom()
                        }
                        // Throttle scroll-to-bottom during streaming so we don't
                        // re-trigger layout on every single token. Tying scroll to
                        // the running token count gives ~one scroll per ~24 chars
                        // of streamed text instead of one per delta.
                        .onChange(of: viewModel.streamingMetrics?.outputChunksSoFar ?? 0) { _ in
                            scrollToBottom()
                        }
                        // Activity panel scroll-to-message: when the user clicks
                        // a tool event, the view model sets pendingScrollToMessageID.
                        .onChange(of: viewModel.pendingScrollToMessageID) { target in
                            guard let target else { return }
                            withAnimation(.easeOut(duration: 0.25)) {
                                proxy.scrollTo(target, anchor: .center)
                            }
                            // Clear the request after consuming it so a repeat click works.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                if viewModel.pendingScrollToMessageID == target {
                                    viewModel.pendingScrollToMessageID = nil
                                }
                            }
                        }
                    }

                    // Error banner with recovery actions
                    if let error = viewModel.errorMessage {
                        RecoveryBannerView(
                            error: RecoveryError.from(
                                NSError(domain: "Biscuits", code: 0, userInfo: [NSLocalizedDescriptionKey: error])
                            )
                        ) { action in
                            switch action {
                            case .retry:
                                viewModel.errorMessage = nil
                                viewModel.retryLastMessage()
                            case .copyDebugReport:
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(error, forType: .string)
                            case .editConfig, .switchProvider, .openSettings:
                                NotificationCenter.default.post(name: .init("OpenSettings"), object: nil)
                                viewModel.errorMessage = nil
                            default:
                                viewModel.errorMessage = nil
                            }
                        }
                        .padding(.horizontal, 8)
                    }

                    // Self-critique "Continue refining?" inline banner
                    if let pending = viewModel.pendingSingleTurnCritique {
                        ContinuePromptView(
                            score: pending.result.score,
                            reason: pending.result.reason,
                            suggestedImprovement: pending.result.suggestedImprovement,
                            onContinue: { viewModel.approveSingleTurnRefinement() },
                            onStop:     { viewModel.rejectSingleTurnRefinement() }
                        )
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    // Calibrator clarification banner — surfaces when the
                    // agent emitted a clarifying question that the calibrator
                    // scored as preferable (yellow) or necessary (red).
                    // Suppressed `.unnecessary` verdicts never reach this view.
                    if let pendingClarification = viewModel.pendingClarification {
                        ClarificationBannerView(
                            pending: pendingClarification,
                            onSkipWithAssumption: { viewModel.dismissClarificationWithAssumption() },
                            onDismiss: { viewModel.dismissClarification() }
                        )
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    // Workflow suggestion banner — non-blocking hint when the
                    // matcher detects a similar past workflow. The user can
                    // accept (re-run the workflow) or dismiss and continue.
                    if let suggestion = viewModel.pendingWorkflowSuggestion {
                        WorkflowSuggestionBanner(
                            suggestion: suggestion,
                            onAccept: { viewModel.acceptWorkflowSuggestion() },
                            onDismiss: { viewModel.dismissWorkflowSuggestion() }
                        )
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    // Input bar
                    inputBar
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.currentMessages.isEmpty && !viewModel.isProcessing)
        // MCP connection approval dialog
        .sheet(item: $viewModel.pendingMCPApproval) { request in
            MCPConnectionApprovalView(
                service: request.service,
                reason: request.reason
            ) { result in
                viewModel.resolveApproval(result)
            }
        }
        // Compaction banner expand sheet — verbatim transcript + restore action.
        .sheet(item: $viewModel.inspectingCompactedSegment) { segment in
            CompactedSegmentSheet(
                segment: segment,
                onRestore: { viewModel.restoreCompactedSegment(segment) },
                onClose: { viewModel.inspectingCompactedSegment = nil }
            )
        }
        // Resume-plan inspector — shown when the user clicks "View Plan" on the
        // resume banner. Displays the persisted plan, original request, and any
        // mid-run redirections, plus Resume / Discard / Close actions.
        .sheet(item: $viewModel.resumePlanInspection) { snapshot in
            ResumePlanInspectorView(
                snapshot: snapshot,
                onResume: { viewModel.acceptResumeBanner() },
                onDiscard: { viewModel.discardResumeBanner() },
                onClose: { viewModel.resumePlanInspection = nil }
            )
        }
        // OpenTelemetry-style waterfall trace for a single turn.
        .sheet(item: $tracingTurn) { turn in
            if let store = eventStore {
                TraceView(
                    eventStore: store,
                    conversationID: turn.conversationID,
                    turnID: turn.id,
                    chatVM: viewModel,
                    isPresented: Binding(
                        get: { tracingTurn != nil },
                        set: { if !$0 { tracingTurn = nil } }
                    )
                )
            }
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 32) {
            Spacer()

            GoldenCircleView(state: .idle, size: 80)
                .frame(width: 100, height: 100)

            Text("How can I help you today?")
                .font(.title2.weight(.medium))
                .foregroundColor(.primary)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                SuggestionCard(
                    icon: "doc.text",
                    title: "Write a document",
                    subtitle: "Draft a report, email, or notes"
                ) {
                    viewModel.inputText = "Help me write a document"
                    viewModel.send()
                }
                SuggestionCard(
                    icon: "magnifyingglass",
                    title: "Research a topic",
                    subtitle: "Search and summarize information"
                ) {
                    viewModel.inputText = "Help me research"
                    viewModel.send()
                }
                SuggestionCard(
                    icon: "chevron.left.forwardslash.chevron.right",
                    title: "Write some code",
                    subtitle: "Create scripts or edit files"
                ) {
                    viewModel.inputText = "Help me write some code"
                    viewModel.send()
                }
                SuggestionCard(
                    icon: "lightbulb",
                    title: "Brainstorm ideas",
                    subtitle: "Explore concepts and plans"
                ) {
                    viewModel.inputText = "Help me brainstorm"
                    viewModel.send()
                }
            }
            .frame(maxWidth: 460)

            Spacer()

            inputBar
        }
        .padding(.horizontal, 24)
    }

    // MARK: - Input Bar

    private var inputBar: some View {
        VStack(spacing: 4) {
            // Active agent badge (shown above input when an agent is active)
            if let agent = collaborationManager.activeAgent {
                ActiveAgentBadge(
                    agent: agent,
                    handoffCount: collaborationManager.activeSession?.handoffHistory.count ?? 0,
                    onTap: { showAgentPicker = true }
                )
                .padding(.horizontal, 16)
            }

            // Speech model loading / error banner — small inline strip,
            // never blocks the input bar.
            speechStatusBanner

            HStack(spacing: 10) {
                // Autonomous mode toggle
                Button(action: { viewModel.isAutonomousMode.toggle() }) {
                    Image(systemName: viewModel.isAutonomousMode ? "bolt.fill" : "bolt")
                        .font(.subheadline)
                        .foregroundColor(viewModel.isAutonomousMode ? Color(hex: "#C89B3C") : .secondary)
                }
                .buttonStyle(.plain)
                .help(viewModel.isAutonomousMode ? "Autonomous mode ON — agent will chain tasks" : "Enable autonomous mode")

                // Agent picker button
                Button(action: { showAgentPicker = true }) {
                    Image(systemName: collaborationManager.activeAgent != nil ? "person.2.fill" : "person.2")
                        .font(.subheadline)
                        .foregroundColor(
                            collaborationManager.activeAgent != nil
                                ? Color(hex: "#C89B3C")
                                : .secondary
                        )
                }
                .buttonStyle(.plain)
                .help("Select a specialist agent")
                .sheet(isPresented: $showAgentPicker) {
                    AgentPickerView(
                        catalog: agentCatalog,
                        collaborationManager: collaborationManager,
                        isPresented: $showAgentPicker
                    )
                }

                // Voice input button — only used to START recording or to load
                // the model. While recording/transcribing the golden ball on
                // the right takes over (tap the ball to stop & transcribe).
                Button(action: { viewModel.toggleVoiceInput() }) {
                    Image(systemName: speechIconName)
                        .font(.subheadline)
                        .foregroundColor(speechIconColor)
                }
                .buttonStyle(.plain)
                .help(speechHelpText)
                .disabled(
                    viewModel.isProcessing
                    || viewModel.speechService.state == .transcribing
                    || viewModel.speechService.state == .recording
                )

                TextField("Message \(viewModel.assistantName)...", text: $viewModel.inputText)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .cornerRadius(10)
                    .onSubmit {
                        if viewModel.canSend {
                            viewModel.send()
                        }
                    }

                if viewModel.isProcessing {
                    Button(action: { viewModel.cancel() }) {
                        ZStack {
                            Circle()
                                .fill(Color.orange.opacity(0.12))
                                .frame(width: 34, height: 34)
                            Image(systemName: "stop.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.orange)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Stop")
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                } else if viewModel.speechService.state == .recording {
                    // Tap the golden ball to stop recording & transcribe.
                    Button(action: { viewModel.toggleVoiceInput() }) {
                        GoldenCircleView(state: .recording, size: 28)
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.plain)
                    .help("Tap to stop & transcribe")
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                } else if viewModel.speechService.state == .transcribing {
                    // Show transcribing animation; not tappable.
                    GoldenCircleView(state: .transcribing, size: 28)
                        .frame(width: 34, height: 34)
                        .help("Transcribing…")
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                } else {
                    Button(action: { viewModel.send() }) {
                        GoldenCircleView(state: .idle, size: 28)
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.plain)
                    .disabled(!viewModel.canSend)
                    .opacity(viewModel.canSend ? 1.0 : 0.4)
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    // MARK: - Speech Status Banner

    @ViewBuilder
    private var speechStatusBanner: some View {
        switch viewModel.speechService.state {
        case .loading(let progress):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                if let p = progress {
                    Text("Downloading speech model — \(Int(p * 100))%")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("Preparing speech model…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Cancel") { viewModel.speechService.cancelLoad() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundColor(.accentColor)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
            .cornerRadius(8)
            .padding(.horizontal, 16)
            .transition(.opacity)
        case .error(let msg):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.red)
                    .font(.caption)
                Text(msg)
                    .font(.caption)
                    .foregroundColor(.primary)
                    .lineLimit(2)
                Spacer()
                Button("Dismiss") { viewModel.speechService.dismissError() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundColor(.accentColor)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.red.opacity(0.08))
            .cornerRadius(8)
            .padding(.horizontal, 16)
            .transition(.opacity)
        default:
            EmptyView()
        }
    }

    // MARK: - Speech Button Helpers

    private var speechIconName: String {
        switch viewModel.speechService.state {
        case .recording: return "mic.fill"
        case .transcribing: return "waveform"
        case .loading: return "arrow.down.circle"
        default: return "mic"
        }
    }

    private var speechIconColor: Color {
        switch viewModel.speechService.state {
        case .recording: return .red
        case .transcribing: return Color(hex: "#C89B3C")
        case .loading: return .secondary
        case .error: return .red.opacity(0.6)
        default: return .secondary
        }
    }

    private var speechHelpText: String {
        switch viewModel.speechService.state {
        case .recording: return "Stop recording"
        case .transcribing: return "Transcribing..."
        case .loading: return "Loading speech model..."
        case .error(let msg): return msg
        default: return "Voice input"
        }
    }

    // MARK: - Helpers

    private func scrollToBottom() {
        withAnimation(.easeOut(duration: 0.15)) {
            // Anchor on the streaming metrics row while a turn is active so the
            // scroll keeps up with both the growing message and the metrics chip
            // beneath it. Otherwise scroll to the last committed message.
            if viewModel.isProcessing && viewModel.streamingMetrics != nil {
                scrollProxy?.scrollTo("streaming-metrics", anchor: .bottom)
            } else if let last = viewModel.currentMessages.last {
                scrollProxy?.scrollTo(last.id, anchor: .bottom)
            }
        }
    }
}

// MARK: - ChatMessageRow

struct ChatMessageRow: View {
    let message: AssistantMessage
    let assistantName: String
    let agentStatus: VMAgentStatus
    var agentCatalog: AgentCatalog?
    /// Invoked when the user clicks the per-message "Trace" button. Optional
    /// so chat surfaces without an event store (e.g. preview) still compile.
    var onShowTrace: ((AssistantMessage) -> Void)?
    /// Invoked when the user clicks the per-message "Branch here" button.
    /// ChatView wires this to `ChatViewModel.branchConversation(at:)`. Nil =
    /// no button is rendered.
    var onBranch: ((UUID) -> Void)? = nil

    @State private var toolResultsExpanded = false
    @State private var isHovering = false

    var body: some View {
        Group {
            if message.role == .user {
                userRow
            } else if message.role == .assistant {
                assistantRow
            } else if message.role == .tool {
                toolRow
            } else {
                EmptyView()
            }
        }
        .onHover { isHovering = $0 }
        .overlay(alignment: .topTrailing) {
            if let onBranch, isHovering, message.role == .user || message.role == .assistant {
                BranchHereButton(action: { onBranch(message.id) })
                    .padding(.trailing, 12)
                    .padding(.top, 2)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.12), value: isHovering)
    }

    // MARK: User Message

    private var userRow: some View {
        HStack {
            Spacer(minLength: 60)
            Text(message.text)
                .font(.body)
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.accentColor)
                .clipShape(UserBubbleShape())
                .textSelection(.enabled)
                .contextMenu {
                    Button(action: { copyToClipboard(message.text) }) {
                        Label("Copy Message", systemImage: "doc.on.doc")
                    }
                }
        }
    }

    // MARK: Assistant Message

    private var assistantRow: some View {
        HStack(alignment: .top, spacing: 10) {
            GoldenCircleView(
                state: AgentAnimationState.from(agentStatus),
                size: 24
            )
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 6) {
                // Per-message header with the Trace button. Hidden when the
                // message has no tool calls (nothing meaningful to trace) or
                // when no callback is wired (chat without agent infra).
                if onShowTrace != nil, let calls = message.toolCalls, !calls.isEmpty {
                    HStack(spacing: 6) {
                        Text(assistantName)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.secondary)
                        Spacer()
                        Button {
                            onShowTrace?(message)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "magnifyingglass.circle.fill")
                                    .font(.system(size: 10))
                                Text("Trace")
                                    .font(.system(size: 10, weight: .medium))
                            }
                            .foregroundColor(Color(hex: "#C89B3C"))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(Color(hex: "#C89B3C").opacity(0.12))
                            )
                        }
                        .buttonStyle(.plain)
                        .help("Open OpenTelemetry-style trace for this turn")
                    }
                }

                if !message.text.isEmpty {
                    Text(message.text)
                        .font(.body)
                        .foregroundColor(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        // Smooth the implicit layout change as the text grows during
                        // streaming. Tied to character count (not the string itself)
                        // so SwiftUI animates the frame instead of cross-fading text.
                        .animation(.linear(duration: 0.08), value: message.text.count)
                        .contextMenu {
                            Button(action: { copyToClipboard(message.text) }) {
                                Label("Copy Message", systemImage: "doc.on.doc")
                            }
                            if let meta = message.metadata, let tokens = meta.tokensUsed {
                                Divider()
                                Text("\(tokens) tokens")
                            }
                        }
                }

                // Tool calls (with handoff detection)
                if let toolCalls = message.toolCalls, !toolCalls.isEmpty {
                    ForEach(toolCalls, id: \.id) { call in
                        if call.name == "collaboration_handoff",
                           let divider = HandoffDividerView.from(
                               toolCall: call,
                               catalog: agentCatalog,
                               currentAgentName: nil
                           ) {
                            divider
                        } else {
                            toolCallBadge(call)
                        }
                    }
                }

                // Deliverable cards (detect file creation tool calls)
                if let toolCalls = message.toolCalls {
                    ForEach(deliverables(from: toolCalls), id: \.path) { deliverable in
                        DeliverableCard(name: deliverable.name, path: deliverable.path)
                    }
                }
            }

            Spacer(minLength: 40)
        }
    }

    // MARK: Tool Result Row

    private var toolRow: some View {
        Group {
            if let result = message.toolResult {
                // F5: detect workspace file paths in tool output and render
                // a rich card with thumbnail + actions. Falls back to the
                // existing disclosure group for plain-text results.
                if let rich = richResultDescriptor(for: result) {
                    RichToolResultView(
                        path: rich.path,
                        subtitle: rich.subtitle,
                        exportDestination: rich.exportDestination,
                        isError: result.isError
                    )
                    .padding(.leading, 38)
                    .padding(.trailing, 40)
                } else {
                    DisclosureGroup(isExpanded: $toolResultsExpanded) {
                        Text(result.content)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color(nsColor: .controlBackgroundColor))
                            .cornerRadius(6)
                            .contextMenu {
                                Button(action: { copyToClipboard(result.content) }) {
                                    Label("Copy Tool Result", systemImage: "doc.on.doc")
                                }
                            }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: result.isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                                .foregroundColor(result.isError ? .red : .green)
                                .font(.caption)
                            Text("Tool Result")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.leading, 38)
                }
            }
        }
    }

    // MARK: Rich Tool Result Detection

    /// Descriptor extracted from a tool result payload when it looks like a
    /// workspace-file artifact. Captures the VM path, an optional subtitle
    /// (e.g. the "Visualization saved (1600×960 PNG, 128 KB)." line), and
    /// an optional export destination for export_* results.
    private struct RichResultDescriptor {
        let path: String
        let subtitle: String?
        let exportDestination: String?
    }

    /// Parse a tool result's text output for a rich-card signal. Three
    /// shapes are recognized:
    ///
    ///   1. `viz_*` / organizer output — first line is the VM path, second
    ///      line is a size/dimension summary.
    ///   2. `export_*` output — contains `Exported to <host>.` and
    ///      `Workspace copy preserved at <vm>.` lines.
    ///   3. Generic — any single line that starts with `/root/Workspace/`
    ///      and ends with a previewable extension.
    private func richResultDescriptor(for result: ToolResultPayload) -> RichResultDescriptor? {
        if result.isError { return nil }

        let trimmed = result.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lines = trimmed
            .split(whereSeparator: { $0.isNewline })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        // (Export result parsing removed — replaced by workspace branching system)

        // Shape 1 — viz/organizer result. First line is the VM path.
        if let firstLine = lines.first,
           firstLine.hasPrefix("/root/Workspace/"),
           Self.isPreviewable(firstLine) {
            let subtitle = lines.count >= 2 ? lines[1] : nil
            return RichResultDescriptor(
                path: firstLine,
                subtitle: subtitle,
                exportDestination: nil
            )
        }

        // Shape 3 — any line that matches the workspace-path pattern.
        if let match = lines.first(where: {
            $0.hasPrefix("/root/Workspace/") && Self.isPreviewable($0)
        }) {
            return RichResultDescriptor(
                path: match,
                subtitle: nil,
                exportDestination: nil
            )
        }

        return nil
    }

    /// Extensions we can thumbnail via `FilePreviewView`. Kept tight so we
    /// don't accidentally render cards for every text file.
    private static let previewableExts: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "tiff",
        "pdf", "svg", "md", "markdown", "txt", "log",
        "mp4", "mov", "m4v", "mp3", "m4a", "wav"
    ]

    private static func isPreviewable(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return previewableExts.contains(ext)
    }

    // MARK: Tool Call Badge

    private func toolCallBadge(_ call: ToolCall) -> some View {
        HStack(spacing: 4) {
            Image(systemName: iconForTool(call.name))
                .font(.caption2)
            Text(call.name)
                .font(.caption2.monospaced())
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color(hex: "#C89B3C").opacity(0.12))
        .foregroundColor(Color(hex: "#C89B3C"))
        .cornerRadius(6)
    }

    // MARK: Helpers

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func iconForTool(_ name: String) -> String {
        if name.hasPrefix("files_") { return "folder" }
        if name.hasPrefix("browser_") { return "globe" }
        if name.hasPrefix("notes_") { return "note.text" }
        if name.hasPrefix("code_") || name.hasPrefix("ide_") { return "chevron.left.forwardslash.chevron.right" }
        if name.hasPrefix("terminal_") { return "terminal" }
        return "wrench"
    }

    private struct FileDeliverable: Hashable {
        let name: String
        let path: String
    }

    private func deliverables(from calls: [ToolCall]) -> [FileDeliverable] {
        calls.compactMap { call in
            guard call.name == "files_write" || call.name == "notes_create" || call.name == "code_create_file",
                  let path = call.arguments["path"]?.stringValue else { return nil }
            let name = (path as NSString).lastPathComponent
            return FileDeliverable(name: name, path: path)
        }
    }
}

// MARK: - User Bubble Shape (16pt radius all corners, 4pt bottom-trailing for iMessage-style)

private struct UserBubbleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let r: CGFloat = 16   // main radius
        let s: CGFloat = 4    // small bottom-trailing radius
        var p = Path()
        // top-leading → top-trailing arc
        p.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r),
                 radius: r, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        // right edge → bottom-trailing arc (small)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - s))
        p.addArc(center: CGPoint(x: rect.maxX - s, y: rect.maxY - s),
                 radius: s, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        // bottom edge → bottom-leading arc
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.maxY - r),
                 radius: r, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        // left edge → top-leading arc
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r),
                 radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        return p
    }
}

// MARK: - DeliverableCard

private struct DeliverableCard: View {
    let name: String
    let path: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.fill")
                .foregroundColor(Color(hex: "#C89B3C"))
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.caption.bold())
                    .foregroundColor(.primary)
                Text(path)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text("Open in Workspace")
                .font(.caption2)
                .foregroundColor(Color(hex: "#C89B3C"))
        }
        .padding(10)
        .background(Color(hex: "#C89B3C").opacity(0.06))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(hex: "#C89B3C").opacity(0.2), lineWidth: 1)
        )
    }
}

// MARK: - PrivacyHeaderStrip
//
// Sticky red/orange dot + label that appears at the top of `ChatView` while
// the active conversation is in ephemeral or incognito mode. Hovering the
// strip surfaces a tooltip listing exactly what the mode skips, so the user
// can verify at a glance that nothing is being persisted.

struct PrivacyHeaderStrip: View {
    let privacy: ConversationPrivacy

    var body: some View {
        HStack(spacing: 8) {
            // Pulsing red dot — visually loud so it's hard to miss that the
            // current chat is leaving no trace.
            Circle()
                .fill(privacy == .incognito ? Color.red : Color.orange)
                .frame(width: 10, height: 10)
                .overlay(
                    Circle()
                        .stroke(Color.white.opacity(0.6), lineWidth: 1)
                )

            Image(systemName: privacy.systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(privacy == .incognito ? .red : .orange)

            Text(privacy.displayName)
                .font(.caption.weight(.semibold))
                .foregroundColor(.primary)

            Text("— nothing here is being saved")
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)

            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            (privacy == .incognito ? Color.red : Color.orange)
                .opacity(0.08)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    (privacy == .incognito ? Color.red : Color.orange).opacity(0.35),
                    lineWidth: 1
                )
        )
        .cornerRadius(8)
        .help(privacy.explanation)
    }
}

// MARK: - TestHarnessPillView

/// Compact pill that shows the current test baseline state, modelled on
/// `StatusPillView`. Hidden until the harness has actually run a baseline so
/// the pill doesn't take up space in non-coding chats. Goes red when the
/// latest diff has net new failures vs the recorded baseline.
struct TestHarnessPillView: View {
    @ObservedObject var harness: TestHarness

    var body: some View {
        // Stay invisible until there's something to show — non-coding chats
        // shouldn't see a test pill at all.
        Group {
            if let baseline = harness.baseline {
                content(baseline: baseline)
            } else if harness.isRunning {
                runningPlaceholder
            } else {
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func content(baseline: TestHarness.TestRunResult) -> some View {
        let display = effectiveDisplay(baseline: baseline)
        HStack(spacing: 8) {
            Image(systemName: display.icon)
                .font(.caption)
                .foregroundColor(display.tint)
            Text("Tests: \(display.passed)/\(display.total)")
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundColor(.primary)
            if let warning = display.warning {
                Divider().frame(height: 12)
                Text(warning)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(1)
            }
            if harness.isRunning {
                Divider().frame(height: 12)
                ProgressView()
                    .controlSize(.mini)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(display.tint.opacity(0.4), lineWidth: 1)
        )
        .cornerRadius(20)
    }

    private var runningPlaceholder: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.mini)
            Text("Tests: running baseline…")
                .font(.caption.weight(.medium))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .cornerRadius(20)
    }

    /// Resolves which run drives the pill state — prefer the most recent run
    /// (lastResult) when available so the pill flips red the instant a diff
    /// reveals a regression, even before the baseline value updates.
    private func effectiveDisplay(baseline: TestHarness.TestRunResult) -> Display {
        let current = harness.lastResult ?? baseline
        let netNew = harness.lastDiff?.netNewFailures ?? 0
        let regressed = netNew > 0 || current.failed > baseline.failed
        if regressed {
            let delta = netNew > 0 ? netNew : (current.failed - baseline.failed)
            return Display(
                passed: current.passed,
                total: current.total,
                tint: .red,
                icon: "xmark.octagon.fill",
                warning: "+\(delta) regression"
            )
        } else if current.failed > 0 {
            return Display(
                passed: current.passed,
                total: current.total,
                tint: .orange,
                icon: "exclamationmark.triangle.fill",
                warning: nil
            )
        } else {
            return Display(
                passed: current.passed,
                total: current.total,
                tint: .green,
                icon: "checkmark.circle.fill",
                warning: nil
            )
        }
    }

    private struct Display {
        let passed: Int
        let total: Int
        let tint: Color
        let icon: String
        let warning: String?
    }
}

// MARK: - StatusPillView

struct StatusPillView: View {
    let status: VMAgentStatus
    let task: String
    var activity: String = ""
    var sessionTokens: Int = 0

    var body: some View {
        HStack(spacing: 8) {
            GoldenCircleView(state: AgentAnimationState.from(status), size: 14)
                .frame(width: 16, height: 16)

            VStack(alignment: .leading, spacing: 1) {
                Text(primaryLabel)
                    .font(.caption.weight(.medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                if !activity.isEmpty && activity != primaryLabel {
                    Text(activity)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            if sessionTokens > 0 {
                Divider().frame(height: 12)
                HStack(spacing: 3) {
                    Image(systemName: "bolt.fill")
                        .font(.caption2)
                    Text("\(sessionTokens.formatted()) tok")
                        .font(.caption2.monospacedDigit())
                }
                .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .cornerRadius(20)
    }

    private var primaryLabel: String {
        task.isEmpty ? statusLabel : task
    }

    private var statusLabel: String {
        switch status {
        case .idle: return "Ready"
        case .thinking: return "Thinking..."
        case .writing: return "Writing..."
        case .searching: return "Searching..."
        case .reading: return "Reading..."
        case .working: return "Working..."
        case .done: return "Done"
        case .error: return "Error"
        case .waitingApproval: return "Waiting for approval"
        }
    }
}

// MARK: - SuggestionCard

struct SuggestionCard: View {
    let icon: String
    let title: String
    let subtitle: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundColor(Color(hex: "#C89B3C"))
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(isHovered ? Color(hex: "#C89B3C").opacity(0.08) : Color(nsColor: .controlBackgroundColor))
            .cornerRadius(12)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color(hex: "#C89B3C").opacity(isHovered ? 0.3 : 0.1), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - SidebarView

struct SidebarView: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var settingsStore: BiscuitsSettingsStore
    var onOpenWorkspace: () -> Void
    var onOpenSettings: () -> Void

    @State private var showProfilePicker = false
    @State private var selectedFolder: String? = nil  // nil = All, "" = unfiled
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var conversationToDelete: Conversation?
    @State private var showDeleteConfirmation = false
    @State private var renamingConversation: Conversation?
    @State private var folderMoveTarget: Conversation?   // separate from renamingConversation to avoid sheet/alert conflict
    @State private var renameText = ""

    var body: some View {
        VStack(spacing: 0) {
            // Profile switcher
            profileHeader

            Divider()

            // New chat button — primary action starts a normal chat; the menu
            // exposes ephemeral / incognito variants. macOS doesn't have a true
            // long-press, so SwiftUI's `Menu` with a `primaryAction` is the
            // closest equivalent: clicking the row starts a normal chat, while
            // clicking the dropdown chevron picks a privacy mode.
            Menu {
                Button {
                    viewModel.newConversation(privacy: .normal)
                } label: {
                    Label("New Chat", systemImage: ConversationPrivacy.normal.systemImage)
                }
                Button {
                    viewModel.newConversation(privacy: .ephemeral)
                } label: {
                    Label("New Ephemeral Chat", systemImage: ConversationPrivacy.ephemeral.systemImage)
                }
                Button {
                    viewModel.newConversation(privacy: .incognito)
                } label: {
                    Label("New Incognito Chat", systemImage: ConversationPrivacy.incognito.systemImage)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle.fill")
                        .foregroundColor(Color(hex: "#C89B3C"))
                    Text("New Chat")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            } primaryAction: {
                viewModel.newConversation()
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)

            // Folder filter bar
            if !viewModel.allFolderNames.isEmpty {
                folderFilterBar
            }

            Divider()

            // Conversation list
            if filteredConversations.isEmpty {
                Spacer()
                Text(viewModel.conversations.isEmpty ? "No conversations yet" : "No conversations in this folder")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        // Pinned section
                        let pinned = filteredConversations.filter(\.isPinned)
                        if !pinned.isEmpty {
                            Section {
                                ForEach(pinned) { conv in
                                    conversationRow(conv)
                                }
                            } header: {
                                sectionHeader("Pinned", icon: "pin.fill")
                            }
                        }

                        // Time-grouped unpinned conversations (chronological order)
                        let unpinned = filteredConversations.filter { !$0.isPinned }
                        let grouped = groupConversationsByTime(unpinned)
                        let sectionOrder = ["Today", "Yesterday", "This Week", "Older"]
                        ForEach(sectionOrder.filter { grouped[$0] != nil }, id: \.self) { section in
                            Section {
                                ForEach(grouped[section] ?? []) { conv in
                                    conversationRow(conv)
                                }
                            } header: {
                                sectionHeader(section)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Divider()

            // Bottom toolbar
            HStack(spacing: 12) {
                Button(action: onOpenWorkspace) {
                    HStack(spacing: 4) {
                        GoldenCircleView(state: .idle, size: 14)
                            .frame(width: 16, height: 16)
                        Text("Workspace")
                            .font(.caption)
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(minWidth: 240)
        .background(Color(nsColor: .windowBackgroundColor))
        .alert("Delete conversation?", isPresented: $showDeleteConfirmation, presenting: conversationToDelete) { conv in
            Button("Delete", role: .destructive) { viewModel.deleteConversation(conv) }
            Button("Cancel", role: .cancel) {}
        } message: { conv in
            Text("'\(conv.title)' will be permanently deleted.")
        }
        .alert("New Folder", isPresented: $showNewFolderAlert) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") {
                if !newFolderName.trimmedBiscuitsValue.isEmpty, let conv = folderMoveTarget {
                    viewModel.moveToFolder(conv, folder: newFolderName.trimmedBiscuitsValue)
                }
                newFolderName = ""; folderMoveTarget = nil
            }
            Button("Cancel", role: .cancel) { newFolderName = ""; folderMoveTarget = nil }
        }
        .sheet(item: $renamingConversation) { conv in
            RenameSheet(title: conv.title) { newTitle in
                viewModel.renameConversation(conv, newTitle: newTitle)
                renamingConversation = nil
            }
        }
    }

    // MARK: - Conversation Row with Context Menu

    /// A conversation flattened with its indentation level. Used to render the
    /// fork tree as a single ForEach without a self-recursive @ViewBuilder
    /// (which Swift can't infer an opaque return type for).
    private struct IndentedConversation: Identifiable {
        let conversation: Conversation
        let indentLevel: Int
        var id: UUID { conversation.id }
    }

    /// Walks `viewModel.forks(of:)` to flatten a parent conversation and all
    /// of its descendant forks into a depth-first list. Skips forks at the
    /// top level — they're rendered indented under their parent.
    private func flattenForkTree(rootedAt conv: Conversation, indentLevel: Int = 0) -> [IndentedConversation] {
        if indentLevel == 0 && conv.isFork { return [] }
        var out: [IndentedConversation] = [IndentedConversation(conversation: conv, indentLevel: indentLevel)]
        for fork in viewModel.forks(of: conv.id) {
            out.append(contentsOf: flattenForkTree(rootedAt: fork, indentLevel: indentLevel + 1))
        }
        return out
    }

    @ViewBuilder
    private func conversationRow(_ conv: Conversation, indentLevel: Int = 0) -> some View {
        ForEach(flattenForkTree(rootedAt: conv, indentLevel: indentLevel)) { entry in
            singleConversationRow(entry.conversation, indentLevel: entry.indentLevel)
        }
    }

    @ViewBuilder
    private func singleConversationRow(_ conv: Conversation, indentLevel: Int) -> some View {
        ConversationRow(
            conversation: conv,
            isActive: viewModel.activeConversation?.id == conv.id,
            onPin: { viewModel.togglePin(conv) },
            onDelete: {
                conversationToDelete = conv
                showDeleteConfirmation = true
            },
            indentLevel: indentLevel,
            divergenceCount: divergenceCount(for: conv)
        )
        .onTapGesture {
            viewModel.selectConversation(conv)
        }
        .contextMenu {
            // Pin / Unpin
            Button {
                viewModel.togglePin(conv)
            } label: {
                Label(conv.isPinned ? "Unpin" : "Pin", systemImage: conv.isPinned ? "pin.slash" : "pin")
            }

            Divider()

            // Rename
            Button {
                renamingConversation = conv
            } label: {
                Label("Rename", systemImage: "pencil")
            }

            // Move to folder
            Menu("Move to Folder") {
                // Existing folders
                ForEach(viewModel.allFolderNames, id: \.self) { folder in
                    Button {
                        viewModel.moveToFolder(conv, folder: folder)
                    } label: {
                        Label(folder, systemImage: conv.folderName == folder ? "checkmark" : "folder")
                    }
                }

                if !viewModel.allFolderNames.isEmpty { Divider() }

                // New folder — uses folderMoveTarget (separate from renamingConversation) to avoid sheet/alert conflict
                Button {
                    folderMoveTarget = conv
                    showNewFolderAlert = true
                } label: {
                    Label("New Folder...", systemImage: "folder.badge.plus")
                }

                // Remove from folder
                if conv.folderName != nil {
                    Divider()
                    Button {
                        viewModel.moveToFolder(conv, folder: nil)
                    } label: {
                        Label("Remove from Folder", systemImage: "folder.badge.minus")
                    }
                }
            }

            // Export — writes to /root/Workspace/Exports/ via WorkspaceOrganizer
            Menu {
                Button("Markdown") { viewModel.exportConversation(conv, format: .markdown) }
                Button("JSON") { viewModel.exportConversation(conv, format: .json) }
                Button("PDF") { viewModel.exportConversation(conv, format: .pdf) }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }

            // Branching actions — only meaningful when this row is a fork.
            if conv.isFork {
                Divider()
                Button {
                    viewModel.selectConversation(conv)
                    viewModel.requestCloseFork()
                } label: {
                    Label("Close fork (merge or discard)…", systemImage: "arrow.triangle.merge")
                }
            }

            Divider()

            // Delete
            Button(role: .destructive) {
                conversationToDelete = conv
                showDeleteConfirmation = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    /// How many messages have diverged between a fork and its parent since
    /// the branch anchor. The sidebar shows this as a "+N" badge so you can
    /// see at-a-glance which forks have actually progressed.
    private func divergenceCount(for conv: Conversation) -> Int {
        guard conv.isFork,
              let parentID = conv.parentID,
              let parent = viewModel.conversations.first(where: { $0.id == parentID }),
              let anchorID = conv.forkedFromMessageID,
              let forkAnchorIdx = conv.messages.firstIndex(where: { $0.id == anchorID }) else {
            return 0
        }
        // Messages in the fork that came AFTER the anchor.
        let forkTailCount = max(0, conv.messages.count - (forkAnchorIdx + 1))
        // Subtract the messages the parent shares past the same anchor — only
        // the truly diverged tail counts as "+N".
        let parentAnchorIdx = parent.messages.firstIndex(where: { $0.id == anchorID }) ?? -1
        let parentTailCount = max(0, parent.messages.count - (parentAnchorIdx + 1))
        // Show the larger of "what the fork added" vs "how it differs from
        // the parent's continuation" — both signal divergence.
        return max(forkTailCount, abs(forkTailCount - parentTailCount))
    }

    // MARK: - Folder Filter Bar

    private var folderFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                folderChip(name: "All", folder: nil)
                ForEach(viewModel.allFolderNames, id: \.self) { folder in
                    folderChip(name: folder, folder: folder)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
    }

    private func folderChip(name: String, folder: String?) -> some View {
        let isSelected = selectedFolder == folder
        return Button {
            selectedFolder = isSelected ? nil : folder
        } label: {
            HStack(spacing: 3) {
                Image(systemName: folder == nil ? "tray.2" : "folder")
                    .font(.caption2)
                Text(name)
                    .font(.caption2.weight(.medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(isSelected ? Color(hex: "#C89B3C").opacity(0.15) : Color(nsColor: .controlBackgroundColor))
            .foregroundColor(isSelected ? Color(hex: "#C89B3C") : .secondary)
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Section Header

    private func sectionHeader(_ title: String, icon: String? = nil) -> some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundColor(Color(hex: "#C89B3C"))
            }
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    // MARK: - Filtering & Grouping

    private var filteredConversations: [Conversation] {
        let sorted = viewModel.conversations.sorted { $0.updatedAt > $1.updatedAt }
        guard let folder = selectedFolder else { return sorted }
        return sorted.filter { $0.folderName == folder }
    }

    private func groupConversationsByTime(_ convos: [Conversation]) -> [String: [Conversation]] {
        let calendar = Calendar.current
        var result: [String: [Conversation]] = [:]
        for conv in convos {
            let key: String
            if calendar.isDateInToday(conv.updatedAt) {
                key = "Today"
            } else if calendar.isDateInYesterday(conv.updatedAt) {
                key = "Yesterday"
            } else if let daysAgo = calendar.dateComponents([.day], from: conv.updatedAt, to: Date()).day, daysAgo < 7 {
                key = "This Week"
            } else {
                key = "Older"
            }
            result[key, default: []].append(conv)
        }
        return result
    }

    // MARK: - Profile Header

    private var profileHeader: some View {
        Button(action: { showProfilePicker.toggle() }) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color(hex: activeProfileColor))
                    .frame(width: 24, height: 24)
                    .overlay(
                        Text(activeProfileInitial)
                            .font(.caption2.bold())
                            .foregroundColor(.white)
                    )

                VStack(alignment: .leading, spacing: 1) {
                    Text(activeProfileName)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.primary)
                    Text(settingsStore.settings.modelProvider.title)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showProfilePicker) {
            profilePickerContent
                .frame(width: 220)
        }
    }

    private var profilePickerContent: some View {
        VStack(spacing: 4) {
            ForEach(settingsStore.profiles) { profile in
                Button(action: {
                    settingsStore.activateProfile(profile)
                    showProfilePicker = false
                }) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color(hex: profile.colorHex))
                            .frame(width: 20, height: 20)
                            .overlay(
                                Text(String(profile.name.prefix(1)).uppercased())
                                    .font(.caption2.bold())
                                    .foregroundColor(.white)
                            )
                        Text(profile.name)
                            .font(.subheadline)
                        Spacer()
                        if settingsStore.activeProfileID == profile.id {
                            Image(systemName: "checkmark")
                                .font(.caption)
                                .foregroundColor(.accentColor)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
    }

    // MARK: - Profile Helpers

    private var activeProfileName: String {
        settingsStore.profiles.first(where: { $0.id == settingsStore.activeProfileID })?.name
            ?? settingsStore.settings.assistantName
    }

    private var activeProfileColor: String {
        settingsStore.profiles.first(where: { $0.id == settingsStore.activeProfileID })?.colorHex
            ?? "#C89B3C"
    }

    private var activeProfileInitial: String {
        String(activeProfileName.prefix(1)).uppercased()
    }
}

// MARK: - ConversationRow

struct ConversationRow: View {
    let conversation: Conversation
    let isActive: Bool
    var onPin: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    /// Indentation level — non-zero when the row is rendered as a child fork
    /// under its parent conversation. The sidebar bumps the leading inset and
    /// draws a small branch glyph for any indent > 0.
    var indentLevel: Int = 0
    /// When > 0 the row shows a small "+N" badge indicating how many messages
    /// have diverged from the parent since the branch anchor. The sidebar
    /// computes this off `forks(of:)` results.
    var divergenceCount: Int = 0

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            if indentLevel > 0 {
                // Branch glyph + spacer for the indent level. Drawn inline so
                // the row remains a single tappable HStack.
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 9))
                    .foregroundColor(Color(hex: "#C89B3C").opacity(0.7))
                    .padding(.leading, CGFloat(indentLevel - 1) * 12)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    if conversation.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8))
                            .foregroundColor(Color(hex: "#C89B3C"))
                    }
                    if conversation.isFork {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundColor(Color(hex: "#C89B3C"))
                    }
                    // Privacy badge — distinct icon for ephemeral / incognito so
                    // private chats are visually distinct in the sidebar.
                    if conversation.privacy.isPrivate {
                        Image(systemName: conversation.privacy.systemImage)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(conversation.privacy == .incognito ? .red : .orange)
                            .help(conversation.privacy.displayName)
                    }
                    Text(conversation.title)
                        .font(.subheadline)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if divergenceCount > 0 {
                        Text("+\(divergenceCount)")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundColor(Color(hex: "#C89B3C"))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color(hex: "#C89B3C").opacity(0.12), in: Capsule())
                            .help("\(divergenceCount) message\(divergenceCount == 1 ? "" : "s") diverged from parent")
                    }
                }
                HStack(spacing: 4) {
                    if let folder = conversation.folderName {
                        HStack(spacing: 2) {
                            Image(systemName: "folder")
                                .font(.system(size: 8))
                            Text(folder)
                                .font(.caption2)
                        }
                        .foregroundColor(Color(hex: "#C89B3C").opacity(0.7))
                    }
                    Text(conversation.previewText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if isHovered {
                // Show quick-action buttons on hover
                HStack(spacing: 2) {
                    if let onPin {
                        Button(action: onPin) {
                            Image(systemName: conversation.isPinned ? "pin.slash" : "pin")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(conversation.isPinned ? "Unpin" : "Pin")
                    }
                    if let onDelete {
                        Button(action: onDelete) {
                            Image(systemName: "trash")
                                .font(.system(size: 10))
                                .foregroundColor(.red.opacity(0.7))
                        }
                        .buttonStyle(.plain)
                        .help("Delete")
                    }
                }
                .transition(.opacity)
            } else {
                Text(Self.relativeDateFormatter.localizedString(for: conversation.updatedAt, relativeTo: Date()))
                    .font(.caption2)
                    .foregroundColor(.secondary.opacity(0.6))
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(isActive ? Color.accentColor.opacity(0.1) : (isHovered ? Color(nsColor: .controlBackgroundColor) : Color.clear))
        .cornerRadius(8)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .animation(.easeInOut(duration: 0.12), value: isHovered)
    }

    // Static formatter — allocated once, not on every render
    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()
}

// MARK: - RenameSheet

private struct RenameSheet: View {
    let title: String
    let onRename: (String) -> Void

    @State private var text: String = ""
    @Environment(\.dismiss) private var dismiss

    init(title: String, onRename: @escaping (String) -> Void) {
        self.title = title
        self.onRename = onRename
        _text = State(initialValue: title)
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Rename Conversation")
                .font(.headline)

            TextField("Conversation title", text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit { save() }

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Rename") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmedBiscuitsValue.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 320)
    }

    private func save() {
        let trimmed = text.trimmedBiscuitsValue
        guard !trimmed.isEmpty else { return }
        onRename(trimmed)
        dismiss()
    }
}
