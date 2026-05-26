import SwiftUI
import AppKit
import UniformTypeIdentifiers
#if canImport(Darwin)
import Darwin
#endif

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
    /// Multi-Session manager. Observed directly here (NOT forwarded through
    /// `ChatViewModel.objectWillChange` — see the project guardrails anti-pattern #4 and
    /// `MULTI_SESSION_PLAN.md` §4) so flipping `isEnabled` swaps the chat
    /// body between the timeline and the grid view, and the grid redraws
    /// when sessions change without thrashing the rest of `ChatView`.
    @ObservedObject var multiSessionManager: MultiSessionManager

    /// `<workspace>/Files/` — the user-imports directory inside the adopted
    /// workspace. The chat input's `+` menu uses this as the copy target
    /// when the user picks files via NSOpenPanel ("Add Files…"). When `nil`
    /// (no workspace adopted yet, e.g. the first-run setup screen) the
    /// "Add Files…" menu item is disabled.
    var workspaceFilesURL: URL? = nil
    /// Branch tracker for the inline staged-change review panel. The full
    /// review sheet still exists, but showing pending diffs next to the
    /// composer makes review-before-commit the default path.
    var branchTracker: BranchTracker? = nil
    /// Code intelligence providers for composer @-mentions.
    var codebaseIndexer: CodebaseIndexer? = nil
    var languageServer: IDELanguageServer? = nil
    var workspaceHandle: WorkspaceHandle? = nil

    @State private var scrollProxy: ScrollViewProxy?
    @State private var showAgentPicker = false
    /// Phase 2 (Agent Auto): one-time confirmation sheet shown the first
    /// time the user picks `.agentAuto`. Acknowledgement is persisted on
    /// `BiscuitsSettings.hasAcknowledgedAgentAuto`.
    @State private var showAgentAutoFirstUseSheet = false
    /// Files the user has staged to attach to the next outgoing message via
    /// drag-and-drop onto the chat or the `+` menu's "Attach to Message…"
    /// item. On send, each URL is copied into
    /// `<workspace>/Files/Chat/<convID>/` and a small note listing the new
    /// paths is prepended to the user's message so the agent picks them up
    /// via `files_read` / `files_search` automatically. Cleared after send.
    @State private var stagedAttachments: [URL] = []
    /// Visual highlight while a drag with file URLs is over the chat area.
    @State private var isDropTargetHighlighted: Bool = false
    /// Slash-menu controller. Shown when the user types `/` at the start
    /// of an otherwise-empty input. Filters as they keep typing.
    @State private var showSlashMenu = false
    /// @-mention controller for files, codebase symbols, semantic hits, and
    /// LSP workspace symbols.
    @State private var showMentionMenu = false
    @State private var mentionQuery = ""
    @State private var mentionSuggestions: [ComposerReferenceSuggestion] = []
    @State private var mentionSearchTask: Task<Void, Never>?
    @State private var composerMentions: [ComposerReferenceMention] = []
    /// Plan-mode suggestion bubble. Surfaces above the composer the
    /// instant the user types the word "plan" anywhere in their message
    /// (case-insensitive, word-boundary), inviting them to flip Plan
    /// Mode on for this turn. Hidden when: Plan Mode is already on, the
    /// user dismisses with the close button, the word is removed, or
    /// the message is sent. Once dismissed, the bubble stays hidden
    /// until the input clears so we don't nag — re-typing "plan" in a
    /// fresh draft re-arms it.
    @State private var showPlanSuggestion = false
    /// Sticky-dismiss flag — once the user closes the bubble we don't
    /// re-show it for the SAME draft. Reset when the input goes empty.
    @State private var planSuggestionDismissed = false
    /// First-run coach tour. Fires once per install when the user lands on
    /// an empty chat with zero prior conversations. Owned by the view so
    /// its state dies with the view (no persistent subscribers).
    @StateObject private var coachTour = AgentOSCoachTourController()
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
            DesignSystem.baseLightCanvas.ignoresSafeArea()

            // ALWAYS-VISIBLE FALLBACK (diagnostic + escape hatch).
            //
            // Renders at the very top of the ZStack unconditionally — so
            // the user can always tell ChatView is mounted and has a
            // non-zero drawable area. Previously this was gated on
            // `viewModel.activeConversation == nil`, which meant that if
            // something silently pinned `activeConversation` to a stale
            // in-memory value, the fallback would never render and the
            // user would see a blank detail pane with no escape hatch.
            // Unconditional rendering is the firmest diagnostic we have:
            // if this button is NOT visible, the problem is above
            // ChatView (the NavigationSplitView detail column collapsed
            // to zero width, or a parent view is covering the detail
            // pane with an opaque overlay).
            VStack {
                Button {
                    viewModel.newConversation()
                } label: {
                    Label(
                        viewModel.activeConversation == nil
                            ? "Start a new chat"
                            : "New chat",
                        systemImage: "plus.bubble.fill"
                    )
                        .font(DesignSystem.sans(13, weight: .medium))
                        .foregroundStyle(DesignSystem.accent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(DesignSystem.raised, in: Capsule())
                        .overlay(
                            Capsule().stroke(DesignSystem.hairline.opacity(0.45), lineWidth: 0.7)
                        )
                }
                .buttonStyle(.plain)
                .padding(.top, 20)
                // Hide the "Start a new chat" fallback when Multitask Mode
                // is on — the grid's "+ New Session" tile is the right
                // affordance there, and the fallback floating above the
                // grid would look stray. Also hide while the Linux VM boot
                // pill is visible (`linuxVMBootState` in `.booting` /
                // `.failed`); both controls land top-center with capsule
                // styling and would otherwise stack visually on first
                // launch. Keep the underlying button mounted so the
                // diagnostic fallback (per the project guardrails anti-pattern comments
                // above) still verifies ChatView is mounted — just hidden
                // via opacity + hit-testing.
                .opacity((viewModel.activeConversation == nil && !multiSessionManager.isEnabled && !vmState.pillShouldRemainVisible) ? 1.0 : 0.0)
                .allowsHitTesting(viewModel.activeConversation == nil && !multiSessionManager.isEnabled && !vmState.pillShouldRemainVisible)

                Spacer(minLength: 0)
            }
            .zIndex(10)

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

            // Linux VM boot-state pill — Phase 1 of the Linux VM
            // re-introduction (LINUX_VM_GAPS.md, locked 2026-05-13/14).
            // `WorkspaceBootstrap` kicks off `LinuxVM.bootInBackground(state:)`
            // during `AppCoordinator.init()`; that path flips
            // `vmState.linuxVMBootState` through `.booting` -> `.ready`
            // (or `.failed`). The pill lives at the outer ZStack level so
            // it surfaces above whichever body branch renders below (empty
            // state, message list, or multi-session grid) and disappears
            // once the VM reports `.ready`/`.idle`. The outer `if` keeps
            // the wrapping `VStack(+Spacer)` out of the layout entirely
            // when there's nothing to show, so the idle/ready states do
            // not intercept taps meant for the body below.
            // Resume-banner zIndex above us is 1 — we deliberately sit
            // below so that an action-required resume banner wins the
            // visual fight if both are shown simultaneously (rare: only
            // happens when a previous run was interrupted AND the VM is
            // still warming up on the same launch).
            // We gate on `pillShouldRemainVisible` instead of the raw state's
            // `isVisible` so a sub-second boot still surfaces the pill for
            // `VMState.pillMinimumDwellSeconds`. Without this, a 50ms
            // `.idle -> .booting -> .ready` transition coalesces the in/out
            // invalidations and the user never sees the pill at all (the
            // smoke-test report that motivated Phase 4 polish here).
            if vmState.pillShouldRemainVisible {
                VStack(spacing: 0) {
                    // `pillDisplayState` pins to `.booting` during the residual
                    // dwell hold so the pill doesn't render `EmptyView()` once
                    // the underlying state has already flipped to `.ready` —
                    // see VMState.pillDisplayState for the full rationale.
                    LinuxVMBootPill(bootState: vmState.pillDisplayState)
                        .padding(.top, 10)
                        .frame(maxWidth: .infinity, alignment: .center)
                    Spacer(minLength: 0)
                }
                .zIndex(0)
                .transition(.opacity)
            }

            if viewModel.currentMessages.isEmpty && !viewModel.isProcessing && !multiSessionManager.isEnabled {
                // Multi-Session Mode bypasses the chat empty-state because
                // the user expects the grid (with the "+ New Session" tile
                // and the composer below) even when no chat messages exist
                // — the chat conversation's emptiness is irrelevant once
                // the manager owns the workspace. The else branch below
                // renders the grid via the inner `if multiSessionManager
                // .isEnabled` swap in the message-list region.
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
                // Force the wrapper to fill the detail pane. Without this the
                // outer ZStack(alignment: .top) let the VStack stay at its
                // intrinsic height and the pane collapsed to zero. The
                // always-visible "Start a new chat" fallback lives at the
                // outermost ZStack level (above this branch) so it is not
                // dependent on the if-branch firing.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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

                    // Draft Mode resume banner. Pops above the message scroll
                    // when a previously persisted draft is loaded in
                    // `.awaitingReview` (chat switch / app relaunch). Two
                    // outs: Resume (dismisses the banner; the draft card
                    // below becomes the user's review surface) or Discard
                    // (drops the draft + closes the banner).
                    if vmState.draftResumeBannerShown,
                       let run = vmState.currentDraftRun,
                       run.status == .awaitingReview {
                        DraftResumeBannerView(
                            phaseCount: run.phases.count,
                            onResume: { viewModel.resumeDraft() },
                            onDiscard: {
                                viewModel.discardCurrentDraft()
                                viewModel.dismissResumeBanner()
                            }
                        )
                        .padding(.top, 8)
                        .padding(.horizontal, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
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
                        // Phase 2 (Agent Auto) kill / rerun / rollback hooks
                        // were drafted but never wired through — the API
                        // (`activeTaskID`, `kill(taskId:)`, `rerun(taskId:)`,
                        // `rollback(taskId:)`) doesn't exist on
                        // `AutonomousAgentLoop`. Passing `nil` keeps the
                        // existing TaskProgressView surface usable today
                        // and leaves the Phase-2 wiring as a clean follow-up.
                        TaskProgressView(
                            loop: viewModel.autonomousLoop,
                            goalStack: viewModel.autonomousLoop.goalStack,
                            onPause: { viewModel.autonomousLoop.pause() },
                            onCancel: { viewModel.cancel() },
                            onKill: nil,
                            onRerun: nil,
                            onRollback: nil
                        )
                        .padding(.top, 4)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    // Fast Mode in-flight progress (inline, compact).
                    //
                    // We can't gate this with `if let runner = viewModel.fastModeRunner,
                    // runner.activeRun != nil` because `fastModeRunner` is a
                    // `weak var` on the ChatViewModel — SwiftUI doesn't observe
                    // it. A run starting would not trigger ChatView's body
                    // recompute, so the inline panel would stay invisible.
                    // The wrapper below holds the runner as `@ObservedObject`
                    // and self-renders empty when there's no active run.
                    if let runner = viewModel.fastModeRunner {
                        FastModeProgressInline(runner: runner)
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

                    // (Replay-for-real banner removed 2026-04-30 — Plan Mode
                    // runs tools for real, so there's nothing to replay.)

                    // Phase-by-phase plan card. Only shown while Plan Mode
                    // is active AND a plan was generated for the current
                    // turn. Auto-clears when Plan Mode toggles off
                    // (`disablePlanMode` calls `clearShadowPlan`), or when
                    // the user dismisses it.
                    if vmState.planMode, let plan = vmState.shadowPlan {
                        ShadowPlanCardView(vmState: vmState, plan: plan)
                            .padding(.top, 4)
                            .padding(.horizontal, 12)
                            .transition(.move(edge: .top).combined(with: .opacity))
                            .id(plan.id)
                    }

                    // Draft Mode review card. Shown whenever the active
                    // conversation has a `currentDraftRun` that is not
                    // `.discarded`, regardless of whether the Draft Mode
                    // toggle is still on (a draft can outlive its toggle —
                    // the toggle controls whether the NEXT send drafts).
                    // Defensively mutually exclusive with the shadow plan
                    // card (planMode ↔ draftMode is enforced in VMState,
                    // but a stale `vmState.shadowPlan` could still be set
                    // when Draft Mode picks up; this guard keeps the chat
                    // from rendering both cards at once).
                    if let draft = vmState.currentDraftRun,
                       draft.status != .discarded,
                       vmState.shadowPlan == nil {
                        DraftPlanCardView(vmState: vmState, viewModel: viewModel)
                            .padding(.top, 4)
                            .padding(.horizontal, 12)
                            .transition(.move(edge: .top).combined(with: .opacity))
                            .id(draft.id)
                    }

                    if !viewModel.changeControlStages.isEmpty {
                        ChangeControlTimelineView(viewModel: viewModel)
                            .padding(.top, 6)
                            .padding(.horizontal, 12)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    // Message list — or the Multi-Session grid when
                    // Multitask Mode is on. The grid replaces the timeline
                    // entirely; the composer below stays put (composer
                    // sends route through `multiSessionManager.sendMessage`
                    // via `ChatViewModel.send()` — see Phase B routing).
                    if multiSessionManager.isEnabled {
                        MultiSessionGridView(manager: multiSessionManager)
                    } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 12) {
                                // BUG FIX (white-page during streaming): compute
                                // the "active" assistant-message id once here so
                                // only the most-recent streaming assistant row
                                // runs the animated `GoldenCircleView`. Every
                                // other row renders a static replica — see
                                // `StaticGoldenCircle`.
                                let activeAssistantID: UUID? = {
                                    guard viewModel.isProcessing else { return nil }
                                    return viewModel.currentMessages.last(where: { $0.role == .assistant })?.id
                                }()
                                // Hide individual tool-call chips + tool result
                                // rows when shadow mode is on AND a plan card
                                // is up — the plan card replaces them, advancing
                                // its arrow phase-by-phase. Per-tool details
                                // remain reachable behind the per-phase expand
                                // button on the card. Outside shadow mode the
                                // chat continues to show every tool call as before.
                                let hideToolDetails = vmState.planMode && vmState.shadowPlan != nil
                                ForEach(viewModel.currentMessages) { message in
                                    ChatMessageRow(
                                        message: message,
                                        assistantName: viewModel.assistantName,
                                        agentStatus: vmState.session.agentState.status,
                                        agentCatalog: agentCatalog,
                                        isActive: message.id == activeAssistantID,
                                        hideToolDetails: hideToolDetails,
                                        onShowTrace: eventStore == nil ? nil : { msg in
                                            if let conv = viewModel.activeConversation {
                                                tracingTurn = TracingTurn(id: msg.id, conversationID: conv.id)
                                            }
                                        },
                                        onBranch: { msgID in
                                            viewModel.branchConversation(at: msgID)
                                        },
                                        onRegenerate: { msgID in
                                            viewModel.regenerate(from: msgID)
                                        },
                                        onEditPrompt: { msgID in
                                            viewModel.editPrompt(from: msgID)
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
                        // BUG FIX: when `multiSessionManager.isEnabled` flips
                        // on, this ScrollViewReader is swapped out for the
                        // grid view but the captured `scrollProxy` lingered
                        // — every subsequent `scrollToBottom()` invoked
                        // `.scrollTo` against a dangling proxy (silent no-op
                        // but still wasted work on every streaming chunk).
                        // Clear the proxy on disappear so callers can short-
                        // circuit cleanly.
                        .onDisappear { scrollProxy = nil }
                        .onChange(of: viewModel.currentMessages.count) { _ in
                            scrollToBottom()
                        }
                        .onChange(of: viewModel.isProcessing) { _ in
                            scrollToBottom()
                        }
                        // BUG FIX (white-page during streaming): the old
                        // comment claimed `outputChunksSoFar` increments
                        // "per ~24 chars of streamed text" — it actually
                        // increments once per SSE chunk (per-token/per
                        // text-delta event, see StreamParser:89/140/185).
                        // That meant scrollToBottom was called ~8-20 times
                        // per second during streaming, each one scheduling
                        // a new animated scroll; layout starved and the
                        // detail pane went blank. Divide the count by 8 so
                        // the onChange fires once every ~8 chunks
                        // (~2-3 times/sec) rather than every chunk.
                        .onChange(of: (viewModel.streamingMetrics?.outputChunksSoFar ?? 0) / 8) { _ in
                            scrollToBottom()
                        }
                        // Activity panel scroll-to-message: when the user clicks
                        // a tool event, the view model sets pendingScrollToMessageID.
                        .onChange(of: viewModel.pendingScrollToMessageID) { target in
                            guard let target else { return }
                            withAnimation(.easeOut(duration: 0.25)) {
                                proxy.scrollTo(target, anchor: .center)
                            }
                            // BUG FIX: clear the pending target on the next
                            // runloop tick (not after a 0.3s asyncAfter). The
                            // previous 300ms window meant clicking the SAME
                            // message twice in quick succession silently no-op'd
                            // (the value didn't change between clicks, so
                            // `.onChange` never fired again). Clearing on the
                            // next runloop tick guarantees the next write to
                            // `pendingScrollToMessageID` fires `.onChange`
                            // reliably, while still avoiding a "modifying state
                            // during view update" warning.
                            DispatchQueue.main.async {
                                if viewModel.pendingScrollToMessageID == target {
                                    viewModel.pendingScrollToMessageID = nil
                                }
                            }
                        }
                    }
                    } // end if/else multiSessionManager.isEnabled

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

                    // Input bar — hidden when a multi-session card has taken
                    // over the full chat pane via fullscreen mode. The
                    // fullscreen view (`SessionCardFullscreenView`) ships
                    // its own footer composer that targets only the
                    // fullscreened session; rendering the main input bar
                    // here too would (a) double-mount the slash menu /
                    // staged-attachments `@State` machines and (b) confuse
                    // the user about which surface their send routes to.
                    // Plan §4 fullscreen subsection: "Footer: same composer
                    // pattern as the main chat (or just the mini-composer
                    // scoped to this session if reusing the main composer
                    // is invasive)." — we chose the focused mini-composer
                    // path inside `SessionCardFullscreenView`.
                    if multiSessionManager.fullscreenSessionID == nil {
                        inputBar
                    }
                }
                // BUG FIX (blank detail pane when the agent starts responding):
                // The empty-state branch above has `.frame(maxWidth: .infinity,
                // maxHeight: .infinity)` so it expands to fill the detail pane.
                // The main-chat branch (this VStack) was missing that modifier
                // entirely. The moment the user sent a message, `isProcessing`
                // flipped to true and the branch condition `isEmpty && !isProcessing`
                // became false — SwiftUI switched from the filled empty-state
                // VStack to THIS un-filled one. Without the fill modifier the
                // VStack collapses to its intrinsic height (status pill +
                // intrinsically zero-height ScrollView + input bar ≈ 90pt
                // pinned at the top of the ZStack). The remainder of the
                // window showed only the `Color(nsColor: .windowBackgroundColor)`
                // fill at the bottom of the outer ZStack — which is exactly
                // the "blank dark window with only toolbar buttons visible"
                // symptom the user reported. This is textbook the project guardrails
                // anti-pattern #7: ZStack(alignment: .top) children DO NOT
                // automatically fill the parent without an explicit frame
                // modifier; Spacer() alone is not enough because it expands
                // against the VStack's own layout, not the parent's. The
                // ScrollView in particular has zero intrinsic height and
                // will not grow unless given an explicit maxHeight bound.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // BUG FIX (blank detail pane): drop the outer implicit animation
        // on the top-level ZStack. It was driving an implicit crossfade
        // every time the empty-state condition flipped — on macOS 26
        // Tahoe this occasionally left the pane parked at opacity 0
        // when the transition never settled (interrupted by a second
        // state change before the 0.2s finish). The branch change is
        // discrete and reads fine without an animation wrapper.
        // .animation(.easeInOut(duration: 0.2), value: ...)
        .onAppear {
            // Diagnostic trace: written to `os_log` + Console.app so the
            // user can confirm ChatView actually mounted (vs. being
            // obscured by a parent view / sized to zero by the detail
            // column). If a blank white pane appears without this line
            // hitting the log, the failure is above ChatView.
            NSLog("[Biscuits] ChatView.body onAppear fired — detail pane is mounted")
            // Persistent diagnostic: writes to ~/Library/Logs/Biscuits/chatview.log
            // and starts the main-thread stall watchdog. If another
            // blank-pane regression happens, the log + `STALL` lines tell
            // us exactly when + how long the main runloop was blocked.
            ChatViewDiagnostics.recordMount()
            viewModel.refreshChangeControl()
        }
        .onChange(of: viewModel.activeConversation?.id) { _ in
            viewModel.refreshChangeControl()
        }
        .onDisappear {
            ChatViewDiagnostics.recordUnmount()
        }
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
        // Drag-and-drop file attach. Accepts file URLs from Finder onto
        // the entire chat surface; each dropped file is staged for the
        // next outgoing message via `stageAttachment`. The overlay
        // below renders a soft border + hint when a drag is active.
        .onDrop(of: [.fileURL], isTargeted: $isDropTargetHighlighted) { providers in
            return handleAttachmentDrop(providers: providers)
        }
        .overlay(
            Group {
                if isDropTargetHighlighted && workspaceFilesURL != nil {
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(DesignSystem.accent, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                        .background(
                            RoundedRectangle(cornerRadius: 16)
                                .fill(DesignSystem.accent.opacity(0.06))
                        )
                        .overlay(
                            VStack(spacing: 8) {
                                Image(systemName: "tray.and.arrow.down.fill")
                                    .font(.system(size: 28))
                                    .foregroundColor(DesignSystem.accent)
                                Text("Drop to attach")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.primary)
                            }
                        )
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
        )
    }

    // MARK: - Empty State

    /// Greetings rotate per launch so the line feels alive across sessions
    /// without flickering on every redraw. The first one is the canonical
    /// "Coffee and Biscuits time?" the user asked for; the rest are
    /// alternates so the surface doesn't get stale. Add freely — the list
    /// is just an array, no ordering constraint beyond aesthetic feel.
    private static let chatGreetings: [String] = [
        "What shall we think through next?",
        "A quieter way to move work forward.",
        "Bring the work that needs careful attention.",
        "Where should we make progress today?",
        "Ready when the problem is ready.",
        "Start with the rough version.",
        "What deserves a closer read?",
        "Let us give the next step some shape."
    ]

    // BUG FIX: defensively pick from `indices.randomElement()` instead of
    // `Int.random(in: 0..<count)` — the latter traps on an empty range,
    // which would happen if `chatGreetings` were ever populated from a
    // dynamic source. Today the array is hard-coded non-empty, but a
    // future refactor (loading from disk, A/B tuning) shouldn't have to
    // hunt down a crash here.
    @State private var greetingIndex: Int = ChatView.chatGreetings.indices.randomElement() ?? 0

    private var currentGreeting: String {
        guard !Self.chatGreetings.isEmpty else { return "" }
        return Self.chatGreetings[greetingIndex % Self.chatGreetings.count]
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 56)

            VStack(alignment: .leading, spacing: 16) {
                Text("BISCUITS OS")
                    .font(DesignSystem.specKicker())
                    .foregroundStyle(DesignSystem.accentTerracotta)

                Text(currentGreeting)
                    .font(DesignSystem.displayHeadline(size: 64))
                    .foregroundColor(DesignSystem.primaryText)
                    .tracking(-0.5)
                    .lineSpacing(4)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: 760, alignment: .leading)

                Text("A calm agent workspace for research, code, files, and the long messy middle of getting work done.")
                    .font(DesignSystem.body(size: 18))
                    .foregroundColor(DesignSystem.secondaryText)
                    .lineSpacing(6)
                    .frame(maxWidth: 680, alignment: .leading)
            }
            .frame(maxWidth: 900, alignment: .leading)

            Spacer(minLength: 40)

            inputBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 40)
        // First-run coach tour overlay. Self-hides after the user
        // completes or skips it; stored-preference means it won't
        // reappear on subsequent launches.
        .overlay(AgentOSCoachOverlay(controller: coachTour))
        .onAppear {
            coachTour.triggerIfEligible(conversationCount: viewModel.conversations.count)
        }
    }

    // MARK: - Input Bar

    private var inputBar: some View {
        VStack(spacing: 4) {
            // Top row above the input — exactly ONE bubble at a time:
            // the active-agent badge takes priority (it already conveys
            // "agent is acting + handoff count"); when no agent is active
            // we fall back to the autonomy-level chip so the user always
            // sees one piece of "active context" up here. This avoids the
            // earlier "two bubbles next to each other" look.
            HStack(spacing: 8) {
                if let agent = collaborationManager.activeAgent {
                    ActiveAgentBadge(
                        agent: agent,
                        handoffCount: collaborationManager.activeSession?.handoffHistory.count ?? 0,
                        onTap: { showAgentPicker = true }
                    )
                } else {
                    AutonomyLevelChip(viewModel: viewModel)
                }
                Spacer()
            }
            .padding(.horizontal, 16)

            // Speech model loading / error banner — small inline strip,
            // never blocks the input bar.
            speechStatusBanner

            if let branchTracker, branchTracker.pendingCount > 0 {
                BranchComposerStagingPanel(branchTracker: branchTracker)
                    .padding(.horizontal, 16)
                    .padding(.top, 2)
            }

            // Staged-attachment chips: one chip per pending file. Removable
            // via the X button. Sits just above the input HStack so it's
            // visually grouped with the message you're about to send, the
            // way ChatGPT / Claude.ai surface attachments.
            if !stagedAttachments.isEmpty {
                stagedAttachmentChips
            }

            // Plan-first indicator chip — visible when Deep Mode or Auto
            // Mode is on. The agent leads its reply with a `Plan:` summary
            // so the user can follow along. The chip's down arrow points
            // to where the plan will appear (in the upcoming reply).
            if viewModel.isDeepMode || viewModel.isAutonomousMode {
                planFirstIndicatorChip
            }

            HStack(spacing: 10) {
                // `+` accessory menu. Holds two affordances that don't
                // need their own button on the toolbar:
                //   - **Add Files…** — picks files via NSOpenPanel and
                //     copies them into `<workspace>/Files/` so the agent
                //     can read them via the `files_*` tools. Disabled
                //     when no workspace has been adopted yet.
                //   - **Auto Mode** — the autonomous-mode toggle that
                //     used to live as a standalone bolt button on the
                //     toolbar. The bolt was visually colliding with the
                //     Fast Mode launcher (also a bolt), so the toggle
                //     moved here. The active state surfaces in the
                //     Autonomous status banner above the input bar (the
                //     "Autonomous mode" / "Autonomous task running" row),
                //     so we don't need a separate active-state ornament
                //     on the `+` button itself.
                Menu {
                    Button {
                        pickFilesToAttachToMessage()
                    } label: {
                        Label("Attach to Message…", systemImage: "paperclip.circle")
                    }
                    .disabled(workspaceFilesURL == nil)
                    .help(workspaceFilesURL == nil
                          ? "Adopt a workspace first (Settings → Workspace)."
                          : "Pick files to attach to the next message you send.")

                    Button {
                        importFilesIntoWorkspace()
                    } label: {
                        Label("Add Files to Workspace…", systemImage: "paperclip")
                    }
                    .disabled(workspaceFilesURL == nil)
                    .help(workspaceFilesURL == nil
                          ? "Adopt a workspace first (Settings → Workspace)."
                          : "Copy files into <workspace>/Files/ so the agent can read them across all chats.")

                    Divider()

                    Toggle(isOn: $viewModel.isAutonomousMode) {
                        Label("Auto Mode", systemImage: "infinity")
                    }
                    .help(viewModel.isAutonomousMode
                          ? "Autonomous mode ON — agent will chain tasks across turns."
                          : "Enable autonomous mode to let the agent chain tasks across turns.")

                    // Deep Mode raises the per-turn tool-loop cap.
                    // Auto Mode implies Deep Mode (effective cap is computed
                    // as `isDeepMode || isAutonomousMode` in ChatViewModel) —
                    // disable the toggle while Auto Mode is on so the user
                    // sees the implication clearly instead of a stale "off".
                    Toggle(isOn: $viewModel.isDeepMode) {
                        Label("Deep Mode", systemImage: "chevron.down.2")
                    }
                    .disabled(viewModel.isAutonomousMode)
                    .help(deepModeHelpText)

                    // Plan Mode (formerly "Shadow Mode"): a visualization
                    // overlay that shows the agent's phase-by-phase plan
                    // in the chat as it runs. Tools execute for real —
                    // no dry-run, no synthetic responses, no wasted
                    // tokens. The card replaces the per-tool chip noise
                    // so the user follows progress at the phase level.
                    Toggle(isOn: planModeBinding) {
                        Label("Plan Mode", systemImage: "list.bullet.rectangle")
                    }
                    .help(vmState.planMode
                          ? "Plan Mode ON — chat shows the phase plan card while tools run for real. Tap a phase to see its tools."
                          : "Plan Mode OFF — turn on to see a phase-by-phase visualization of what the agent is doing.")

                    // Draft Mode: API-free review flow. Mutating tool
                    // calls are queued into a `DraftRun` instead of
                    // running live; the chat shows a review card where
                    // the user approves or rejects each phase. Approval
                    // replays the queued calls through the router with
                    // permissions bypassed (the user just approved
                    // them here). Mutually exclusive with Plan Mode at
                    // the VMState level — flipping this on auto-flips
                    // Plan Mode off.
                    Toggle(isOn: draftModeBinding) {
                        Label("Draft Mode", systemImage: "doc.text.magnifyingglass")
                    }
                    .help(vmState.draftMode
                          ? "Draft Mode ON — the agent will queue mutating tool calls for your review. Read-only calls still run live."
                          : "Draft Mode OFF — turn on to have the agent draft a phase-by-phase plan you approve before anything runs.")

                    // Thinking Mode — only surfaced for providers/models we
                    // support end-to-end (DeepSeek; OpenRouter routes that
                    // pass `reasoning_content` through). For DeepSeek, ON
                    // swaps the wire model to `deepseek-reasoner` so the
                    // endpoint runs the chain-of-thought before answering.
                    // The OpenAI-format parser captures the streamed
                    // `reasoning_content` and `ModelRequestBuilder` echoes
                    // it back on subsequent turns so DeepSeek's "must be
                    // passed back" 400 is avoided.
                    if viewModel.settingsStore.settings.supportsThinkingMode {
                        Toggle(isOn: thinkingModeBinding) {
                            Label("Thinking Mode", systemImage: "brain")
                        }
                        .help(viewModel.settingsStore.settings.thinkingModeEnabled
                              ? "Thinking Mode ON — model runs chain-of-thought before answering. Slower; more thorough."
                              : "Thinking Mode OFF — turn on for harder problems where the model should think step-by-step.")
                    }

                    Divider()

                    // Autonomy Level picker (Phase 1). Three levels:
                    //   Assisted       — read-only auto, all writes ask first
                    //   Workspace Auto — workspace-bounded mutations auto, externals ask
                    //   Agent Auto     — Phase 2 placeholder (disabled)
                    // Selecting writes to BiscuitsSettings.autonomyLevel; the
                    // active conversation snapshots the resolved level on its
                    // first turn so a mid-flight change cannot retroactively
                    // loosen permission for in-flight tool calls.
                    Menu {
                        ForEach(AutonomyLevel.allCases, id: \.self) { level in
                            Button {
                                guard level.isUserSelectablePhase2 else { return }
                                if level == .agentAuto
                                    && !viewModel.settingsStore.settings.hasAcknowledgedAgentAuto {
                                    showAgentAutoFirstUseSheet = true
                                    return
                                }
                                viewModel.settingsStore.settings.autonomyLevel = level
                            } label: {
                                HStack {
                                    if viewModel.settingsStore.settings.autonomyLevel == level {
                                        Image(systemName: "checkmark")
                                    }
                                    VStack(alignment: .leading) {
                                        Text(level.displayName)
                                        Text(level.explanation)
                                            .font(.caption)
                                    }
                                }
                            }
                            .disabled(!level.isUserSelectablePhase2)
                        }
                    } label: {
                        Label(
                            "Autonomy: \(viewModel.settingsStore.settings.autonomyLevel.displayName)",
                            systemImage: "slider.horizontal.3"
                        )
                    }
                    .help("Autonomy level controls how often the agent asks before doing things.")

                    Divider()

                    // Multitask Mode (Phase B of the multi-session feature).
                    // When ON the chat body swaps the conversation timeline
                    // for a grid of session cards — one card per parallel
                    // `MultiSession`. Composer sends route through
                    // `multiSessionManager.sendMessage(...)` (see
                    // `ChatViewModel.send()`). The toggle is bidirectionally
                    // bound to `BiscuitsSettings.multiSessionModeEnabled`
                    // via the manager itself, which sinks `$isEnabled` back
                    // into the settings store on every change.
                    Toggle(isOn: multitaskModeBinding) {
                        Label("Multitask Mode", systemImage: "rectangle.grid.2x2")
                    }
                    .help(multiSessionManager.isEnabled
                          ? "Multitask Mode ON — composer messages spawn parallel sessions in a grid. Sessions share a progress.md."
                          : "Multitask Mode OFF — turn on to run multiple parallel agent sessions side by side.")
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.subheadline)
                        .foregroundColor(
                            (vmState.planMode || vmState.draftMode)
                                ? DesignSystem.accent
                                : DesignSystem.muted
                        )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Add files · Auto Mode · Deep Mode · Plan Mode · Draft Mode · Thinking Mode · Multitask Mode")

                // Fast Mode launcher.
                //
                // Tapping with empty input drops "/fast " into the input
                // field so the user can type the task. Tapping with text
                // already in the input dispatches via `startFastMode` and
                // clears the input. The button is disabled when Fast Mode
                // is off in settings; the active state (filled, gold) is
                // shown while a run is in flight.
                fastModeLaunchButton

                // Agent picker button
                Button(action: { showAgentPicker = true }) {
                    Image(systemName: collaborationManager.activeAgent != nil ? "person.2.fill" : "person.2")
                        .font(.subheadline)
                        .foregroundColor(
                            collaborationManager.activeAgent != nil
                                ? DesignSystem.accent
                                : DesignSystem.muted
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
                .sheet(isPresented: $showAgentAutoFirstUseSheet) {
                    AgentAutoFirstUseSheet(
                        isPresented: $showAgentAutoFirstUseSheet,
                        onConfirm: {
                            viewModel.settingsStore.settings.hasAcknowledgedAgentAuto = true
                            viewModel.settingsStore.settings.autonomyLevel = .agentAuto
                        }
                    )
                }

                // Active-model chip. Surfaces the model the user has
                // configured (e.g. "claude-opus-4-7") so it's always visible
                // on the compose surface — same pattern Claude.ai uses.
                // Tap to open Settings → Provider where the actual selection
                // happens.
                Menu {
                    Text(viewModel.settingsStore.settings.modelProvider.title)
                        .font(.caption)
                    Divider()
                    Button("Open Settings…") {
                        NotificationCenter.default.post(name: .init("OpenSettings"), object: nil)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(activeModelDisplayName)
                            .font(DesignSystem.sans(12, weight: .medium))
                            .foregroundColor(DesignSystem.muted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundColor(DesignSystem.muted)
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Active model — change in Settings → Provider")

                // Autonomy chip moved out of the input row — it now lives
                // above the input alongside the active-agent badge so this
                // HStack stays focused on the typing / sending controls.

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

                // Multiline TextField — the slash menu is rendered as an .overlay
                // below so it floats above without inflating the row's
                // layout height. Earlier revisions used a ZStack with the
                // menu as a sibling: when the menu appeared its
                // `.padding(.bottom, 54)` plus its own height made the
                // ZStack ~400pt tall, which pushed the entire input row
                // up the screen. Overlays don't participate in parent
                // layout, so the row stays put and only the menu floats.
                //
                // Layout note: `maxWidth: .infinity, minHeight: 38` plus
                // `.layoutPriority(1)` (applied below) ensure the field
                // wins the horizontal space race against the row's many
                // fixed-size chips/buttons. Without this the field would
                // collapse to ~0pt on narrow windows and clicks would
                // land on nothing.
                // Vertical-axis TextField so long drafts wrap to new lines
                // and the bar grows up to 8 visual lines before scrolling
                // internally (matches Claude.ai / Codex composer UX). On
                // macOS Return submits via .onSubmit; Shift+Return inserts a
                // newline. Single-line drafts still render at minHeight 38pt.
                // alignment: .topLeading keeps multi-line text flowing from
                // the top-left; the previous .center alignment combined with
                // .fixedSize was causing the bar to collapse to one visual
                // row even when the text wrapped internally.
                TextField("Type / for commands  ·  Message \(viewModel.assistantName)…",
                          text: $viewModel.inputText,
                          axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(DesignSystem.sans(14))
                    .foregroundColor(DesignSystem.ink)
                    .lineLimit(1...8)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .topLeading)
                    .background(DesignSystem.paper.opacity(0.8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(DesignSystem.hairline.opacity(0.34), lineWidth: 0.7)
                    )
                    .cornerRadius(10)
                    .contentShape(Rectangle())
                    .onSubmit {
                        if canSendOrHasAttachments {
                            showSlashMenu = false
                            showMentionMenu = false
                            sendMessageWithAttachments()
                        }
                    }
                    .onChange(of: viewModel.inputText) { newValue in
                        // Show when the user starts with "/"; hide as
                        // soon as they delete it or start non-slash text.
                        let trimmed = newValue.trimmingCharacters(in: .whitespaces)
                        showSlashMenu = trimmed.hasPrefix("/")
                        updateMentionMenu(for: newValue, slashMenuVisible: showSlashMenu)

                        // Plan-mode suggestion: arm whenever the
                        // word "plan" appears in the draft and Plan
                        // Mode is currently OFF. Drop both the
                        // bubble and the sticky-dismiss flag when
                        // the input clears so the next draft starts
                        // fresh.
                        if trimmed.isEmpty {
                            showPlanSuggestion = false
                            planSuggestionDismissed = false
                        } else if !planSuggestionDismissed && !vmState.planMode
                                    && !showMentionMenu
                                    && Self.containsPlanKeyword(in: newValue) {
                            showPlanSuggestion = true
                        } else {
                            showPlanSuggestion = false
                        }
                    }
                    .frame(minWidth: 120, maxWidth: .infinity)
                    .layoutPriority(1)
                    .animation(.easeInOut(duration: 0.15), value: showSlashMenu)
                    .animation(.easeInOut(duration: 0.15), value: showPlanSuggestion)
                    // The slash menu + plan suggestion overlays used to live
                    // here on the TextField, but the outer chat-bar
                    // container's `.clipShape(RoundedRectangle…)` clipped
                    // them away (they're anchored above the TextField's top
                    // edge, which is outside the clip rectangle). The
                    // overlays now sit AFTER the outer `.clipShape` (see
                    // below) so they float freely above the chat bar.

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
                    Button(action: { sendMessageWithAttachments() }) {
                        GoldenCircleView(state: .idle, size: 28)
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSendOrHasAttachments)
                    .opacity(canSendOrHasAttachments ? 1.0 : 0.4)
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
            .padding(10)
            .background(DesignSystem.raised)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(DesignSystem.hairline.opacity(0.45), lineWidth: 0.8)
            )
            // Slash menu — attached AFTER `.clipShape` so the menu is drawn
            // OUTSIDE the rounded-rectangle clipping region. Earlier the
            // overlay sat on the inner TextField and the chat-bar's
            // `.clipShape` clipped it, making the menu look "hidden under the
            // chat bar". `.alignmentGuide(.top) { d in d[.bottom] + 8 }`
            // re-anchors the menu's `.top` alignment guide to "menu height +
            // 8pt", so when the overlay aligns `.topLeading` with the chat
            // bar's `.topLeading`, the menu ends up positioned 8pt above the
            // bar's top edge. Renders at intrinsic content height via
            // `.fixedSize(vertical: true)`.
            .overlay(alignment: .topLeading) {
                if showSlashMenu {
                    AgentOSSlashMenu(
                        query: $viewModel.inputText,
                        isShowing: $showSlashMenu
                    ) { cmd in
                        viewModel.inputText = cmd.prompt
                        showSlashMenu = false
                        let needsMoreInput = cmd.prompt.last?.isWhitespace == true
                        if !needsMoreInput {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                                if canSendOrHasAttachments {
                                    sendMessageWithAttachments()
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 460, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .alignmentGuide(.top) { d in d[.bottom] + 8 }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .zIndex(10)
                    .allowsHitTesting(true)
                }
            }
            // @ reference menu — same outside-clipShape mounting as the slash
            // menu so it floats above the composer instead of inflating it.
            .overlay(alignment: .topLeading) {
                if showMentionMenu && !showSlashMenu {
                    AgentOSMentionMenu(
                        query: mentionQuery,
                        suggestions: mentionSuggestions,
                        isShowing: $showMentionMenu,
                        onSelect: selectMention
                    )
                    .frame(maxWidth: 520, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .alignmentGuide(.top) { d in d[.bottom] + 8 }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .zIndex(10)
                    .allowsHitTesting(true)
                }
            }
            // Plan-mode suggestion bubble — same outside-clipShape pattern.
            // Anchored to `.top` (horizontally centred) and lifted using the
            // same alignmentGuide trick so its bottom sits 8pt above the
            // chat bar regardless of the bubble's own height.
            .overlay(alignment: .top) {
                if showPlanSuggestion && !showSlashMenu && !showMentionMenu {
                    PlanModeSuggestionBubble(
                        onUsePlanMode: {
                            vmState.enablePlanMode()
                            showPlanSuggestion = false
                            planSuggestionDismissed = true
                        },
                        onDismiss: {
                            showPlanSuggestion = false
                            planSuggestionDismissed = true
                        }
                    )
                    .fixedSize()
                    .alignmentGuide(.top) { d in d[.bottom] + 8 }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .zIndex(11)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: showSlashMenu)
            .animation(.easeInOut(duration: 0.15), value: showMentionMenu)
            .animation(.easeInOut(duration: 0.15), value: showPlanSuggestion)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .background(
            DesignSystem.paper
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(DesignSystem.hairline.opacity(0.35))
                        .frame(height: 1)
                }
        )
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
                        .font(DesignSystem.sans(12))
                        .foregroundColor(DesignSystem.muted)
                } else {
                    Text("Preparing speech model…")
                        .font(DesignSystem.sans(12))
                        .foregroundColor(DesignSystem.muted)
                }
                Spacer()
                Button("Cancel") { viewModel.speechService.cancelLoad() }
                    .buttonStyle(.plain)
                    .font(DesignSystem.sans(12, weight: .medium))
                    .foregroundColor(DesignSystem.accent)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(DesignSystem.ivory.opacity(0.7))
            .cornerRadius(8)
            .padding(.horizontal, 16)
            .transition(.opacity)
        case .error(let msg):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.red)
                    .font(.caption)
                Text(msg)
                    .font(DesignSystem.sans(12))
                    .foregroundColor(DesignSystem.ink)
                    .lineLimit(2)
                Spacer()
                Button("Dismiss") { viewModel.speechService.dismissError() }
                    .buttonStyle(.plain)
                    .font(DesignSystem.sans(12, weight: .medium))
                    .foregroundColor(DesignSystem.accent)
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

    // MARK: - Active Model Display

    /// Active-model display string for the input-bar chip. Prefers the
    /// user's customized `modelName` (e.g. "claude-opus-4-7"), falling
    /// back to the provider's default model id, then the provider title,
    /// then a generic "Model".
    private var activeModelDisplayName: String {
        let resolved = viewModel.settingsStore.settings.resolvedModelName
        if !resolved.trimmedBiscuitsValue.isEmpty {
            return resolved
        }
        let providerTitle = viewModel.settingsStore.settings.modelProvider.title
        if !providerTitle.trimmedBiscuitsValue.isEmpty {
            return providerTitle
        }
        return "Model"
    }

    // MARK: - Fast Mode Launch Button
    //
    // Wrapped in a separate view so the button can hold its own
    // `@ObservedObject var runner` and repaint when `activeRun` flips
    // between nil and non-nil. ChatView holds the runner via a weak ref
    // on `viewModel.fastModeRunner` and can't `@ObservedObject` it
    // directly. The wrapper takes the runner by reference (or nil if
    // Fast Mode hasn't been wired yet) and renders an appropriately
    // disabled / active state.
    @ViewBuilder
    private var fastModeLaunchButton: some View {
        FastModeLaunchButton(
            runner: viewModel.fastModeRunner,
            settingsStore: viewModel.settingsStore,
            inputText: $viewModel.inputText,
            onStartFromInput: { taskText in
                // Dispatch via the same code path as the slash command.
                viewModel.inputText = ""
                viewModel.startFastMode(task: taskText)
            }
        )
    }

    // MARK: - Add Files (`+` menu → "Add Files…")
    //
    // Presents an NSOpenPanel for picking one or more files, then copies
    // each selected file into `<workspace>/Files/`. The agent's `files_*`
    // tool family resolves user paths relative to the workspace root, so
    // the imported files are immediately readable via `files_read`,
    // `files_search`, etc. without any further wiring.
    //
    // MARK: - Per-Message Attachments
    //
    // Files staged here are NOT immediately copied into the workspace.
    // They sit in `stagedAttachments` until the user hits Send. On send,
    // each file is copied into `<workspace>/Files/Chat/<convID>/` (with
    // collision-safe rename) and a small note is prepended to the user's
    // message text listing the workspace-relative paths so the agent
    // picks them up via `files_read` / `files_search` automatically.
    //
    // This is distinct from "Add Files to Workspace…" (which dumps
    // straight into `<workspace>/Files/` and lives across all chats):
    // attachments here are scoped per-conversation and only surface in
    // the message they were sent with.

    /// Combined send-gate. The native `viewModel.canSend` requires
    /// non-empty text, but the attachment flow treats "files staged with
    /// no text" as a valid send (we synthesise a default prompt below),
    /// so the send button must light up in that case too.
    private var canSendOrHasAttachments: Bool {
        if viewModel.isProcessing { return false }
        if !viewModel.settingsStore.settings.isModelConfigured { return false }
        if viewModel.canSend { return true }
        return !stagedAttachments.isEmpty && workspaceFilesURL != nil
    }

    /// Inline chip row above the input bar — one chip per staged file,
    /// X-removable. Kept simple (no thumbnail decoding) on purpose: the
    /// the project guardrails anti-patterns section explicitly calls out heavy preview
    /// panes inside small clipped containers as a layout-stall landmine.
    @ViewBuilder
    private var stagedAttachmentChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(stagedAttachments.enumerated()), id: \.offset) { idx, url in
                    HStack(spacing: 6) {
                        Image(systemName: iconForAttachment(url))
                            .font(.system(size: 11))
                            .foregroundColor(DesignSystem.muted)
                        Text(url.lastPathComponent)
                            .font(DesignSystem.sans(12))
                            .foregroundColor(DesignSystem.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button {
                            removeStagedAttachment(at: idx)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(DesignSystem.muted)
                        }
                        .buttonStyle(.plain)
                        .help("Remove attachment")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(DesignSystem.raised)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(DesignSystem.hairline.opacity(0.45), lineWidth: 0.6)
                    )
                    .cornerRadius(6)
                    .frame(maxWidth: 220, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
    }

    private func iconForAttachment(_ url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp": return "photo"
        case "pdf": return "doc.richtext"
        case "mp3", "wav", "m4a", "aiff", "flac", "ogg": return "waveform"
        case "mp4", "mov", "avi", "mkv", "webm": return "video"
        case "zip", "tar", "gz", "7z": return "archivebox"
        case "csv", "tsv", "xlsx", "xls": return "tablecells"
        case "swift", "py", "js", "ts", "rs", "go", "java", "c", "cpp", "h", "hpp",
             "rb", "php", "sh", "json", "yaml", "yml", "xml", "toml": return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }

    private func removeStagedAttachment(at index: Int) {
        guard stagedAttachments.indices.contains(index) else { return }
        stagedAttachments.remove(at: index)
    }

    /// Per-file drop / pick limit. Files larger than this are rejected
    /// with a log line; we don't currently surface a UI toast (future
    /// polish). 100 MB is generous enough for typical text/PDF/image
    /// attachments while still capping the worst-case copy cost.
    private static let maxAttachmentBytes: Int64 = 100 * 1024 * 1024

    /// "+" → "Attach to Message…" handler. Shows NSOpenPanel and stages
    /// the picked URLs; the actual copy happens in
    /// `sendMessageWithAttachments` so we never copy bytes the user
    /// later removes via the X chip.
    private func pickFilesToAttachToMessage() {
        guard workspaceFilesURL != nil else {
            BiscuitsLog.vm.warning("Attach to Message invoked without an adopted workspace — ignoring.")
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.canCreateDirectories = false
        panel.message = "Pick files to attach to your next message. The agent will be able to read them via files_read."
        panel.prompt = "Attach"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            stageAttachment(url: url)
        }
    }

    /// Drop-handler entry point. Returns true to accept the drop. We
    /// extract the .fileURL representation off each provider; anything
    /// else (stickies text, in-app drag) is ignored. Never blocks the
    /// caller — provider extraction can hop threads, so we marshal the
    /// staging back to MainActor.
    private func handleAttachmentDrop(providers: [NSItemProvider]) -> Bool {
        guard workspaceFilesURL != nil else { return false }
        var accepted = false
        for provider in providers {
            guard provider.canLoadObject(ofClass: URL.self) else { continue }
            accepted = true
            _ = provider.loadObject(ofClass: URL.self) { object, _ in
                guard let url = object else { return }
                DispatchQueue.main.async {
                    stageAttachment(url: url)
                }
            }
        }
        return accepted
    }

    private func stageAttachment(url: URL) {
        // Reject directories — too easy to drag in a 5 GB folder by
        // accident. Files-only mirrors the NSOpenPanel config.
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
            if isDir.boolValue {
                BiscuitsLog.vm.warning("Attach: rejected directory \(url.lastPathComponent, privacy: .public)")
                return
            }
        }
        // Size cap.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > Self.maxAttachmentBytes {
            BiscuitsLog.vm.warning("Attach: rejected oversize file \(url.lastPathComponent, privacy: .public) (\(size.int64Value) bytes)")
            return
        }
        // De-dupe by absolute path.
        if stagedAttachments.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) {
            return
        }
        stagedAttachments.append(url)
    }

    private func updateMentionMenu(for text: String, slashMenuVisible: Bool) {
        guard !slashMenuVisible, let trigger = ComposerReferenceTrigger.activeQuery(in: text) else {
            showMentionMenu = false
            mentionQuery = ""
            mentionSuggestions = []
            mentionSearchTask?.cancel()
            mentionSearchTask = nil
            pruneComposerMentions(against: text)
            return
        }

        let query = trigger.query
        mentionQuery = query
        showMentionMenu = true
        showPlanSuggestion = false
        mentionSearchTask?.cancel()

        let indexer = codebaseIndexer
        let lsp = languageServer
        let workspace = workspaceHandle
        mentionSearchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let suggestions = await ComposerReferenceSearch.suggestions(
                query: query,
                codebaseIndexer: indexer,
                languageServer: lsp,
                workspace: workspace
            )
            guard !Task.isCancelled else { return }
            let stillActive = ComposerReferenceTrigger.activeQuery(in: viewModel.inputText)?.query == query
            guard stillActive else { return }
            mentionSuggestions = suggestions
            showMentionMenu = true
        }

        pruneComposerMentions(against: text)
    }

    private func selectMention(_ suggestion: ComposerReferenceSuggestion) {
        viewModel.inputText = ComposerReferenceTrigger.replaceActiveQuery(
            in: viewModel.inputText,
            with: suggestion.referenceText
        )
        composerMentions.removeAll { $0.suggestion.id == suggestion.id }
        composerMentions.append(ComposerReferenceMention(suggestion: suggestion))
        showMentionMenu = false
        mentionSuggestions = []
        mentionQuery = ""
    }

    private func pruneComposerMentions(against text: String) {
        composerMentions.removeAll { mention in
            !text.contains(mention.suggestion.referenceText)
        }
    }

    private func sendPreparedComposerText() {
        showSlashMenu = false
        showMentionMenu = false
        mentionSearchTask?.cancel()
        mentionSearchTask = nil
        pruneComposerMentions(against: viewModel.inputText)
        viewModel.inputText = ComposerReferencePromptBuilder.prependReferences(
            to: viewModel.inputText,
            mentions: composerMentions
        )
        composerMentions.removeAll()
        viewModel.send()
    }

    /// Wrapper around `viewModel.send()` that copies any staged
    /// attachments into `<workspace>/Files/Chat/<convID>/` and prepends
    /// a small "I've attached…" note to the input text so the agent
    /// surfaces them on the next turn via `files_read`.
    ///
    /// If text is empty but attachments exist, we synthesise a sensible
    /// default ("Take a look at the attached file(s).") so
    /// `viewModel.send()`'s empty-guard doesn't drop the send.
    private func sendMessageWithAttachments() {
        // Hide the plan-mode suggestion bubble on send and reset the
        // sticky-dismiss flag so the next draft re-arms cleanly.
        showPlanSuggestion = false
        planSuggestionDismissed = false

        // No attachments — straight pass-through, fast path. Most sends
        // hit this branch.
        if stagedAttachments.isEmpty {
            sendPreparedComposerText()
            return
        }
        guard let filesRoot = workspaceFilesURL else {
            BiscuitsLog.vm.warning("sendMessageWithAttachments: no workspace; ignoring \(stagedAttachments.count) staged file(s)")
            sendPreparedComposerText()
            return
        }
        // If we don't have a conversation yet, the view-model's send()
        // will create one; we use a stable placeholder ID derived from
        // the active conversation if any, otherwise UUID. The placeholder
        // UUID is fine because the agent only reads via the workspace path
        // note we prepend below — it never has to match the conversation
        // ID for any other purpose.
        let convID = viewModel.activeConversation?.id.uuidString ?? UUID().uuidString
        let chatDir = filesRoot.appendingPathComponent("Chat").appendingPathComponent(convID)
        let workspaceRoot = workspaceRootURL(forFilesDirectory: filesRoot)
        var copiedRelPaths: [String] = []
        for src in stagedAttachments {
            let dest = uniqueImportDestination(in: chatDir, fileName: src.lastPathComponent)
            do {
                try WorkspaceSafeWriter.copyFile(
                    from: src,
                    to: dest,
                    workspaceRoot: workspaceRoot,
                    permissions: sourceImportPermissions(for: src)
                )
                let rel = "/Files/Chat/\(convID)/\(dest.lastPathComponent)"
                copiedRelPaths.append(rel)
            } catch {
                BiscuitsLog.vm.error("sendMessageWithAttachments: copy failed \(src.lastPathComponent, privacy: .public) → \(dest.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        // Build the note. Use a fenced block so the prepend is visually
        // separable from the user's own prose in the chat bubble.
        if !copiedRelPaths.isEmpty {
            var note = "[Attached file(s) — readable via files_read]\n"
            for p in copiedRelPaths { note += "- \(p)\n" }
            let userText = viewModel.inputText.trimmedBiscuitsValue
            if userText.isEmpty {
                viewModel.inputText = note + "\nTake a look at the attached file(s)."
            } else {
                viewModel.inputText = note + "\n" + userText
            }
        }
        // Clear staged BEFORE send so a synchronous early-return inside
        // viewModel.send() (e.g. an inFlight guard) doesn't leave the
        // chips visible while the input has already been mutated.
        stagedAttachments.removeAll()
        sendPreparedComposerText()
    }

    private func importFilesIntoWorkspace() {
        guard let dest = workspaceFilesURL else {
            BiscuitsLog.vm.warning("Add Files invoked without an adopted workspace — ignoring.")
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.canCreateDirectories = false
        panel.message = "Pick files to add to your workspace's Files/ folder. The agent will be able to read and modify them via files_* tools."
        panel.prompt = "Add to Workspace"
        guard panel.runModal() == .OK else { return }

        let workspaceRoot = workspaceRootURL(forFilesDirectory: dest)
        var imported = 0
        for src in panel.urls {
            let target = uniqueImportDestination(
                in: dest,
                fileName: src.lastPathComponent
            )
            do {
                try WorkspaceSafeWriter.copyFile(
                    from: src,
                    to: target,
                    workspaceRoot: workspaceRoot,
                    permissions: sourceImportPermissions(for: src)
                )
                imported += 1
            } catch {
                BiscuitsLog.vm.error("Add Files: failed to copy \(src.lastPathComponent, privacy: .public) → \(target.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        BiscuitsLog.vm.info("Add Files: imported \(imported)/\(panel.urls.count) file(s) into \(dest.path, privacy: .public)")
    }

    /// `WorkspaceHandle.filesURL` now points at `<root>/.biscuits/files`,
    /// while older preview/settings surfaces may still hand us `<root>/Files`.
    /// Derive the adopted workspace root from either shape before calling
    /// the safe writer.
    private func workspaceRootURL(forFilesDirectory filesURL: URL) -> URL {
        let files = filesURL.standardizedFileURL
        let parent = files.deletingLastPathComponent()
        if files.lastPathComponent.lowercased() == "files",
           parent.lastPathComponent == ".biscuits" {
            return parent.deletingLastPathComponent()
        }
        return parent
    }

    private func sourceImportPermissions(for source: URL) -> mode_t {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: source.path),
           let permissions = attrs[.posixPermissions] as? NSNumber {
            return mode_t(permissions.uint16Value) & 0o777
        }
        return 0o666
    }

    /// Build a unique destination URL inside `dir` for `fileName`. If a file
    /// with the same name exists, append `(1)`, `(2)`, … to the stem until
    /// a free name is found. Caps at 999 to keep the loop bounded — past
    /// that we just return the last candidate and let the copy fail with a
    /// logged error rather than spin indefinitely.
    private func uniqueImportDestination(in dir: URL, fileName: String) -> URL {
        let base = dir.appendingPathComponent(fileName)
        let fm = FileManager.default
        if !fm.fileExists(atPath: base.path) { return base }
        let stem = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        for idx in 1...999 {
            let newName: String
            if ext.isEmpty {
                newName = "\(stem) (\(idx))"
            } else {
                newName = "\(stem) (\(idx)).\(ext)"
            }
            let candidate = dir.appendingPathComponent(newName)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return base // last-resort; copy will fail and log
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
        case .transcribing: return DesignSystem.accent
        case .loading: return DesignSystem.muted
        case .error: return .red.opacity(0.6)
        default: return DesignSystem.muted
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

    private var deepModeHelpText: String {
        if viewModel.isAutonomousMode {
            return "Auto Mode is on — Deep Mode is enabled automatically (up to \(AssistantService.deepLoopCap) tool steps per turn)."
        }
        if viewModel.isDeepMode {
            return "Deep Mode ON — up to \(AssistantService.deepLoopCap) tool steps per turn (higher cost ceiling). Default is \(AssistantService.standardLoopCap)."
        }
        return "Deep Mode OFF — capped at \(AssistantService.standardLoopCap) tool steps per turn. Turn on for tasks that genuinely chain many tool calls."
    }

    /// Small chip that appears above the input bar when Deep Mode or Auto
    /// Mode is on. Tells the user the next reply will lead with a
    /// `Plan:` summary so they know what to expect. Down-arrow points at
    /// the message area where the plan will materialize.
    private var planFirstIndicatorChip: some View {
        let label: String
        if viewModel.isAutonomousMode {
            label = "Auto Mode · plan-first"
        } else {
            label = "Deep Mode · plan-first"
        }
        return HStack(spacing: 6) {
            Image(systemName: "arrow.down.to.line.compact")
                .font(.caption)
            Text(label)
                .font(DesignSystem.mono(11))
            Spacer()
        }
        .foregroundColor(DesignSystem.accent)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }

    /// True iff `text` ends with the standalone word "plan" (case-
    /// insensitive) or one of its derivative forms (`plans`, `planning`,
    /// `planned`). The bubble is intended for "the user is about to ask
    /// for a plan" — over-firing on conversational use of the word
    /// ("What's the plan?", "Tell me your plan.") was a UX papercut, so
    /// we restrict the match to the trailing word of the draft. Substring
    /// matches like "explain" / "planet" / "implant" / "airplane" /
    /// "blueprint" are still excluded via word-boundary checks.
    static func containsPlanKeyword(in text: String) -> Bool {
        // BUG FIX: previously this scanned the entire string and matched
        // anywhere a standalone "plan(s|ning|ned)" appeared. That
        // matched conversational uses like "What's the plan?". Tighten
        // to only fire when the matched word is the LAST word of the
        // (trimmed) draft.
        let lowered = text.lowercased()
        // Trim trailing whitespace/newlines so the user can still type
        // "make a plan " (with trailing space) and trigger the bubble.
        var scalars = Array(lowered.unicodeScalars)
        while let last = scalars.last, isWhitespace(last) {
            scalars.removeLast()
        }
        let count = scalars.count
        guard count >= 4 else { return false }
        let target: [Unicode.Scalar] = ["p", "l", "a", "n"]
        // Trailing-word suffix forms the standalone word can take.
        let allowedSuffixes: [[Unicode.Scalar]] = [
            [],                              // plan
            ["s"],                           // plans
            ["n", "i", "n", "g"],            // planning
            ["n", "e", "d"]                  // planned
        ]
        for suffix in allowedSuffixes {
            let wordLen = 4 + suffix.count
            guard count >= wordLen else { continue }
            let start = count - wordLen
            // Right boundary is "end of trimmed text" by construction.
            // Left boundary must be start-of-string or non-letter.
            let leftOK = (start == 0) || !isLetter(scalars[start - 1])
            guard leftOK else { continue }
            // Verify the prefix is exactly "plan".
            guard scalars[start] == target[0],
                  scalars[start + 1] == target[1],
                  scalars[start + 2] == target[2],
                  scalars[start + 3] == target[3] else { continue }
            // Verify the suffix matches.
            var suffixMatches = true
            for s in 0..<suffix.count {
                if scalars[start + 4 + s] != suffix[s] {
                    suffixMatches = false
                    break
                }
            }
            if suffixMatches { return true }
        }
        return false
    }

    /// True iff `scalar` is whitespace (used to trim the trailing portion
    /// of a draft before matching the plan keyword at the end).
    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    /// True iff `scalar` is an ASCII letter or a Unicode letter scalar.
    /// Used by `containsPlanKeyword` to enforce word boundaries.
    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        // Fast path for ASCII a-z (already lowercased upstream).
        if scalar.value >= 0x61 && scalar.value <= 0x7A { return true }
        return CharacterSet.letters.contains(scalar)
    }

    /// Toggle binding for Shadow Mode that routes through `VMState`'s
    /// `enable/disablePlanMode()` lifecycle (so the shadow plan capture
    /// + replay banner state stays consistent) instead of poking
    /// `planMode` directly.
    private var planModeBinding: Binding<Bool> {
        Binding(
            get: { vmState.planMode },
            set: { newValue in
                if newValue {
                    vmState.enablePlanMode()
                } else {
                    vmState.disablePlanMode()
                }
            }
        )
    }

    /// Toggle binding for Draft Mode. Routes through
    /// `ChatViewModel.setDraftMode(_:)` so the mutual-exclusion with Plan
    /// Mode (enforced in `VMState.setDraftMode`) AND the persistence into
    /// `BiscuitsSettings.draftModeEnabled` both happen in one place. The
    /// `get` reads `vmState.draftMode` directly because the view model
    /// doesn't mirror it.
    private var draftModeBinding: Binding<Bool> {
        Binding(
            get: { vmState.draftMode },
            set: { newValue in viewModel.setDraftMode(newValue) }
        )
    }

    /// Toggle binding for Thinking Mode (chat bar's `+` menu). Reads + writes
    /// `BiscuitsSettings.thinkingModeEnabled` so the choice persists across
    /// launches. Visibility is gated separately by `supportsThinkingMode`
    /// at the call site — this binding doesn't validate provider support
    /// because the toggle isn't shown when unsupported.
    private var thinkingModeBinding: Binding<Bool> {
        Binding(
            get: { viewModel.settingsStore.settings.thinkingModeEnabled },
            set: { viewModel.settingsStore.settings.thinkingModeEnabled = $0 }
        )
    }

    /// Toggle binding for Multitask Mode (chat bar's `+` menu, Phase B).
    /// Reads / writes `MultiSessionManager.isEnabled` directly — the manager
    /// owns the bidirectional sync into `BiscuitsSettings.multiSessionModeEnabled`
    /// via the Combine sink installed in its initializer (see Fix #1 in the
    /// Phase B implementation). We do NOT poke the settings store directly
    /// here because that would race the manager's sink and could flicker
    /// the toggle while the sink catches up. Routing all writes through the
    /// manager keeps a single source of truth for the on/off transition.
    private var multitaskModeBinding: Binding<Bool> {
        Binding(
            get: { multiSessionManager.isEnabled },
            set: { multiSessionManager.isEnabled = $0 }
        )
    }

    // MARK: - Helpers

    private func scrollToBottom() {
        // BUG FIX (white-page during streaming): during streaming, skip the
        // `withAnimation` wrapper entirely and jump-cut to the bottom. The
        // old code wrapped EVERY per-token scroll in
        // `withAnimation(.easeOut(duration: 0.15))` — with the per-chunk
        // onChange trigger on `outputChunksSoFar`, that meant SwiftUI was
        // starting a new interruptible scroll animation every ~50ms while
        // the LazyVStack content was also growing per-token. The combined
        // animation + text-layout load starved the layout pipeline and
        // rendered the detail pane blank.
        //
        // Jump-cut scrolling is perfectly natural when the content itself
        // is changing every ~50ms — the user's eye can't tell the
        // difference from a 150ms animated scroll, and we save the main
        // thread from the cost of interrupting/restarting animations.
        //
        // Additionally, coalesce the scroll requests to the throttle set
        // up in the `onChange` handler below (one scroll per N chunks, not
        // per token).
        let isStreaming = viewModel.isProcessing && viewModel.streamingMetrics != nil
        if isStreaming {
            // No animation wrapper — jump-cut to the streaming anchor.
            scrollProxy?.scrollTo("streaming-metrics", anchor: .bottom)
            return
        }

        // Not streaming: animated scroll to the last committed message.
        withAnimation(.easeOut(duration: 0.15)) {
            if let last = viewModel.currentMessages.last {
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
    /// BUG FIX (white-page during streaming): only the active (last)
    /// assistant row drives a live `GoldenCircleView` animation. Every
    /// assistant row used to spin up its own 60 FPS `TimelineView` Canvas
    /// — a long conversation with 10 assistant messages meant 10 concurrent
    /// animated canvases redrawing on top of the per-token text layout
    /// measurement. That combination was enough to starve the layout
    /// pipeline and blank the detail pane. Historical rows now render a
    /// cheap static circle.
    var isActive: Bool = false
    /// When true, individual tool-call chips and `.tool`-role result rows are
    /// suppressed from the chat — used while shadow mode is on so the
    /// `ShadowPlanCardView` replaces the per-call noise. The shadow plan card
    /// still surfaces what tools fire (per phase, behind its expand button),
    /// so no information is lost.
    var hideToolDetails: Bool = false
    /// Invoked when the user clicks the per-message "Trace" button. Optional
    /// so chat surfaces without an event store (e.g. preview) still compile.
    var onShowTrace: ((AssistantMessage) -> Void)?
    /// Invoked when the user clicks the per-message "Branch here" button.
    /// ChatView wires this to `ChatViewModel.branchConversation(at:)`. Nil =
    /// no button is rendered.
    var onBranch: ((UUID) -> Void)? = nil
    /// Invoked when the user clicks the per-message "Regenerate" button on
    /// an assistant message. ChatView wires this to
    /// `ChatViewModel.regenerate(from:)`. Nil = button hidden.
    var onRegenerate: ((UUID) -> Void)? = nil
    /// Invoked when the user clicks the per-message "Edit" button on a user
    /// message. ChatView wires this to `ChatViewModel.editPrompt(from:)`.
    /// Nil = button hidden.
    var onEditPrompt: ((UUID) -> Void)? = nil

    @State private var toolResultsExpanded = false
    @State private var isHovering = false

    var body: some View {
        Group {
            if message.role == .user {
                userRow
            } else if message.role == .assistant {
                assistantRow
            } else if message.role == .tool {
                // Suppress tool-result rows entirely when the shadow plan
                // card is in charge of presenting progress.
                if hideToolDetails {
                    EmptyView()
                } else {
                    toolRow
                }
            } else {
                EmptyView()
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .animation(.easeInOut(duration: 0.12), value: isHovering)
    }

    private var userActions: [MessageActionBar.Action] {
        var a: [MessageActionBar.Action] = []
        if onEditPrompt != nil { a.append(.edit) }
        a.append(.copy)
        return a
    }

    private var assistantActions: [MessageActionBar.Action] {
        var a: [MessageActionBar.Action] = [.copy]
        if onShowTrace != nil, message.hasToolCalls { a.append(.trace) }
        if onBranch != nil { a.append(.branch) }
        if onRegenerate != nil { a.append(.regenerate) }
        return a
    }

    private func handleAction(_ action: MessageActionBar.Action) {
        switch action {
        case .copy: copyToClipboard(message.text)
        case .branch: onBranch?(message.id)
        case .regenerate: onRegenerate?(message.id)
        case .edit: onEditPrompt?(message.id)
        case .trace: onShowTrace?(message)
        }
    }

    // MARK: User Message

    private var userRow: some View {
        // BUG FIX (the project guardrails UI anti-pattern #5): user can paste very large
        // content (file contents, logs). Cap the rendered preview at 64 KB;
        // the Copy Message menu still yields the full original text.
        let userTextCap = 65_536
        let renderedText: String = message.text.count <= userTextCap
            ? message.text
            : String(message.text.prefix(userTextCap)) + "\n\n[Preview truncated — \(message.text.count) chars total. Use Copy Message for full content.]"
        return HStack {
            Spacer(minLength: 60)
            VStack(alignment: .trailing, spacing: 4) {
                Text(renderedText)
                    .font(DesignSystem.sans(14))
                    .foregroundColor(DesignSystem.primaryText)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(DesignSystem.userBubble)
                    .clipShape(UserBubbleShape())
                    .textSelection(.enabled)
                    .contextMenu {
                        Button(action: { copyToClipboard(message.text) }) {
                            Label("Copy Message", systemImage: "doc.on.doc")
                        }
                    }
                MessageActionBar(actions: userActions) { act in
                    handleAction(act)
                }
                .padding(.trailing, 4)
                .opacity(isHovering ? 1 : 0)
                .allowsHitTesting(isHovering)
            }
        }
    }

    // MARK: Assistant Message

    private var assistantRow: some View {
        HStack(alignment: .top, spacing: 10) {
            // BUG FIX (white-page during streaming): only the active (last)
            // assistant row renders the live TimelineView-driven
            // `GoldenCircleView`. Historical rows render a cheap static
            // replica so we don't spin N concurrent 60 FPS canvases on a
            // long conversation (each of which also invalidates on every
            // streaming chunk via the global `agentStatus` dependency).
            if isActive {
                GoldenCircleView(
                    state: AgentAnimationState.from(agentStatus),
                    size: 24
                )
                .frame(width: 28, height: 28)
            } else {
                StaticGoldenCircle(size: 24)
                    .frame(width: 28, height: 28)
            }

            VStack(alignment: .leading, spacing: 6) {
                // Per-message header with the Trace button. Hidden when the
                // message has no tool calls (nothing meaningful to trace) or
                // when no callback is wired (chat without agent infra).
                if onShowTrace != nil, let calls = message.toolCalls, !calls.isEmpty {
                    HStack(spacing: 6) {
                        Text(assistantName)
                            .font(DesignSystem.mono(11))
                            .tracking(0.7)
                            .foregroundColor(DesignSystem.muted)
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
                            .foregroundColor(DesignSystem.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(DesignSystem.accent.opacity(0.10))
                            )
                        }
                        .buttonStyle(.plain)
                        .help("Open OpenTelemetry-style trace for this turn")
                    }
                }

                if !message.text.isEmpty {
                    // BUG FIX (white-page regression): assistant responses
                    // that quote large tool outputs (e.g. "here is the
                    // file…" followed by the inlined file content) can push
                    // `message.text` to tens or hundreds of KB. A single
                    // `Text(message.text)` inside `.fixedSize(vertical:)`
                    // forces SwiftUI to measure the entire string via
                    // TextKit on every streaming delta — the layout pass
                    // stalls and the detail pane renders as blank white.
                    // Cap the rendered preview at 64 KB; the Copy Message
                    // menu still yields the full text.
                    let assistantTextCap = 65_536
                    let renderedText: String = message.text.count <= assistantTextCap
                        ? message.text
                        : String(message.text.prefix(assistantTextCap)) + "\n\n[Message preview truncated — \(message.text.count) chars total. Use Copy Message for full content.]"
                    Text(renderedText)
                        .font(DesignSystem.sans(15))
                        .foregroundColor(DesignSystem.ink)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        // BUG FIX (white-page during streaming): the previous
                        // `.animation(.linear(duration: 0.08), value: message.text.count)`
                        // queued a new implicit animation for every single
                        // streamed token. With SwiftUI's `.fixedSize(vertical:)`
                        // on an ever-growing `Text`, each animation also
                        // re-measured the full string. At ~40 tokens/sec the
                        // animation pipeline + TextKit measurement pile up
                        // faster than the main thread can drain, stalling
                        // layout and blanking the detail pane. Growth is
                        // inherently smooth — no explicit animation needed.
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

                // Tool calls (with handoff detection). Hidden while the
                // shadow plan card is active — the plan replaces them.
                // Handoff dividers are still drawn even in shadow mode
                // because they represent agent transitions, not tool noise.
                if let toolCalls = message.toolCalls, !toolCalls.isEmpty {
                    ForEach(toolCalls, id: \.id) { call in
                        if call.name == "collaboration_handoff",
                           let divider = HandoffDividerView.from(
                               toolCall: call,
                               catalog: agentCatalog,
                               currentAgentName: nil
                           ) {
                            divider
                        } else if !hideToolDetails {
                            toolCallBadge(call)
                        }
                    }
                }

                // Deliverable cards (detect file creation tool calls).
                // Suppressed in shadow mode — nothing was actually written.
                if !hideToolDetails, let toolCalls = message.toolCalls {
                    ForEach(deliverables(from: toolCalls), id: \.path) { deliverable in
                        DeliverableCard(name: deliverable.name, path: deliverable.path)
                    }
                }

                if !isActive {
                    MessageActionBar(actions: assistantActions) { act in
                        handleAction(act)
                    }
                    .padding(.top, 2)
                    .opacity(isHovering ? 1 : 0)
                    .allowsHitTesting(isHovering)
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
                    // BUG FIX (white-page regression): v1 used a Linux VM
                    // serial console whose transfer limit naturally capped
                    // tool result payloads at ~32 KB. v2's AgentOSFilesystem
                    // `readFile` has NO such cap — `files_read` returns the
                    // entire file content verbatim. A single `files_read` on
                    // a ~100 KB+ source file pushes the whole string through
                    // `Text(result.content)`; even inside a COLLAPSED
                    // DisclosureGroup, SwiftUI still measures its intrinsic
                    // size via TextKit and the layout pipeline stalls on
                    // large inputs — identical failure mode to the one
                    // documented in `PreviewLoader.markdownRenderByteLimit`
                    // ("hits hard limits well before the 1 MB text cap and
                    // causes the window to render as a blank white
                    // rectangle"). Cap the rendered preview at 32 KB; the
                    // Copy button still copies the full payload.
                    let previewCap = 32_768
                    let preview: String = {
                        if result.content.count <= previewCap { return result.content }
                        let head = result.content.prefix(previewCap)
                        return head + "\n\n[Preview truncated — \(result.content.count) chars total. Use Copy Tool Result for the full content.]"
                    }()
                    VStack(alignment: .leading, spacing: 4) {
                        DisclosureGroup(isExpanded: $toolResultsExpanded) {
                            Text(preview)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(DesignSystem.muted)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(DesignSystem.ivory.opacity(0.68))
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
                        // LSP diagnostics chips — render below the result
                        // when the IDE-write tools appended a diagnostics
                        // appendix. Primitives only; no Canvas / TimelineView.
                        if let chips = LSPDiagnosticChip.parse(from: result.content), !chips.isEmpty {
                            LSPDiagnosticsChipsView(chips: chips)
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
        .background(DesignSystem.accent.opacity(0.10))
        .foregroundColor(DesignSystem.accent)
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

// MARK: - StaticGoldenCircle
//
// BUG FIX (white-page during streaming): a non-animated replacement for
// `GoldenCircleView` used by historical (committed) assistant rows. The
// animated version wraps a `TimelineView(.animation(minimumInterval: 1/60))`
// around a Canvas — one per assistant row. A conversation with 10 assistant
// messages was driving 10 concurrent 60 FPS canvases, on top of the
// per-chunk text layout measurement during streaming. Collectively that was
// enough to starve the SwiftUI layout pipeline and blank the detail pane.
//
// This replica draws the same "golden core + soft glow" silhouette used by
// the idle animation, but as a single static pass. It uses no timeline
// feedback, so it's effectively free once measured.
private struct StaticGoldenCircle: View {
    var size: CGFloat
    var body: some View {
        ZStack {
            Circle()
                .fill(DesignSystem.accent.opacity(0.18))
                .frame(width: size * 1.3, height: size * 1.3)
            Circle()
                .fill(DesignSystem.accent)
                .frame(width: size * 0.85, height: size * 0.85)
        }
        .frame(width: size, height: size)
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
                .foregroundColor(DesignSystem.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(DesignSystem.sans(12, weight: .medium))
                    .foregroundColor(DesignSystem.ink)
                Text(path)
                    .font(DesignSystem.mono(10))
                    .foregroundColor(DesignSystem.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text("Open in Workspace")
                .font(DesignSystem.sans(11, weight: .medium))
                .foregroundColor(DesignSystem.accent)
        }
        .padding(10)
        .background(DesignSystem.raised)
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(DesignSystem.hairline.opacity(0.45), lineWidth: 0.7)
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
                .font(DesignSystem.mono(11))
                .foregroundColor(DesignSystem.ink)

            Text("— nothing here is being saved")
                .font(DesignSystem.sans(12))
                .foregroundColor(DesignSystem.muted)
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
        .background(DesignSystem.raised)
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
        .background(DesignSystem.raised)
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

// MARK: - LinuxVMBootPill
//
// Surfaces the Linux VM boot state to the user. Mounted at the top of
// `ChatView`'s outer ZStack and gated by `vmState.pillShouldRemainVisible`
// so the user gets a clear "warming up" affordance during the first
// 5–15 seconds after launch (and a clear failure state if the VM
// doesn't come up).
//
// Anti-pattern guards (the project guardrails UI section):
//   - #2: `body` reads from `bootState`, which mutates at most a handful
//     of times per launch (`.booting` -> `.ready` / `.failed`). No
//     `.animation(value:)` driven by a streaming-rate property. The
//     mount-site wraps this in a `.transition(.opacity)`, which only
//     fires on the few-times-per-launch state flips.
//   - #3: no `TimelineView` or `Canvas`; a static `ProgressView` is the
//     only animated element and SwiftUI drives that one for us.
//   - #5: the `.failed(let msg)` payload is unbounded in principle, so
//     the inner `Text` is fixed to a short user-facing string and the
//     raw error reaches the user via `.help(_:)` capped at 256 chars.
//   - #6: composed of SwiftUI primitives only (Image, Text, ProgressView,
//     Capsule background).
private struct LinuxVMBootPill: View {
    let bootState: LinuxVMBootState

    /// Cap on the error payload exposed through `.help()` — anti-pattern
    /// #5 (unbounded `Text` content). The underlying error string is
    /// `LocalizedError.localizedDescription` so it's *usually* short, but
    /// a misbehaving thrower could plant kilobytes of context here.
    private static let helpTooltipCap = 256

    var body: some View {
        switch bootState {
        case .booting:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                    .tint(DesignSystem.accent)
                Text("Warming up agent environment…")
                    .font(DesignSystem.sans(13, weight: .semibold))
                    .foregroundColor(DesignSystem.accent)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            // 2026-05-18: bumped visibility — uses the biscuit-yellow accent
            // for the text, ProgressView tint, and a soft yellow wash so the
            // pill is actually noticeable for the ~5–15s of boot before the
            // user otherwise just sees an empty-looking chat.
            .background(DesignSystem.accent.opacity(0.16))
            .overlay(
                Capsule().stroke(DesignSystem.accent.opacity(0.55), lineWidth: 1.0)
            )
            .clipShape(Capsule())
            .help("The bundled Linux VM is booting in the background. Tools that depend on it will queue until it's ready.")

        case .failed(let rawMessage):
            // BUG FIX: `rawMessage.count` is O(n) in Swift (walks all
            // grapheme clusters). For an attacker-controlled multi-MB
            // error payload — which the comment above explicitly calls
            // out as a possibility — that walk runs on every body
            // invocation. Compute over a bounded `.prefix(cap + 1)`
            // Substring instead so the cost is O(cap) regardless of
            // the underlying string's true length.
            let bounded = rawMessage.prefix(Self.helpTooltipCap + 1)
            let trimmed: String = bounded.count > Self.helpTooltipCap
                ? String(bounded.dropLast()) + "…"
                : rawMessage
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                    .font(.system(size: 11))
                Text("Agent environment failed to start")
                    .font(DesignSystem.sans(12, weight: .medium))
                    .foregroundColor(DesignSystem.ink)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(DesignSystem.raised)
            .overlay(
                Capsule().stroke(Color.orange.opacity(0.45), lineWidth: 0.7)
            )
            .clipShape(Capsule())
            .help(trimmed.isEmpty
                  ? "The bundled Linux VM did not finish booting. Restart the app to retry."
                  : trimmed)

        case .idle, .ready:
            // Idle/ready intentionally render nothing — the parent mount
            // site (`if vmState.pillShouldRemainVisible`) already keeps
            // the wrapping VStack out of the layout, but `EmptyView` is
            // the correct return for the switch's terminal states.
            EmptyView()
        }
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
                    .font(DesignSystem.sans(12, weight: .medium))
                    .foregroundColor(DesignSystem.ink)
                    .lineLimit(1)
                if !activity.isEmpty && activity != primaryLabel {
                    Text(activity)
                        .font(DesignSystem.sans(11))
                        .foregroundColor(DesignSystem.muted)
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
        .background(DesignSystem.raised)
        .overlay(
            Capsule()
                .stroke(DesignSystem.hairline.opacity(0.5), lineWidth: 0.7)
        )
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
                    .foregroundColor(DesignSystem.accent)
                Text(title)
                    .font(DesignSystem.serif(20))
                    .foregroundColor(DesignSystem.ink)
                Text(subtitle)
                    .font(DesignSystem.sans(12))
                    .foregroundColor(DesignSystem.muted)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(isHovered ? DesignSystem.accent.opacity(0.07) : DesignSystem.raised)
            .cornerRadius(12)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(DesignSystem.hairline.opacity(isHovered ? 0.75 : 0.45), lineWidth: 0.8)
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
    /// Project store — drives the expandable Projects section in the sidebar.
    /// Optional so callers without projects wiring (tests, simpler hosts) can
    /// pass nil and the Projects section just stays hidden.
    var projectStore: ProjectStore? = nil
    var onOpenWorkspace: () -> Void
    var onOpenSettings: () -> Void
    /// Optional — opens the fullscreen Projects surface. The tab argument
    /// lets the sidebar's "Routines" / "Schedules" / "Projects" buttons
    /// each jump to the right pane. `nil` means "use the default tab".
    var onOpenProjects: ((ProjectsHubTab?) -> Void)? = nil
    /// Live count of routine runs that need the user's attention. Drives
    /// a small badge on the Projects sidebar button so the user knows when
    /// a scheduled run is parked waiting for approval.
    var openTaskBadge: Int = 0

    /// Top-of-sidebar mode picker selection. "Chat" stays on this view;
    /// "Workspace" calls `onOpenWorkspace()` (which presents the fullscreen
    /// workspace overlay) and the picker snaps back to "Chat" so it isn't
    /// visually stuck on a tab whose surface no longer covers the screen.
    @State private var selectedMode: String = "Chat"
    @State private var selectedFolder: String? = nil  // nil = All, "" = unfiled
    /// Drives the expandable Projects section. Default `true` so the user
    /// sees the project list on first open without having to discover the
    /// disclosure caret.
    @State private var projectsExpanded: Bool = true
    /// When set, the Recents list filters to conversations whose `folderName`
    /// matches the selected project's name. Tapping the same project again
    /// clears the filter so the user can get back to the full Recents view.
    @State private var selectedProjectID: UUID? = nil
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var conversationToDelete: Conversation?
    @State private var showDeleteConfirmation = false
    @State private var renamingConversation: Conversation?
    @State private var folderMoveTarget: Conversation?   // separate from renamingConversation to avoid sheet/alert conflict
    @State private var renameText = ""

    var body: some View {
        VStack(spacing: 0) {
            // Top: 2-tab Mode picker — Chat | Workspace.
            // Replaces the previous profile switcher. Selecting Workspace
            // triggers the fullscreen overlay (handled in ContentView), so
            // we snap the selection back to "Chat" once the overlay opens
            // so the picker reflects the surface the user returns to.
            Picker("", selection: $selectedMode) {
                Text("Chat").tag("Chat")
                Text("Workspace").tag("Workspace")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)
            .onChange(of: selectedMode) { newValue in
                if newValue == "Workspace" {
                    onOpenWorkspace()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        selectedMode = "Chat"
                    }
                }
            }

            // Top nav: New Chat + Routines + Schedules. Three left-aligned
            // rows that mirror the Claude.ai template. Each row is the
            // same shape (icon + label + optional badge) so they sit
            // visually consistent.
            VStack(alignment: .leading, spacing: 2) {
                // New chat — primary action starts a normal chat; the menu
                // exposes ephemeral / incognito variants.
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
                    sidebarNavRowLabel(icon: "plus", title: "New Chat", badge: 0)
                } primaryAction: {
                    viewModel.newConversation()
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)

                // Workflows — opens the fullscreen Projects surface on the
                // workflow routines tab. The badge counts pending approvals so the
                // user knows when a scheduled run is parked waiting on them.
                if let onOpenProjects {
                    Button {
                        onOpenProjects(.routines)
                    } label: {
                        sidebarNavRowLabel(icon: "arrow.triangle.branch", title: "Workflows", badge: openTaskBadge)
                    }
                    .buttonStyle(.plain)
                    .help("Saved repeatable agent workflows")

                    // Schedules — opens the fullscreen Projects surface on
                    // the Schedule tab. Replaces the previous "Customize"
                    // affordance per the latest UI direction.
                    Button {
                        onOpenProjects(.schedules)
                    } label: {
                        sidebarNavRowLabel(icon: "calendar", title: "Schedules", badge: 0)
                    }
                    .buttonStyle(.plain)
                    .help("Recurring routine triggers")
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 8)

            // Middle column — single ScrollView so the whole region scrolls
            // together (matches Claude's sidebar where everything between
            // the top nav and the bottom brand scrolls as one column).
            //
            // Order matches the requested layout:
            //   1. Projects (expandable, sits directly under Routines/Schedules)
            //   2. Pinned
            //   3. Recents
            //   4. Folder filter chips (only when folders exist)
            ScrollView {
                LazyVStack(spacing: 2) {
                    // Projects — collapsible section that lists every project
                    // from `projectStore.projects`. Tapping a project filters
                    // the Recents list below to that project's chats (using
                    // `folderName == project.name` as the proxy until each
                    // conversation gains a real `projectID`). Hidden entirely
                    // when `projectStore` is nil.
                    if let projectStore {
                        projectsSection(store: projectStore)
                    }

                    // Pinned — always rendered (with a "Drag to pin" hint
                    // when empty) so the section's purpose is discoverable
                    // even before the user pins anything.
                    pinnedSection

                    // Recents — time-grouped unpinned conversations.
                    // Filtered by selectedProjectID when a project is
                    // active; falls back to the existing folder filter.
                    recentsSection
                }
                .padding(.vertical, 4)

                // Folder filter bar — only renders when folders exist.
                if !viewModel.allFolderNames.isEmpty {
                    folderFilterBar
                }
            }

            Divider()

            // Bottom-left footer: Biscuits wordmark + settings gear.
            // Replaces the previous bottom toolbar (Workspace / Projects /
            // gear). Workspace moved into the top-of-sidebar mode picker;
            // Projects moved into the top nav column above. Settings is now
            // anchored next to the brand at the bottom-left.
            HStack(spacing: 8) {
                Text("Biscuits")
                    .font(DesignSystem.serif(17))
                    .foregroundColor(DesignSystem.accent)
                Spacer()
                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14))
                        .foregroundColor(DesignSystem.muted)
                }
                .buttonStyle(.plain)
                .help("Settings")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                DesignSystem.ivory
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(DesignSystem.hairline.opacity(0.35))
                            .frame(height: 1)
                    }
            )
        }
        // BUG FIX (blank detail pane): cap the sidebar's intrinsic width
        // AND force it to fill its column vertically. Without maxHeight,
        // SwiftUI could collapse the sidebar's VStack to content-only
        // height, leaving the column background (white) showing through
        // below — which read as "blank sidebar" to the user.
        .frame(minWidth: 220, maxWidth: 320, maxHeight: .infinity)
        // Distinct background tint so the sidebar is visually separated
        // from the detail pane even when both happen to fall on the same
        // system color. `.controlBackgroundColor` is the standard macOS
        // sidebar shade — darker than `.windowBackgroundColor` in light
        // mode, lighter in dark mode. The user explicitly reported the
        // sidebar reading as a "white strip" next to the chat; this
        // gives it back its visual identity.
        //
        // `.ignoresSafeArea()` on the inner color is load-bearing: the
        // window uses `.windowStyle(.hiddenTitleBar)` so the traffic-light
        // well at the top still reserves vertical space, and without
        // letting the ivory paint through that safe-area strip the
        // underlying NSVisualEffectView showed through as a dark grey
        // band above the Chat | Workspace picker — visually separating
        // the sidebar from itself. Extending the fill (but not the
        // content layout) past the safe area keeps the picker padded
        // below the traffic lights while painting one continuous color.
        .background(
            DesignSystem.ivory
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(DesignSystem.hairline.opacity(0.4))
                        .frame(width: 1)
                }
                .ignoresSafeArea()
        )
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

            // Move to project — populated from ProjectStore so the chat can
            // be tagged to any project the user has created. Mirrors the
            // folder submenu but writes through `assignToProject` (the
            // canonical project-assignment path on ChatViewModel).
            if let store = projectStore {
                Menu("Move to Project") {
                    ForEach(store.projects) { project in
                        Button {
                            viewModel.assignToProject(conv, projectID: project.id)
                        } label: {
                            Label(
                                project.name,
                                systemImage: conv.projectID == project.id ? "checkmark" : "folder"
                            )
                        }
                    }
                    if conv.projectID != nil {
                        Divider()
                        Button {
                            viewModel.assignToProject(conv, projectID: nil)
                        } label: {
                            Label("Remove from Project", systemImage: "folder.badge.minus")
                        }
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
        // BUG FIX: when the parent no longer contains the anchor (e.g. it
        // was edited/regenerated past the fork point), the previous code
        // used `-1` as the index, which made `parentTailCount` equal to
        // the entire parent message count and produced nonsense badges
        // like "+95" on a 5-message fork. When the anchor is missing
        // there is nothing useful to compare against — just report the
        // fork's own tail length.
        guard let parentAnchorIdx = parent.messages.firstIndex(where: { $0.id == anchorID }) else {
            return forkTailCount
        }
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
            .background(isSelected ? DesignSystem.accent.opacity(0.12) : DesignSystem.raised)
            .foregroundColor(isSelected ? DesignSystem.accent : DesignSystem.muted)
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
                    .foregroundColor(DesignSystem.accent)
            }
            Text(title)
                .font(DesignSystem.mono(10))
                .tracking(0.8)
                .foregroundColor(DesignSystem.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    // MARK: - Filtering & Grouping

    private var filteredConversations: [Conversation] {
        let sorted = viewModel.conversations.sorted { $0.updatedAt > $1.updatedAt }
        // Project filter wins over folder filter — it's the most-recent user
        // intent (they tapped a project to scope the view to that project's
        // chats). Modern chats carry an explicit `projectID`; older chats
        // created before that field shipped use `folderName == project.name`
        // as a proxy. Both paths are honored so a workspace built before the
        // upgrade still surfaces its conversations under the right project.
        if let pid = selectedProjectID,
           let store = projectStore,
           let project = store.projects.first(where: { $0.id == pid }) {
            return sorted.filter { conv in
                if conv.projectID == project.id { return true }
                if conv.projectID == nil, conv.folderName == project.name { return true }
                return false
            }
        }
        guard let folder = selectedFolder else { return sorted }
        return sorted.filter { $0.folderName == folder }
    }

    // MARK: - Sidebar nav row helper

    /// One row of the top nav (New Chat / Routines / Schedules).
    /// Same shape across rows so they stack cleanly.
    private func sidebarNavRowLabel(icon: String, title: String, badge: Int) -> some View {
        SidebarNavRow(icon: icon, title: title, badge: badge)
    }

    // MARK: - Sidebar sub-sections

    /// Pinned section — always rendered. When empty, shows a "Drag to pin"
    /// hint so the section's purpose is discoverable.
    @ViewBuilder
    private var pinnedSection: some View {
        let pinned = filteredConversations.filter(\.isPinned)
        Section {
            if pinned.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "pin")
                        .font(.system(size: 11))
                        .foregroundColor(DesignSystem.muted.opacity(0.5))
                    Text("Drag to pin")
                        .font(DesignSystem.sans(12))
                        .foregroundColor(DesignSystem.muted.opacity(0.78))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            } else {
                ForEach(pinned) { conv in
                    conversationRow(conv)
                }
            }
        } header: {
            sectionHeader("Pinned", icon: "pin.fill")
        }
    }

    /// Recents section — time-grouped unpinned conversations.
    @ViewBuilder
    private var recentsSection: some View {
        let unpinned = filteredConversations.filter { !$0.isPinned }
        let grouped = groupConversationsByTime(unpinned)
        let sectionOrder = ["Today", "Yesterday", "This Week", "Older"]
        let hasAny = sectionOrder.contains { grouped[$0] != nil }
        Section {
            if !hasAny {
                Text(viewModel.conversations.isEmpty ? "No conversations yet" : "Nothing here yet")
                    .font(DesignSystem.sans(12))
                    .foregroundColor(DesignSystem.muted)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            } else {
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
        } header: {
            sectionHeader("Recents")
        }
    }

    /// Expandable Projects section — header with disclosure caret, "New
    /// project" row, then the list of project names. Tapping a project
    /// scopes the Recents list above to that project's chats. Tapping the
    /// same project again clears the filter.
    @ViewBuilder
    private func projectsSection(store: ProjectStore) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                projectsExpanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text("Projects")
                        .font(DesignSystem.mono(10))
                        .tracking(0.8)
                        .foregroundColor(DesignSystem.muted)
                    Image(systemName: projectsExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(DesignSystem.muted)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if projectsExpanded {
                // New project — opens the editor sheet via the Projects
                // fullscreen surface. Tapping it triggers the standard
                // onOpenProjects(.routines) jump so the user lands on a
                // surface where the editor is reachable; the explicit
                // "New project" button on that surface starts the create
                // flow. (Sidebar doesn't own a project-create sheet of
                // its own, intentionally — the fullscreen view is the
                // authoritative editor.)
                if onOpenProjects != nil {
                    Button {
                        onOpenProjects?(.routines)
                    } label: {
                        SidebarNavRow(
                            icon: "folder.badge.plus",
                            title: "New project",
                            compact: true
                        )
                    }
                    .buttonStyle(.plain)
                }

                ForEach(store.projects) { project in
                    SidebarProjectRow(
                        project: project,
                        isSelected: selectedProjectID == project.id,
                        onTap: {
                            if selectedProjectID == project.id {
                                // Tapping the active project clears the filter.
                                selectedProjectID = nil
                            } else {
                                selectedProjectID = project.id
                                store.selectProject(id: project.id)
                            }
                        },
                        onAddChat: {
                            // "+" creates a new chat tagged to this project so
                            // the user can start working immediately without a
                            // separate "Move to project" step.
                            store.selectProject(id: project.id)
                            viewModel.newConversation(in: project.id)
                            selectedProjectID = project.id
                        },
                        onOpenProjectPage: {
                            // Caret jumps into the project's detail page in the
                            // Projects fullscreen overlay so the user can edit
                            // brain / instructions / routines without leaving
                            // the sidebar context.
                            store.selectProject(id: project.id)
                            onOpenProjects?(nil)
                        }
                    )
                }
            }
        }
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

}

// MARK: - SidebarNavRow
//
// Hover-aware label for the sidebar's top-level nav buttons (New Chat,
// Routines, Schedules). Was a static `sidebarNavRowLabel` function until
// the user asked for a hover highlight matching their reference shot —
// SwiftUI `@State` only survives inside a struct, so the visual got
// promoted into its own View. The unhovered state is fully transparent
// (lets the sidebar's ivory show through unchanged); on hover it tints
// to a soft warm grey using `ink.opacity(0.07)`, which contrasts with
// the surrounding rows without colliding with the active-conversation
// `accent.opacity(0.10)` selection state used by ConversationRow.

private struct SidebarNavRow: View {
    let icon: String
    let title: String
    var badge: Int = 0
    /// Leading-icon tint. Defaults to `DesignSystem.accent` — the
    /// terracotta color used by the toolbar wordmark glyph — so every
    /// sidebar nav row reads as part of the brand instead of muted ink.
    /// Callers can override (e.g. to use a different brand variant) but
    /// in practice all current call sites accept the default.
    var iconColor: Color = DesignSystem.accent
    /// Smaller variant used by sub-rows (e.g. "New project" inside the
    /// projects section) so they sit visually denser than the top-level
    /// nav buttons. Defaults to the looser top-level rhythm.
    var compact: Bool = false

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: compact ? 8 : 10) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(iconColor)
                .frame(width: compact ? 16 : 18)
            Text(title)
                .font(DesignSystem.sans(compact ? 12 : 13, weight: .medium))
                .foregroundColor(DesignSystem.ink)
            if badge > 0 {
                Text("\(badge)")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, compact ? 14 : 12)
        .padding(.vertical, compact ? 5 : 8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? DesignSystem.hairline.opacity(0.35) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}

// MARK: - SidebarProjectRow
//
// One row per project in the sidebar's collapsible Projects section.
// Hover-aware so the trailing affordances (+ to add a chat, > to jump
// into the project's detail page) only appear when the user actually
// reaches for them — keeps the resting sidebar visually quiet.

private struct SidebarProjectRow: View {
    let project: Project
    let isSelected: Bool
    var onTap: () -> Void
    var onAddChat: () -> Void
    var onOpenProjectPage: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .font(.system(size: 13))
                .foregroundColor(isSelected ? DesignSystem.accent : DesignSystem.ink.opacity(0.7))
                .frame(width: 16)
            Text(project.name)
                .font(DesignSystem.sans(12))
                .foregroundColor(DesignSystem.ink)
                .lineLimit(1)
            Spacer(minLength: 4)
            if isHovered {
                Button(action: onAddChat) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DesignSystem.muted)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("New chat in '\(project.name)'")
                Button(action: onOpenProjectPage) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DesignSystem.muted)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open '\(project.name)' page")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isSelected
                        ? DesignSystem.accent.opacity(0.10)
                        : (isHovered ? DesignSystem.hairline.opacity(0.35) : Color.clear)
                )
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover { isHovered = $0 }
        .animation(.easeInOut(duration: 0.12), value: isHovered)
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
                    .foregroundColor(DesignSystem.accent.opacity(0.7))
                    .padding(.leading, CGFloat(indentLevel - 1) * 12)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    if conversation.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8))
                            .foregroundColor(DesignSystem.accent)
                    }
                    if conversation.isFork {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundColor(DesignSystem.accent)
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
                        .font(DesignSystem.sans(13))
                        .foregroundColor(DesignSystem.ink)
                        .lineLimit(1)
                    if divergenceCount > 0 {
                        Text("+\(divergenceCount)")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundColor(DesignSystem.accent)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(DesignSystem.accent.opacity(0.10), in: Capsule())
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
                        .foregroundColor(DesignSystem.accent.opacity(0.7))
                    }
                    Text(conversation.previewText)
                        .font(DesignSystem.sans(12))
                        .foregroundColor(DesignSystem.muted)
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
                    .font(DesignSystem.mono(10))
                    .foregroundColor(DesignSystem.muted.opacity(0.65))
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(isActive ? DesignSystem.accent.opacity(0.10) : (isHovered ? DesignSystem.raised : Color.clear))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isActive ? DesignSystem.accent.opacity(0.22) : Color.clear, lineWidth: 0.7)
        )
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

// MARK: - LSP Diagnostics Chips
//
// Renders the diagnostics appendix that `VMIDEApp.formatDiagnosticsForToolResult`
// appends to write-tool results. The marker line is `--- Diagnostics (N): ---`
// followed by `L<line>:<col> <severity> <message>` rows. Severity is one of
// "error" / "warning" / "info" / "hint" (matching `LSPDiagnosticSeverity.display`).
// Plain-text content stays in the disclosure group — these chips are an
// auxiliary visual surface so the agent's diagnostic feedback is readable
// without expanding the result.

fileprivate struct LSPDiagnosticChip: Identifiable {
    enum Severity: String {
        case error, warning, info, hint
        var color: Color {
            switch self {
            case .error: return .red
            case .warning: return .yellow
            case .info, .hint: return .gray
            }
        }
        var systemImage: String {
            switch self {
            case .error: return "xmark.octagon.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .info: return "info.circle.fill"
            case .hint: return "lightbulb.fill"
            }
        }
    }

    let id = UUID()
    let location: String   // "L<line>:<col>"
    let severity: Severity
    let message: String

    /// Parse the diagnostics appendix from a tool-result body. Returns nil
    /// when no marker is present.
    static func parse(from content: String) -> [LSPDiagnosticChip]? {
        guard let markerRange = content.range(of: "--- Diagnostics (") else { return nil }
        // Capture everything after the marker line.
        let after = content[markerRange.upperBound...]
        guard let lineEnd = after.firstIndex(of: "\n") else { return nil }
        let body = after[after.index(after: lineEnd)...]
        // Cap at 32 KiB per the project guardrails SwiftUI anti-pattern #5.
        let bodyString = String(body.prefix(32 * 1024))
        var chips: [LSPDiagnosticChip] = []
        for raw in bodyString.split(whereSeparator: { $0 == "\n" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            // Format: "L<line>:<col> <severity> <message>"
            guard line.hasPrefix("L") else { continue }
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 3 else { continue }
            let location = String(parts[0])
            // BUG FIX: strip trailing punctuation (`"error:"`, `"warning,"`)
            // so a server that emits `"L1:1 error: missing brace"` (note
            // the colon) still parses. The original exact-match switch
            // silently dropped every chip in this format.
            var severityToken = String(parts[1]).lowercased()
            while let last = severityToken.last, !last.isLetter {
                severityToken.removeLast()
            }
            let message = String(parts[2])
            let severity: Severity
            switch severityToken {
            case "error": severity = .error
            case "warning": severity = .warning
            case "info": severity = .info
            case "hint": severity = .hint
            default: continue
            }
            chips.append(LSPDiagnosticChip(location: location, severity: severity, message: message))
            // Hard cap at 50 chips so a malformed feed can't blow up layout.
            if chips.count >= 50 { break }
        }
        return chips
    }
}

fileprivate struct LSPDiagnosticsChipsView: View {
    let chips: [LSPDiagnosticChip]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(chips) { chip in
                HStack(spacing: 6) {
                    Image(systemName: chip.severity.systemImage)
                        .font(.system(size: 10))
                        .foregroundColor(chip.severity.color)
                    Text(chip.location)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                    Text(chip.message)
                        .font(.system(size: 11))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(chip.severity.color.opacity(0.08))
                .cornerRadius(4)
            }
        }
        .padding(.top, 2)
    }
}

// MARK: - Plan-Mode Suggestion Bubble
//
// Surfaces just above the composer the moment the user types the word
// "plan" in their draft. The visual matches the screenshot the user
// approved: a pill-shaped capsule with a "Create a plan" label, a
// rounded "Use plan mode" action button, and a close X. Tapping the
// action flips Plan Mode on; tapping the X dismisses the bubble (the
// owning ChatView holds a sticky-dismiss flag so it doesn't re-arm
// during the same draft).
//
// Stateless — every interaction routes back through closures so the
// owner controls the lifecycle. That keeps `vmState` mutation in one
// place.

private struct PlanModeSuggestionBubble: View {
    let onUsePlanMode: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "list.bullet.rectangle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.primary)

            Text("Create a plan")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.primary)

            Button(action: onUsePlanMode) {
                Text("Use plan mode")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
            // BUG FIX (a11y): preserve the button trait so VoiceOver
            // users can activate it. The outer view previously combined
            // every child into a single non-interactive label.
            .accessibilityLabel("Turn on Plan Mode")
            .accessibilityHint("Run the next turn with a phase-by-phase plan card; tools still execute for real.")
            .help("Turn Plan Mode on for this turn — tools execute for real, but the chat shows a phase-by-phase plan card.")

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss suggestion")
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            Capsule()
                .fill(DesignSystem.raised)
        )
        .overlay(
            Capsule()
                .stroke(DesignSystem.hairline.opacity(0.45), lineWidth: 0.7)
        )
        // BUG FIX (a11y): the old code applied `.accessibilityElement(
        // children: .combine)` which flattened the bubble into one element
        // and stripped the button traits from the two child Buttons —
        // VoiceOver users could read the label but couldn't activate
        // "Use plan mode" or "Dismiss". Drop `.combine` so each Button
        // remains its own focusable element with the correct trait, and
        // add a containing label that gives context without swallowing
        // the children.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Plan Mode suggestion")
    }
}

// MARK: - Autonomy Level chip
//
// Three SwiftUI primitives only — no Canvas, no TimelineView, no per-row
// animation, no unbounded text. The pill shows the resolved level for the
// active conversation (snapshot if present, else global default) and opens
// a small picker when tapped. Phase 1 only allows two levels; the third is
// shown disabled with an explanatory subtitle.
private struct AutonomyLevelChip: View {
    @ObservedObject var viewModel: ChatViewModel
    @State private var showFirstUseSheet = false

    private var resolvedLevel: AutonomyLevel {
        AutonomyResolver.resolve(
            conversation: viewModel.activeConversation,
            project: nil,
            settings: viewModel.settingsStore.settings
        )
    }

    private var iconName: String {
        switch resolvedLevel {
        case .assisted:      return "hand.raised.fill"
        case .workspaceAuto: return "shield.lefthalf.filled"
        case .agentAuto:     return "bolt.fill"
        }
    }

    private var tint: Color {
        switch resolvedLevel {
        case .assisted:      return DesignSystem.muted
        case .workspaceAuto: return DesignSystem.accent
        case .agentAuto:     return .orange
        }
    }

    var body: some View {
        Menu {
            Section("Autonomy") {
                ForEach(AutonomyLevel.allCases, id: \.self) { level in
                    Button {
                        guard level.isUserSelectablePhase2 else { return }
                        if level == .agentAuto
                            && !viewModel.settingsStore.settings.hasAcknowledgedAgentAuto {
                            showFirstUseSheet = true
                            return
                        }
                        viewModel.settingsStore.settings.autonomyLevel = level
                    } label: {
                        VStack(alignment: .leading) {
                            HStack {
                                if resolvedLevel == level {
                                    Image(systemName: "checkmark")
                                }
                                Text(level.displayName)
                            }
                            Text(level.explanation).font(.caption)
                        }
                    }
                    .disabled(!level.isUserSelectablePhase2)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: iconName)
                    .font(.system(size: 10, weight: .semibold))
                Text(resolvedLevel.displayName)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundColor(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(DesignSystem.raised)
            )
            .overlay(
                Capsule()
                    .stroke(tint.opacity(0.35), lineWidth: 0.5)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Autonomy: \(resolvedLevel.displayName) — \(resolvedLevel.explanation)")
        .sheet(isPresented: $showFirstUseSheet) {
            AgentAutoFirstUseSheet(
                isPresented: $showFirstUseSheet,
                onConfirm: {
                    viewModel.settingsStore.settings.hasAcknowledgedAgentAuto = true
                    viewModel.settingsStore.settings.autonomyLevel = .agentAuto
                }
            )
        }
    }
}

// MARK: - Agent Auto first-use sheet

/// One-time confirmation sheet shown the first time the user picks
/// `.agentAuto`. Persisted via `BiscuitsSettings.hasAcknowledgedAgentAuto`.
/// Three SwiftUI primitives only — no Canvas / TimelineView / unbounded
/// text — per the the project guardrails UI anti-pattern rules.
struct AgentAutoFirstUseSheet: View {
    @Binding var isPresented: Bool
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Turn on Agent Auto?", systemImage: "bolt.fill")
                .font(.headline)
            Divider()
            Text("Agent Auto lets the agent run external actions automatically (web fetches, message sends, downloads) WHEN those destinations are on your allowlist AND you haven't hit your per-task caps.")
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
            Text("It still asks before:")
                .font(.subheadline.bold())
            VStack(alignment: .leading, spacing: 4) {
                Text("• Reading or writing credentials (unless explicitly allowlisted)")
                Text("• Reaching domains that are not on your allowlist")
                Text("• Sending to recipients that are not on your allowlist")
                Text("• Changing autonomy / permissions / allowlists / settings")
                Text("• Continuing past your per-task caps (calls, runtime, cost, fetches, deletes, files changed)")
            }
            .font(.callout)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Text("You can edit allowlists and caps later in Settings → Autonomy.")
                .font(.caption)
                .foregroundColor(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("Turn On Agent Auto") {
                    onConfirm()
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
