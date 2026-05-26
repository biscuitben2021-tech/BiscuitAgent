import SwiftUI
import AppKit

// NOTE: `@main` is intentionally NOT here. The process entry point lives in
// `Sources/Biscuits/Evals/main.swift` so the same binary can also serve as
// the `biscuits-eval` CLI when launched with `--eval`. That file calls
// `BiscuitsApp.main()` (the App protocol default) for the normal app path.
//
// Root-view gating (OS files plan §7.1):
//   If `coordinator.workspace` is nil, the window renders ONLY the
//   FirstRunSetupView — no chat UI, no subsystems reachable. Once the user
//   finishes the wizard, `adoptWorkspace(_:)` flips the coordinator's
//   workspace to a non-nil value and the main app chrome appears. This is
//   a hard gate: the app is literally unusable until a workspace is chosen.
struct BiscuitsApp: App {
    @StateObject private var coordinator = AppCoordinator()
    /// Menu-bar item lives for the lifetime of the app. Installed lazily
    /// on first scene render so the status bar has an appearance to render
    /// into.
    @State private var menuBarInstaller = AgentOSMenuBarInstaller()
    @State private var showingWorkspaceSwitchConfirmation = false
    @State private var pendingWorkspaceSwitchAction: (() -> Void)? = nil
    /// AppKit-level delegate for clean LinuxVM teardown on ⌘Q (BUG-4 fix).
    /// SwiftUI's App protocol has no equivalent terminate hook, so we
    /// install an `NSApplicationDelegate` purely to drive
    /// `applicationShouldTerminate` → graceful VZ shutdown. The delegate's
    /// `linuxVM` weak ref is wired from `MainAppView.onAppear` below once
    /// the coordinator has booted the VM in the background.
    @NSApplicationDelegateAdaptor(BiscuitsAppDelegate.self) private var appDelegate

