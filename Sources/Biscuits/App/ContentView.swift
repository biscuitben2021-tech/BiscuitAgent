import SwiftUI

struct ContentView: View {
    @EnvironmentObject var coordinator: AppCoordinator

    @State private var showSettings = false
    @State private var showWorkspace = false
    @State private var showHealthCheck = false
    @State private var showActivityPanel = false
    @State private var pendingRecovery: RecoveryError?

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
            }
            .animation(.easeInOut(duration: 0.25), value: coordinator.vmState.isTerminalFullscreen)
        }
    }

    private var chatScene: some View {
        NavigationSplitView {
            SidebarView(
                viewModel: coordinator.chatVM,
                settingsStore: coordinator.settingsStore,
                onOpenWorkspace: { showWorkspace = true },
                onOpenSettings: { showSettings = true }
            )
        } detail: {
            chatDetail
        }
    }

    private var chatDetail: some View {
        HStack(spacing: 0) {
            ChatView(
                viewModel: coordinator.chatVM,
                vmState: coordinator.vmState,
                collaborationManager: coordinator.collaborationManager,
                agentCatalog: coordinator.agentCatalog,
                eventStore: coordinator.eventStore,
                costGovernor: coordinator.costGovernor
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showActivityPanel, let store = coordinator.eventStore {
                AgentActivityPanel(
                    eventStore: store,
                    chatVM: coordinator.chatVM,
                    isVisible: $showActivityPanel
                )
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showActivityPanel)
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button(action: { showActivityPanel.toggle() }) {
                    Image(systemName: showActivityPanel
                          ? "bolt.horizontal.circle.fill"
                          : "bolt.horizontal.circle")
                }
                .help(showActivityPanel
                      ? "Hide agent activity panel"
                      : "Show agent activity panel")
                .disabled(coordinator.eventStore == nil)
            }
        }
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
            chatVM: coordinator.chatVM
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleRecoveryAction(_ action: RecoveryAction) {
        switch action {
        case .retry:
            // Re-send the last message
            break
        case .editConfig, .switchProvider, .openSettings:
            showSettings = true
        case .restartVM:
            if let bridge = coordinator.vmState.linuxBridge {
                Task { try? await bridge.ensureRunning() }
            }
        case .copyDebugReport:
            let report = coordinator.healthCheckService.debugReport()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report, forType: .string)
        case .disablePlugin:
            break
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
            .sheet(isPresented: $showWorkspace) {
                DesktopDropZone {
                    DesktopView()
                }
                .environmentObject(coordinator.workspaceOrganizer)
                .environmentObject(coordinator.chatVM)
                .frame(minWidth: 900, minHeight: 600)
            }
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
