import SwiftUI

struct ContentView: View {
    @EnvironmentObject var coordinator: AppCoordinator

    @State private var showSettings = false
    @State private var showWorkspace = false
    @State private var showHealthCheck = false
    @State private var showActivityPanel = false
    @State private var pendingRecovery: RecoveryError?
    /// Shown when the AgentOS readiness banner's "Details" button is tapped.
    @State private var showAgentOSHealth = false
    /// Drives the Projects fullscreen overlay (Routines / Schedule / Tasks /
    /// Audit / Approvals). Mirrors `showWorkspace` — fullscreen, dismissable
    /// via the small X button or Esc.
    @State private var showProjects = false
    /// Tab the Projects overlay should land on when next opened. Set by the
    /// sidebar's "Routines" / "Schedules" / "Projects" buttons so each one
    /// jumps the user straight to the right pane. `nil` = default tab.
    @State private var pendingProjectsTab: ProjectsHubTab? = nil

    var body: some View {
        // The modifiers are split into three separate ViewModifier structs
        // (`ContentSimpleSheets`, `ContentForkSheets`, `ContentNotifications`)
        // so the compiler resolves each one's body in isolation. This avoids
        // the SwiftUI type-checker complexity ceiling without resorting to
        // `AnyView` (which disables SwiftUI's structural diffing optimizations).
        rootContent
            .modifier(ContentSimpleSheets(
                coordinator: coordinator,
                showSettings: $showSettings,
                showWorkspace: $showWorkspace,
                showHealthCheck: $showHealthCheck,
                pendingRecovery: $pendingRecovery,
                settingsSheet: { settingsSheet },
                handleRecoveryAction: handleRecoveryAction
            ))
            .modifier(ContentForkSheets(coordinator: coordinator))
            .modifier(ContentNotifications(
                showSettings: $showSettings,
                showWorkspace: $showWorkspace,
                showHealthCheck: $showHealthCheck,
                pendingRecovery: $pendingRecovery,
                phase: coordinator.chatVM.phase,
                settingsStore: coordinator.settingsStore
            ))
    }