    init() {
        // Provision on launch ONLY if the user has already chosen a root.
        // On first-ever launch this is skipped — FirstRunSetupView is shown
        // and calls `adoptWorkspace(_:)` once the wizard completes.
        if AgentOSPaths.isConfigured {
            do {
                try AgentOSBootstrap.provision()
            } catch {
                NSLog("AgentOS eager provision at app-init failed: \(error.localizedDescription)")
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if coordinator.workspace != nil {
                    MainAppView()
                        .environmentObject(coordinator)
                        .environmentObject(coordinator.setupVM)
                        .environmentObject(coordinator.settingsStore)
                        .environmentObject(coordinator.vmState)
                        .environmentObject(coordinator.chatVM)
                        .environmentObject(coordinator.filesApp)
                        .environmentObject(coordinator.browserApp)
                        .environmentObject(coordinator.browserUseApp)
                        .environmentObject(coordinator.notesApp)
                        .environmentObject(coordinator.codeApp)
                        .environmentObject(coordinator.terminalApp)
                        .environmentObject(coordinator.linuxApp)
                        .environmentObject(coordinator.historyApp)
                        .environmentObject(coordinator.databaseApp)
                        .environmentObject(coordinator.emailTool)
                        .environmentObject(coordinator.packageManagerApp)
                        .environmentObject(coordinator.vmToolRegistry)
                        // Window resize floor. macOS automatically supports
                        // corner-resize (both dimensions) and side-resize
                        // (one dimension) at the AppKit chrome level — this
                        // `.frame` only sets the LOWER bound. Picked large
                        // enough that the chat NavigationSplitView's
                        // `sidebar.min (220) + detail.min (420)` columns
                        // still both render (= 640pt + margin), but small
                        // enough that the user can shrink the window
                        // meaningfully. No upper bound, so dragging out from
                        // a corner or side scales freely upward.
                        .frame(minWidth: 760, minHeight: 500)
                        .onAppear {
                            menuBarInstaller.installIfNeeded(vmState: coordinator.vmState)
                            // Wire the LinuxVM ref into the AppDelegate so
                            // applicationShouldTerminate can shut it down
                            // cleanly on ⌘Q (BUG-4 fix). Safe to call
                            // unconditionally — if the VM hasn't booted yet,
                            // the delegate's terminate handler short-circuits.
                            appDelegate.linuxVM = coordinator.vmState.linuxVM
                        }
                } else if let missingPath = coordinator.missingWorkspacePath {
                    // Recovery screen: the stored workspace path is set but
                    // the folder no longer exists (or was repurposed —
                    // missing `.biscuits/`). Show a small banner with two
                    // explicit choices rather than silently dropping the
                    // user back into first-run setup.
                    WorkspaceRecoveryView(
                        missingPath: missingPath,
                        onPickAnother: {
                            let action = {
                                // Forget the stored path so FirstRunSetupView
                                // mounts on the next render. The user is then
                                // offered the full picker (create new OR pick
                                // existing) — equivalent to a fresh first run
                                // but with the legacy data still on disk.
                                // BUG FIX (jarring branch swap): wrapping in
                                // `withAnimation` lets SwiftUI cross-fade
                                // between the recovery view and the setup view
                                // instead of snapping. Same animation curve
                                // already in use for the
                                // `coordinator.workspace != nil` transition
                                // below.
                                coordinator.settingsStore.settings.workspaceRootPath = ""
                                coordinator.settingsStore.save()
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    coordinator.missingWorkspacePath = nil
                                }
                            }
                            if !WorkspaceSwitchGuard.canSwitchNow(busyGuard: coordinator.vmState.vmBusyGuard) {
                                // BUG FIX (BH1 audit): only set pending if
                                // currently nil. A second rapid trigger
                                // (e.g. user hits Pick Another twice before
                                // the alert renders, or another button fires
                                // while the alert is already up) would
                                // silently overwrite the first action and
                                // strand the original switch. Drop the
                                // second; the alert is already showing for
                                // the first one.
                                if pendingWorkspaceSwitchAction == nil {
                                    pendingWorkspaceSwitchAction = action
                                    showingWorkspaceSwitchConfirmation = true
                                }
                            } else {
                                action()
                            }
                        },
                        onChooseExisting: {
                            // Fast path: open NSOpenPanel directly for the
                            // user to point at a moved/renamed workspace.
                            // On success we provision and adopt right here
                            // so the user never sees the wizard. Returns
                            // an error string for the recovery view to
                            // surface inline; nil on success.
                            let panel = NSOpenPanel()
                            panel.title = "Choose workspace folder"
                            panel.message = "Pick the workspace folder. We'll restore your previous setup if it has Biscuits data."
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.canCreateDirectories = false
                            panel.allowsMultipleSelection = false
                            panel.prompt = "Use this folder"
                            guard panel.runModal() == .OK, let picked = panel.url else {
                                return nil
                            }
                            do {
                                let handle = try WorkspaceProvisioner.provision(at: picked)
                                let action = { coordinator.adoptWorkspace(handle) }
                                if !WorkspaceSwitchGuard.canSwitchNow(busyGuard: coordinator.vmState.vmBusyGuard) {
                                    // BUG FIX (BH1 audit): same nil-guard as
                                    // the onPickAnother path above — don't
                                    // overwrite an already-pending switch.
                                    if pendingWorkspaceSwitchAction == nil {
                                        pendingWorkspaceSwitchAction = action
                                        showingWorkspaceSwitchConfirmation = true
                                    }
                                } else {
                                    action()
                                }
                                return nil
                            } catch {
                                BiscuitsLog.storage.warning("WorkspaceRecovery: provision failed: \(error.localizedDescription, privacy: .public)")
                                return error.localizedDescription
                            }
                        }
                    )
                    .frame(minWidth: 900, minHeight: 640)
                } else {
                    FirstRunSetupView { handle in
                        // Run on the main actor; `adoptWorkspace` does the
                        // heavy lifting — settings.save, AgentOSPaths sync,
                        // credentials-lock boot, bridge reprovision.
                        coordinator.adoptWorkspace(handle)
                    }
                    .frame(minWidth: 900, minHeight: 640)
                }
            }
            .alert("Agent is Busy", isPresented: $showingWorkspaceSwitchConfirmation) {
                Button("Cancel", role: .cancel) {
                    pendingWorkspaceSwitchAction = nil
                }
                Button("Switch Anyway", role: .destructive) {
                    pendingWorkspaceSwitchAction?()
                    pendingWorkspaceSwitchAction = nil
                }
            } message: {
                if let msg = WorkspaceSwitchGuard.confirmationMessage(busyGuard: coordinator.vmState.vmBusyGuard) {
                    Text(msg)
                } else {
                    Text("Are you sure you want to switch workspaces now?")
                }
            }
            .tint(AnthropicTheme.accent)
            .animation(.easeInOut(duration: 0.25), value: coordinator.workspace != nil)
            // Force the whole scene into the user-chosen appearance. `.system`
            // resolves to `nil` so SwiftUI inherits the macOS appearance; the
            // other two pin the app to Light / Dark regardless of the OS.
            // `AnthropicTheme`'s dynamic tokens re-resolve through `NSColor`'s
            // appearance provider as soon as the `colorScheme` environment
            // flips, so all theme-bound views repaint with no extra plumbing.
            //
            // The modifier reads through an `@ObservedObject`-backed wrapper
            // (`AppearanceSchemeModifier`) so SwiftUI re-evaluates when the
            // user flips Settings → Appearance → Mode. Reading
            // `coordinator.settingsStore.settings.appearanceMode` directly
            // wouldn't work — `settingsStore` is a `let` on the coordinator
            // and its `@Published` mutations don't bubble up to the parent
            // `AppCoordinator.objectWillChange`, so the scene wouldn't
            // refresh on toggle.
            .modifier(AppearanceSchemeModifier(settingsStore: coordinator.settingsStore))
        }
        .windowStyle(.hiddenTitleBar)
        // White-page fix, part 2: the `NavigationSplitView` chat scene
        // collapses its detail pane to blank when the window is narrow
        // enough that `sidebar.min (240) + detail.min (was 560)` cannot
        // both fit. Symptom: user reported the white page GOES AWAY in
        // full-screen and when switching to the workspace view — both
        // are cases where the split-view math doesn't apply the same
        // way. `.defaultSize` sets a first-launch width wide enough for
        // both columns, and `.windowResizability(.contentMinSize)`
        // prevents the user from dragging the window smaller than the
        // content's declared minimums. Paired with the reduced detail
        // `.navigationSplitViewColumnWidth(min: 420, …)` in ContentView
        // so the detail can still render on slightly-narrow windows.
        .defaultSize(width: 1400, height: 900)
        .windowResizability(.contentMinSize)
    }
}

