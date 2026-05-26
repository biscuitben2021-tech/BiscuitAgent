// AgentOSCompatibility.swift — Type aliases + stub classes that let 104
// copied consumer files compile against the AgentOS backend without
// requiring edits to every call site.
// Location: Sources/Biscuits/v2/
//
// The real backend is AgentOSBridge (see AgentOSBridge.swift). Everything
// in this file exists only to satisfy symbol references that were legal
// under the Linux VM backend. When a consumer is retargeted to the new
// names directly, its entry here can be removed.

import Foundation
import SwiftUI

// MARK: - Primary aliases

/// The 49 VM*App.swift / BranchTracker / IDE / planner files reference
/// `LinuxBridge` as their bridge type. AgentOSBridge fulfils the same
/// public API, so the alias is behaviour-preserving.
typealias LinuxBridge = AgentOSBridge

/// VMShellSession is the interactive shell type held by LinuxBridge.
/// AgentOSShellSession has the same shape.
typealias VMShellSession = AgentOSShellSession

// MARK: - VM lifecycle (real impls live in LinuxVM/LinuxVMHost.swift)
//
// Phase 1 of the Linux VM re-introduction (LINUX_VM_GAPS.md, locked
// 2026-05-13/14) replaces the previous no-op stubs with the v1 lifted
// `LinuxVM` + `LinuxBootManager` types. They now boot a real Alpine VM via
// `Virtualization.framework`. See `Sources/Biscuits/LinuxVM/LinuxVMHost.swift`.
//
// The other stubs in this file (`LinuxBridge` typealias, `VMFirewall`,
// `VMPackageManagerApp`, `VMLinuxApp` shell, `LinuxTerminalView`,
// `DesktopDropZone`, `DesktopIconsView`, `VMFileOpener`) intentionally remain
// — they are load-bearing for ~49 consumer files. Phase 3 (LINUX_VM_GAPS.md,
// 2026-05-18) added VM routing INSIDE `AgentOSBridge` rather than swapping
// the typealias: `vmMode` + `linuxVM` on `AgentOSBridge` let file/shell ops
// route through the serial console when enabled, while the public surface
// the 53 consumer files speak to stays identical.

// MARK: - VMFirewall stub
//
// The Linux target used iptables inside the VM to enforce an outbound
// allowlist. v2 has no VM, so enforcement moves to the Biscuits permission
// matrix + the seatbelt profile. This stub keeps the symbol available so
// AppCoordinator's stored property and construction line still compile.
// Accepts an optional bridge because `vm.linuxBridge` is Optional.

@MainActor
final class VMFirewall: ObservableObject {
    @Published var isApplied: Bool = false
    let bridge: LinuxBridge?

    init(bridge: LinuxBridge?) {
        self.bridge = bridge
    }

    func applyRules() async {
        // No-op: firewall enforcement is not implemented on the AgentOS
        // backend. Permission matrix + sandbox profile handle policy.
        isApplied = true
    }

    /// Legacy name used by AppCoordinator's post-boot hook.
    func applyDefaultRules() async {
        await applyRules()
    }
}

// MARK: - VMPackageManagerApp stub
//
// The Linux target let the agent `apk`/`apt-get install` packages into
// the VM. v2 ships with a fixed toolset (see the project guardrails plan). This stub
// keeps the type available and VMApp-conforming but returns a "feature
// disabled" response for any install call.

@MainActor
final class VMPackageManagerApp: VMApp, ObservableObject {
    let vmState: VMState
    let bridge: LinuxBridge

    // Members that consumers still read (UI views in particular).
    @Published var isWorking: Bool = false
    var vmToolRegistry: VMToolRegistry?

    init(vmState: VMState, bridge: LinuxBridge) {
        self.vmState = vmState
        self.bridge = bridge
    }

    /// Accept-an-optional variant for the AppCoordinator fallback branch
    /// where `vm.linuxBridge` may still be optional at the call site.
    convenience init(vmState: VMState, bridge: LinuxBridge?) {
        self.init(vmState: vmState, bridge: bridge ?? AgentOSBridge())
    }

    // MARK: VMApp

    let descriptor: VMAppDescriptor = VMAppDescriptor(
        id: "packages",
        name: "Packages",
        systemImage: "shippingbox",
        colorHex: "#8A6BC1",
        category: .system,
        defaultWindowSize: VMWindowFrame(x: 120, y: 80, width: 560, height: 400)
    )