    @ViewBuilder
    private var rootContent: some View {
        switch coordinator.chatVM.phase {
        case .setup:
            SetupView()
        case .chat:
            ZStack {
                chatScene

                if coordinator.vmState.isTerminalFullscreen {
                    FullscreenTerminalView()
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .zIndex(100)
                }

                // Workspace fullscreen overlay. Replaces the previous sheet
                // presentation so the desktop fills the whole window — a
                // floating sheet was too cramped to actually use the dock +
                // windows. Small X in the top-left exits back to chat; Esc
                // also exits.
                if showWorkspace {
                    workspaceFullscreenOverlay
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                        .zIndex(80)
                }

                if showProjects {
                    projectsFullscreenOverlay
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                        .zIndex(85)
                }

                // AgentOS readiness banner. Fixed at the top of the chat
                // surface. Self-hiding when AgentOS is ready or the user
                // dismisses it. Auto-fix button runs provisioning +
                // ensureRunning without leaving this screen.
                // BUG FIX (anti-pattern #7): VStack must explicitly fill
                // the ZStack's full extent — without `.frame(maxWidth:
                // .infinity, maxHeight: .infinity)` the VStack sizes to
                // its intrinsic content (banner + Spacer collapses to the
                // banner's height), then a default-alignment ZStack
                // centers that collapsed VStack inside the chat surface,
                // so the banner renders in the MIDDLE of the window
                // instead of pinned to the top edge.
                VStack(spacing: 0) {
                    AgentOSReadinessBanner(showHealth: $showAgentOSHealth)
                        .environmentObject(coordinator.vmState)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(50)
            }
            .animation(.easeInOut(duration: 0.25), value: coordinator.vmState.isTerminalFullscreen)
            .animation(.easeInOut(duration: 0.22), value: showWorkspace)
            .animation(.easeInOut(duration: 0.22), value: showProjects)
            .sheet(isPresented: $showAgentOSHealth) {
                AgentOSHealthView()
                    .environmentObject(coordinator.vmState)
                    .frame(minWidth: 560, minHeight: 460)
            }
        }
    }

    /// Number of routine runs that need the user's attention right now —
    /// pending approvals dominate, then in-flight runs. Drives the orange
    /// badge on the Projects sidebar button.
    private var projectsBadgeCount: Int {
        let inbox = coordinator.projectsCoordinator.approvalInbox.pending.count
        // If there are no parked approvals, fall back to count of open runs
        // (queued + running) so the user still gets an at-a-glance signal.
        if inbox > 0 { return inbox }
        return coordinator.projectsCoordinator.runStore.openRuns.count
    }

    /// Small red close button used by the fullscreen overlays. Centralized
    /// here so the workspace and projects overlays share the same shape and
    /// the same hit-target. Esc closes via the parent view's `.onExitCommand`.
    private func overlayCloseButton(action: @escaping () -> Void, helpText: String) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.white.opacity(0.95))
                .frame(width: 18, height: 18)
                .background(
                    Circle()
                        .fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                )
                .overlay(
                    Circle()
                        .stroke(Color.black.opacity(0.18), lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .help(helpText)
    }

    /// Fullscreen Projects overlay — Claude-style two-page flow:
    /// landing grid of projects → per-project detail view with right
    /// sidebar (Brain / Instructions / Routines / Schedule / Tasks /
    /// Audit / Approvals / Files). The hub view internally routes between
    /// the two pages.
    private var projectsFullscreenOverlay: some View {
        let projects = coordinator.projectsCoordinator
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                overlayCloseButton(
                    action: { showProjects = false },
                    helpText: "Close Projects (Esc)"
                )
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            ProjectsHubView(
                coordinator: projects,
                projectStore: projects.projectStore,
                runStore: projects.runStore,
                routineStore: projects.routineStore,
                scheduler: projects.scheduler,
                inbox: projects.approvalInbox,
                runner: projects.runner,
                brainStore: projects.brainStore,
                chatVM: coordinator.chatVM,
                initialTab: pendingProjectsTab,
                onDismiss: { showProjects = false },
                onOpenConversation: { conv in
                    coordinator.chatVM.selectConversation(conv)
                    showProjects = false
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(AnthropicTheme.paper.ignoresSafeArea())
        .onExitCommand { showProjects = false }
    }

    /// Fullscreen workspace overlay. Top toolbar mirrors the sidebar's
    /// position with the Chat | Workspace mode picker — tapping "Chat"
    /// closes the overlay, so the picker IS the dismiss affordance and
    /// no separate X button is needed. Esc still works as a fallback.
    private var workspaceFullscreenOverlay: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: workspaceModeBinding) {
                    Text("Chat").tag("Chat")
                    Text("Workspace").tag("Workspace")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .background(
                AnthropicTheme.paper
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(AnthropicTheme.hairline.opacity(0.35))
                            .frame(height: 1)
                    }
            )

            DesktopDropZone {
                DesktopView()
            }
            .environmentObject(coordinator.workspaceOrganizer)
            .environmentObject(coordinator.chatVM)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(AnthropicTheme.paper.ignoresSafeArea())
        .onExitCommand { showWorkspace = false }
    }

    /// Binding that drives the workspace overlay's Chat | Workspace picker.
    /// The picker only renders while the overlay is on screen, so reads
    /// always report "Workspace"; tapping "Chat" closes the overlay.
    private var workspaceModeBinding: Binding<String> {
        Binding(
            get: { "Workspace" },
            set: { newValue in
                if newValue == "Chat" {
                    showWorkspace = false
                }
            }
        )
    }

    private var chatScene: some View {
        // BUG FIX (persistent blank white detail pane on idle launch):
        //
        // On macOS 14+ (and particularly aggressive on macOS 26 "Tahoe"
        // running with `.windowStyle(.hiddenTitleBar)`), a
        // `NavigationSplitView` whose sidebar uses `.frame(minWidth: 240)`
        // with no upper bound and no explicit
        // `.navigationSplitViewColumnWidth` tells the layout system
        // "the sidebar wants at least 240pt; give it whatever's left".
        // When the window's total width is modest and the toolbar's
        // principal-placement `AgentOSStatusPill` widens the top chrome,
        // the sidebar can greedily grab the full content width — the
        // detail column collapses to zero and ChatView renders into a
        // 0-width rectangle (which looks like a blank white pane
        // because the window background shows through).
        //
        // Force the sidebar into a sane 240-320pt range and put a hard
        // min on the detail so it can never be squeezed to zero. This
        // is the single change that actually lands the fix — every
        // prior patch (animation throttling, scroll-per-chunk divisor,
        // text caps, emptyState rewrite, fallback button) was treating
        // symptoms of a render stall, but the detail pane was blank on
        // *idle launch with no streaming in progress*, which those
        // patches can't explain. A zero-width detail column does.
        NavigationSplitView {
            SidebarView(
                viewModel: coordinator.chatVM,
                settingsStore: coordinator.settingsStore,
                projectStore: coordinator.projectsCoordinator.projectStore,
                onOpenWorkspace: { showWorkspace = true },
                onOpenSettings: { showSettings = true },
                onOpenProjects: { tab in
                    pendingProjectsTab = tab
                    showProjects = true
                },
                openTaskBadge: projectsBadgeCount
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
        } detail: {
            chatDetail
                // Detail min reduced from 560 → 420. At 560 the split view
                // would blank the detail pane when the window was narrower
                // than sidebar.min + detail.min = 800pt (the symptom the
                // user hit in non-fullscreen windowed mode). 420 + 220 =
                // 640pt still fits inside the scene's `.defaultSize(width:
                // 1400)` and any user-shrunk window down to the
                // `windowResizability(.contentMinSize)` floor.
                .navigationSplitViewColumnWidth(min: 420, ideal: 820)
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var chatDetail: some View {
        HStack(spacing: 0) {
            ChatView(
                viewModel: coordinator.chatVM,
                vmState: coordinator.vmState,
                collaborationManager: coordinator.collaborationManager,
                agentCatalog: coordinator.agentCatalog,
                eventStore: coordinator.eventStore,
                costGovernor: coordinator.costGovernor,
                multiSessionManager: coordinator.multiSessionManager,
                workspaceFilesURL: coordinator.workspace?.filesURL,
                branchTracker: coordinator.branchTracker,
                codebaseIndexer: coordinator.codeApp.codebaseIndexer,
                languageServer: coordinator.codeApp.languageServer,
                workspaceHandle: coordinator.workspace
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showActivityPanel, let store = coordinator.eventStore {
                AgentActivityPanel(
                    eventStore: store,
                    chatVM: coordinator.chatVM,
                    isVisible: $showActivityPanel,
                    fastModeRunner: coordinator.fastModeRunner
                )
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showActivityPanel)
        .toolbar {
            // Single toolbar surface: the Biscuits brand pill. It pulses
            // when the agent is processing so liveness is conveyed without
            // a separate "● Agent" status pill (removed) and without the
            // bolt.horizontal.circle activity-panel toggle on the right
            // (removed) — the toolbar had three bubble-shaped controls
            // and the user only wanted one.
            ToolbarItem(placement: .navigation) {
                AgentOSToolbarIdentity(isActive: coordinator.chatVM.isProcessing)
            }
        }
        // Repaint the macOS window toolbar so the area above the sidebar /
        // chat detail (where the traffic lights live with
        // `.windowStyle(.hiddenTitleBar)`) blends with the rest of the
        // app instead of showing the system's default dark vibrancy
        // material as a distinct grey bar across the top of the sidebar
        // column. Paper (chat detail bg) and ivory (sidebar bg) are the
        // app's two warm cream tones; paper is the broader surface area,
        // so painting the toolbar paper-coloured makes the chat detail
        // top continuous and the sidebar's top reads as the same warm
        // family rather than a hard contrast.
        .toolbarBackground(AnthropicTheme.paper, for: .windowToolbar)
    }

    /// Extracted to keep `body` below the SwiftUI type-checker complexity ceiling.
    /// SettingsView takes ~17 dependencies and inlining the call inflates the
    /// inferred type of `body` past the point the compiler can resolve in
    /// reasonable time.
    @ViewBuilder
    private var settingsSheet: some View {
        SettingsView(
            healthCheck: coordinator.healthCheckService,
            eventStore: coordinator.eventStore,
            vmState: coordinator.vmState,
            localServer: coordinator.localServer,
            pairingManager: coordinator.pairingManager,
            chatPlatformGateway: coordinator.chatPlatformGateway,
            emailProvider: coordinator.emailTool,
            oauthManager: coordinator.oauthManager,
            customToolManager: coordinator.customToolManager,
            workspaceOrganizer: coordinator.workspaceOrganizer,
            workspaceFolderManager: coordinator.workspaceFolderManager,
            toolResultCache: coordinator.chatVM.toolRouter.resultCache,
            hostControlService: coordinator.hostControlService,
            assistantService: coordinator.chatVM.assistantService,
            trainingDataMiner: coordinator.trainingDataMiner,
            costGovernor: coordinator.costGovernor,
            chatVM: coordinator.chatVM,
            toolDraftStore: coordinator.toolDraftStore,
            selfLearnTool: coordinator.selfLearnTool,
            credentialsLock: coordinator.credentialsLock
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleRecoveryAction(_ action: RecoveryAction) {
        switch action {
        case .retry:
            // Re-send the last user message so the user doesn't have to retype it.
            if let lastUserText = coordinator.chatVM.activeConversation?.messages
                .last(where: { $0.role == .user })?.text,
               !lastUserText.isEmpty {
                coordinator.chatVM.inputText = lastUserText
                coordinator.chatVM.send()
            }
        case .editConfig, .switchProvider, .openSettings:
            showSettings = true
        case .restartVM:
            if let bridge = coordinator.vmState.linuxBridge {
                Task {
                    do {
                        // Full stop-then-start cycle so a wedged VM gets a fresh boot.
                        try? await coordinator.shutdownLinuxVM()
                        try await bridge.ensureRunning()
                    } catch {
                        BiscuitsLog.vm.error("VM restart failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        case .copyDebugReport:
            let report = coordinator.healthCheckService.debugReport()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report, forType: .string)
        case .disablePlugin:
            // Open the plugin settings pane so the user can manually disable
            // the offending plugin. We can't auto-disable because RecoveryError
            // doesn't carry the plugin ID.
            showSettings = true
        }
    }
}

// MARK: - Body decomposition modifiers
//
// `body` was hitting the SwiftUI type-checker complexity ceiling once cost
// governor and chatVM threading inflated several call sites. Splitting the
// chain into a small set of `ViewModifier`s gives the compiler intermediate
// types it can resolve in isolation, keeping `body` itself trivial.

private struct ContentSimpleSheets<SettingsContent: View>: ViewModifier {
    @ObservedObject var coordinator: AppCoordinator
    @Binding var showSettings: Bool
    @Binding var showWorkspace: Bool
    @Binding var showHealthCheck: Bool
    @Binding var pendingRecovery: RecoveryError?
    let settingsSheet: () -> SettingsContent
    let handleRecoveryAction: (RecoveryAction) -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showSettings) { settingsSheet() }
            // Workspace is rendered as a fullscreen overlay in `rootContent`,
            // not a sheet, so it fills the whole window instead of floating
            // as a small panel. See `workspaceFullscreenOverlay` below.
            .sheet(isPresented: $showHealthCheck) {
                HealthCheckView(healthCheck: coordinator.healthCheckService)
                    .environmentObject(coordinator.settingsStore)
            }
            .sheet(item: $pendingRecovery) { recovery in
                RecoveryView(error: recovery, onAction: handleRecoveryAction)
            }
    }
}

private struct ContentForkSheets: ViewModifier {
    @ObservedObject var coordinator: AppCoordinator

    func body(content: Content) -> some View {
        content
            // Conversation forking — side-by-side compare sheet driven by the
            // `/compare <fork_id>` slash command. `chatVM` is a `let` on the
            // coordinator so we can't get a $-binding via key path; build one by
            // hand against its @Published property instead.
            .sheet(item: Binding(
                get: { coordinator.chatVM.pendingComparison },
                set: { coordinator.chatVM.pendingComparison = $0 }
            )) { comparison in
                ConversationCompareView(
                    comparison: comparison,
                    onMergeFork: comparison.fork.isFork
                        ? {
                            coordinator.chatVM.mergeForkIntoParent(comparison.fork)
                            coordinator.chatVM.pendingComparison = nil
                        }
                        : nil,
                    onClose: { coordinator.chatVM.pendingComparison = nil }
                )
            }
            // Conversation forking — close-fork sheet (merge / discard / cancel).
            .sheet(item: Binding(
                get: { coordinator.chatVM.closingFork },
                set: { coordinator.chatVM.closingFork = $0 }
            )) { fork in
                ForkCloseSheet(
                    fork: fork,
                    onMerge: { coordinator.chatVM.mergeForkIntoParent(fork) },
                    onDiscard: { coordinator.chatVM.discardFork(fork) },
                    onCancel: { coordinator.chatVM.closingFork = nil }
                )
            }
            // Feature 20: deterministic replay viewer. Triggered by `/replay <id>`.
            .sheet(item: Binding(
                get: { coordinator.chatVM.pendingReplay },
                set: { coordinator.chatVM.pendingReplay = $0 }
            )) { snapshot in
                ReplayView(
                    snapshot: snapshot,
                    onRerun: { modifiedPrompt, live in
                        coordinator.chatVM.runReplay(
                            snapshot: snapshot,
                            modifiedPrompt: modifiedPrompt,
                            live: live
                        )
                    },
                    onClose: { coordinator.chatVM.pendingReplay = nil }
                )
            }
    }
}

private struct ContentNotifications: ViewModifier {
    @Binding var showSettings: Bool
    @Binding var showWorkspace: Bool
    @Binding var showHealthCheck: Bool
    @Binding var pendingRecovery: RecoveryError?
    let phase: AppPhase
    let settingsStore: BiscuitsSettingsStore

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .init("ShowRecovery"))) { notification in
                if let error = notification.object as? Error {
                    pendingRecovery = RecoveryError.from(error)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .init("OpenSettings"))) { _ in
                showSettings = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .init("OpenPreviewFile"))) { _ in
                // F5: rich tool result cards post this when the user clicks
                // "Open in Preview". Opening the workspace sheet surfaces the
                // Preview app (which is bundled in the VM apps dock); the file
                // path is dropped into `object` so a future revision can
                // auto-select it inside the Preview pane.
                showWorkspace = true
            }
            .onChange(of: phase) { newPhase in
                // Show health check after first setup completes.
                if newPhase == .chat,
                   let completedAt = settingsStore.settings.setupCompletedAt,
                   Date().timeIntervalSince(completedAt) < 10 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        showHealthCheck = true
                    }
                }
            }
    }
}