/// Main app chrome. Extracted from `BiscuitsApp.body` so the first-run
/// wizard can replace the entire content when no workspace is adopted yet.
/// This is the wrapper around `ContentView` that existed inline before the
/// workspace-gating refactor; behaviour is unchanged — it's still the
/// chat + sidebar view plus all the sheet modifiers.
struct MainAppView: View {
    @EnvironmentObject var coordinator: AppCoordinator

    /// Bumped by the refresh button. Attached as `.id(refreshID)` to
    /// ContentView so SwiftUI tears down and rebuilds the whole content
    /// subtree, unsticking any pane that blanked (e.g. a preview whose
    /// layout pass never settled, a ForEach that captured stale state).
    @State private var refreshID = UUID()

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ContentView()
                .id(refreshID)

            // Floating refresh — small, always visible, ⌘R shortcut.
            // Clears the PreviewLoader cache (so stuck previews reload
            // from disk) then bumps `refreshID` to force a view rebuild.
            // Placed here rather than in ContentView's toolbar so it
            // remains reachable even if the toolbar itself is stuck.
            Button {
                Task {
                    await PreviewLoader.shared.clearCache()
                    await MainActor.run { refreshID = UUID() }
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AnthropicTheme.muted)
                    .padding(8)
                    .background(AnthropicTheme.raised, in: Circle())
                    .overlay(
                        Circle().stroke(AnthropicTheme.hairline.opacity(0.45), lineWidth: 0.6)
                    )
            }
            .buttonStyle(.plain)
            .keyboardShortcut("r", modifiers: [.command])
            .help("Refresh (⌘R) — clears preview cache and rebuilds the view")
            .padding(.top, 10)
            .padding(.trailing, 12)
            .zIndex(50)

            // Credentials unlock prompt — overlaid above ContentView so it
            // reaches the user regardless of what app sheet is open. Only
            // renders when the agent has an outstanding unlock request.
            if let lock = coordinator.credentialsLock {
                CredentialsUnlockOverlay(lock: lock)
                    .zIndex(2000)
            }

            // Self-learn credential capture prompt (Killer Feature 1).
            // Same overlay tier as the credentials unlock — surfaces above
            // any app sheet when the agent calls
            // `self_learn_request_credential` and is waiting on the user
            // to type/paste a secret value. The `if let` re-evaluates as
            // `selfLearnTool` becomes non-nil after workspace adoption,
            // and the inner overlay observes its `pendingCaptureRequest`
            // for the actual present/dismiss cycle.
            if let slt = coordinator.selfLearnTool {
                SelfLearnCaptureOverlay(tool: slt)
                    .zIndex(2001)
            }
        }
    }
}

/// Observes `SelfLearnTool` and renders the credential capture sheet
/// whenever `pendingCaptureRequest` is non-nil. Wrapped as its own view
/// so `@ObservedObject` takes effect and `pendingCaptureRequest` changes
/// re-present the sheet. Modeled on `CredentialsUnlockOverlay` above.
private struct SelfLearnCaptureOverlay: View {
    @ObservedObject var tool: SelfLearnTool