    // MARK: VMAppToolProvider

    let providedToolNames: [String] = []

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] { [] }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        ToolResultPayload(
            toolCallID: call.id,
            content: "Package installation is disabled on the AgentOS backend. "
                + "Install tools on the host Mac via Homebrew and they will be "
                + "available to the agent through the sandbox profile.",
            isError: true
        )
    }

    func describeToolCall(_ call: ToolCall) -> String {
        "Package manager (disabled on AgentOS)"
    }

    func isReadOnly(_ toolName: String) -> Bool { true }
}

// MARK: - VMLinuxApp stub
//
// The Linux target constructed a VMLinuxApp as the "Linux terminal" app
// shown in the desktop chrome. v2 doesn't have a Linux VM, so this is a
// placeholder that conforms to VMApp with no tools.

@MainActor
final class VMLinuxApp: VMApp, ObservableObject {
    let vmState: VMState
    let linuxVM: LinuxVM
    weak var terminalApp: VMTerminalApp?

    init(vmState: VMState, linuxVM: LinuxVM) {
        self.vmState = vmState
        self.linuxVM = linuxVM
    }

    // MARK: VMApp

    let descriptor: VMAppDescriptor = VMAppDescriptor(
        id: "linux",
        name: "AgentOS",
        systemImage: "terminal",
        colorHex: "#222222",
        category: .system,
        defaultWindowSize: VMWindowFrame(x: 100, y: 100, width: 640, height: 420)
    )

    // MARK: VMAppToolProvider

    let providedToolNames: [String] = []

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] { [] }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        ToolResultPayload(
            toolCallID: call.id,
            content: "The legacy Linux VM app is disabled on the AgentOS backend.",
            isError: true
        )
    }

    func describeToolCall(_ call: ToolCall) -> String { "Linux (disabled)" }

    func isReadOnly(_ toolName: String) -> Bool { true }
}

// MARK: - SwiftUI view stubs that used to live in OS.swift
//
// OS.swift was excluded from the v2 target because it carries the
// Virtualization.framework VM. A handful of UI helper views lived in
// that file unrelated to the VM itself; they're re-declared here as
// minimal placeholders so ContentView and the desktop chrome compile.

struct LinuxTerminalView: View {
    @EnvironmentObject var linuxApp: VMLinuxApp
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("AgentOS terminal")
                .font(.headline)
            Text("The legacy Linux terminal has been replaced by AgentOS. "
                 + "Use the Terminal app (VMTerminalApp) for shell access.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.windowBackgroundColor))
    }
}

struct DesktopDropZone<Content: View>: View {
    let content: () -> Content
    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }
    var body: some View {
        content()
    }
}

struct DesktopIconsView: View {
    /// Callback invoked with an agent-facing path when an icon is opened.
    /// Kept as a parameter so DesktopView's trailing-closure call site
    /// compiles unchanged. The stub body is an EmptyView — no real icons
    /// are rendered by this placeholder.
    let onOpen: (String) -> Void

    init(onOpen: @escaping (String) -> Void = { _ in }) {
        self.onOpen = onOpen
    }

    var body: some View {
        // Stub: the real icon grid lived in OS.swift. Re-implementing it
        // is out of scope for the VM removal. File browsing continues to
        // work through VMFilesApp and the Finder-style file tree.
        EmptyView()
    }
}

/// Opens files from the AgentOS filesystem in the user's default host app.
/// Replaces the legacy VMFileOpener that shelled out via the Linux VM.
/// The constructor accepts notes/code app references so the DesktopView
/// call site (which routes .md files to notes, code files to the IDE)
/// compiles unchanged.
@MainActor
final class VMFileOpener {
    let vmState: VMState
    weak var notesApp: VMNotesApp?
    weak var codeApp: VMIDEApp?

    init(vmState: VMState, notesApp: VMNotesApp?, codeApp: VMIDEApp?) {
        self.vmState = vmState
        self.notesApp = notesApp
        self.codeApp = codeApp
    }

    /// Open an agent-facing path. Currently hands off to NSWorkspace so
    /// macOS picks the correct default application. Smarter routing
    /// (notes for .md, IDE for .swift) can be added once the full UI is
    /// restored.
    func openFile(path: String) async {
        guard let url = try? AgentOSPaths.hostURL(forAgentPath: path) else { return }
        _ = NSWorkspace.shared.open(url)
    }

    /// Legacy overload retained for callers that hold a URL already.
    func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}