    var body: some View {
        // Use `.sheet(item:)` (not the inline-overlay pattern that
        // `CredentialsUnlockOverlay` uses) because `CredentialCaptureSheet`
        // is designed as a true modal sheet — it relies on
        // `@Environment(\.dismiss)` to dismiss itself after Save and on
        // `.interactiveDismissDisabled(true)` to prevent accidental
        // backdrop-click dismissal. A custom overlay would break both.
        //
        // The Binding setter is invoked by SwiftUI ONLY when the sheet
        // dismisses — programmatic clear (Save's `dismiss()`) leaves
        // `pendingCaptureRequest` at the value the parent assigned.
        // Defensive deny-on-dismiss covers any edge case where SwiftUI
        // does set the binding to nil (e.g. the parent view is itself
        // dismissed mid-sheet) so the agent's continuation never leaks.
        Color.clear
            .frame(width: 1, height: 1)
            .sheet(item: Binding<CredentialCaptureRequest?>(
                get: { tool.pendingCaptureRequest },
                set: { newValue in
                    if newValue == nil, let pending = tool.pendingCaptureRequest {
                        tool.denyCapture(requestID: pending.id)
                    }
                }
            )) { request in
                CredentialCaptureSheet(
                    request: request,
                    onSave: { value in
                        tool.resolveCapture(requestID: request.id, value: value)
                    },
                    onDeny: {
                        tool.denyCapture(requestID: request.id)
                    }
                )
            }
    }
}

/// Observes `CredentialsLock` and renders the prompt modal whenever
/// `pendingRequest` is non-nil. Wrapped as its own view so `@ObservedObject`
/// takes effect and `pendingRequest` changes redraw the overlay.
private struct CredentialsUnlockOverlay: View {
    @ObservedObject var lock: CredentialsLock

    var body: some View {
        ZStack {
            if let request = lock.pendingRequest {
                // Emergency escape hatch. If the prompt view ever fails to
                // render (layout bug, missing state, etc.), tapping the
                // scrim anywhere resolves the request as a Deny — so the
                // user is never wedged in a "scrim intercepts everything
                // and I can't click anything" state. Before this, a stuck
                // `pendingRequest` froze the entire app because the 35%
                // black scrim sat over the whole window with no way out.
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        lock.resolveDeny(requestID: request.id)
                    }
                CredentialsUnlockPromptView(lock: lock, request: request)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: lock.pendingRequest?.id)
    }
}

/// Observes the settings store and re-applies `.preferredColorScheme(_:)`
/// every time the user toggles Settings → Appearance → Mode. The modifier
/// is the cheapest way to get a SwiftUI re-render hook on a settings
/// store that isn't directly held by the scene root: `@ObservedObject`
/// here listens to `BiscuitsSettingsStore.objectWillChange`, so the
/// modifier body re-runs (and the scene's color-scheme override flips)
/// the instant the user picks System / Light / Dark.
private struct AppearanceSchemeModifier: ViewModifier {
    @ObservedObject var settingsStore: BiscuitsSettingsStore

    func body(content: Content) -> some View {
        content.preferredColorScheme(resolvedScheme)
    }

    private var resolvedScheme: ColorScheme? {
        switch settingsStore.settings.appearanceMode {
        case .system: return nil
        case .light:  return .light
        case .dark:   return .dark
        }
    }
}

/// Wraps AgentOSMenuBar in a struct so we can hold it as @State without
/// fighting SwiftUI's preference for value types. The underlying class is
/// a reference-type, installed once per app process.
@MainActor
struct AgentOSMenuBarInstaller {
    private let impl = AgentOSMenuBar()
    private class Flag { var installed = false }
    private let flag = Flag()

    func installIfNeeded(vmState: VMState) {
        guard !flag.installed else { return }
        flag.installed = true
        impl.install(vmState: vmState)
    }
}

/// AppKit-level delegate driven by `NSApplicationDelegateAdaptor` on
/// `BiscuitsApp`. Sole purpose: catch `applicationShouldTerminate` so the
/// Linux VM gets a clean shutdown (ACPI request + pipe close) before the
/// process exits. SwiftUI's App protocol has no terminate hook (BUG-4 fix).
///
/// macOS gives `.terminateLater` apps roughly 5 seconds before SIGKILL.
/// LinuxVM.shutdown() runs `poweroff` (timeout 5s) + 2s settle + requestStop,
/// total up to ~7s worst-case — but on a healthy boot the guest acks
/// poweroff almost instantly and we return well under the budget. On a
/// wedged guest we exceed the budget and macOS terminates us anyway; the
/// VZ helper sees the parent FDs close and exits.
@MainActor
final class BiscuitsAppDelegate: NSObject, NSApplicationDelegate {
    /// Weak ref so we don't extend LinuxVM's lifetime past the coordinator's.
    /// Wired by `MainAppView.onAppear` after the coordinator constructs the
    /// VM but before the user can press ⌘Q.
    weak var linuxVM: LinuxVM?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let vm = linuxVM, vm.isRunning else { return .terminateNow }
        BiscuitsLog.vm.info("BiscuitsAppDelegate: shutting down LinuxVM before quit")
        Task { @MainActor in
            await vm.shutdown()
            BiscuitsLog.vm.info("BiscuitsAppDelegate: LinuxVM shutdown complete; replying terminate")
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
