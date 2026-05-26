// AgentOSHealthView.swift — User-facing dashboard showing AgentOS state.
// Location: Sources/Biscuits/v2/
//
// Replaces the old VMReadinessView which was VM-centric (waiting for
// kernel boot, rootfs present, etc.). AgentOS has no VM, so the health
// view focuses on what a user actually needs to see:
//
//   - Is AgentOS ready? (directory exists, sandbox profile written)
//   - Where are my files? (tappable path that reveals in Finder)
//   - How much space is the agent using?
//   - What happens if I hit "Reset"?
//
// Referenced from SettingsView + from a "⚠︎ not ready" banner in
// ContentView when isReady is false.

import SwiftUI
import AppKit

@MainActor
struct AgentOSHealthView: View {
    @EnvironmentObject var vmState: VMState
    @State private var diskUsage: String = "…"
    @State private var sandboxExists: Bool = false
    @State private var rootExists: Bool = false
    @State private var showResetConfirm: Bool = false
    @State private var busy: Bool = false
    /// HIGH fix (deep-bug-hunt): surface errors from destructive operations
    /// instead of silently swallowing them.
    @State private var lastError: String?

    /// Instantiated lazily here rather than injected from AppCoordinator
    /// so this view can be presented from multiple surfaces (settings,
    /// status pill popover, readiness banner) without threading a shared
    /// object through every one. Claude Code's state is cheap to recompute.
    @StateObject private var claudeCode = AgentOSClaudeCodeController()

    private var bridge: LinuxBridge? { vmState.linuxBridge }
    private var rootPath: String { AgentOSPaths.root.path }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let error = lastError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                        Button("Dismiss") { lastError = nil }
                            .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.red.opacity(0.1))
                    .cornerRadius(8)
                }
                header
                statusGrid
                pathsSection
                AgentOSClaudeCodeSection(controller: claudeCode)
                actionsSection
            }
            .padding(24)
        }
        .frame(minWidth: 560, minHeight: 620)
        .task { await refreshStatus() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "cpu.fill")
                .font(.system(size: 28))
                .foregroundStyle(isReady ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Agent")
                    .font(.title2.bold())
                Text(isReady ? "Ready" : "Not ready")
                    .font(.subheadline)
                    .foregroundStyle(isReady ? .green : .orange)
            }
            Spacer()
            Text("v\(AgentOSModule.version)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Status grid

    private var statusGrid: some View {
        VStack(alignment: .leading, spacing: 8) {
            statusRow(label: "Root directory", ok: rootExists,
                      detail: rootExists ? "Provisioned" : "Missing — will be created on first use")
            statusRow(label: "Sandbox profile", ok: sandboxExists,
                      detail: sandboxExists ? "Written" : "Missing — shell will be unsandboxed until fixed")
            statusRow(label: "Shell session", ok: bridge?.shellSession != nil,
                      detail: bridge?.shellSession != nil ? "Active" : "Idle — will start on first command")
            statusRow(label: "Disk usage", ok: true, detail: diskUsage, iconOverride: "externaldrive")
        }
        .padding(16)
        .background(Color(.textBackgroundColor).opacity(0.4))
        .cornerRadius(10)
    }

    private func statusRow(label: String, ok: Bool, detail: String,
                           iconOverride: String? = nil) -> some View {
        HStack(spacing: 10) {
            Image(systemName: iconOverride ?? (ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"))
                .foregroundStyle(iconOverride != nil ? Color.secondary : (ok ? Color.green : Color.orange))
                .frame(width: 18)
            Text(label)
                .font(.subheadline.weight(.medium))
                .frame(width: 140, alignment: .leading)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
    }

    // MARK: Paths

    private var pathsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Location")
                .font(.headline)
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                Text(rootPath)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .truncationMode(.middle)
                Spacer()
                Button("Reveal in Finder") { revealInFinder() }
                    .controlSize(.small)
                Button("Change location…") { changeLocation() }
                    .controlSize(.small)
            }
            .padding(10)
            .background(Color(.textBackgroundColor).opacity(0.4))
            .cornerRadius(8)
            Text("All agent files live under this folder. Nothing outside it can be written. Change location to move AgentOS to a different folder — you'll be asked to pick again on next launch.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Drop the stored root so BiscuitsApp's setup gate re-triggers. The
    /// user sees the setup view again next time the app becomes active.
    /// Existing files on disk stay put — nothing is deleted.
    private func changeLocation() {
        AgentOSPaths.clearRoot()
        // Nudge the window manager so the BiscuitsApp `didBecomeActive`
        // observer re-reads `isConfigured` and re-shows the setup sheet.
        NSApp.deactivate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: Actions

    private var actionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Actions")
                .font(.headline)
            HStack(spacing: 12) {
                Button {
                    Task { await reprovision() }
                } label: {
                    Label("Re-provision", systemImage: "arrow.clockwise")
                }
                .disabled(busy)

                Button {
                    Task { await rewriteSandbox() }
                } label: {
                    Label("Rewrite sandbox profile", systemImage: "lock.shield")
                }
                .disabled(busy)

                Button(role: .destructive) {
                    showResetConfirm = true
                } label: {
                    Label("Reset AgentOS", systemImage: "trash")
                }
                .disabled(busy)
            }
            .controlSize(.regular)

            // HIGH fix (deep-bug-hunt): enumerate ALL categories destroyed,
            // including user-imported files and the credentials vault.
            Text("Reset deletes everything under the AgentOS folder — agent files, branches, shell history, conversations, memory, skills, plans, your imported files in Files/, AND your encrypted credentials vault (Credentials/). The vault's master key is also destroyed, making any backups of the vault permanently undecryptable. The only things that stay are your API keys in the macOS Keychain and your window preferences.")
                .font(.caption)
                .foregroundStyle(.secondary)

            // A small note so users know that deleting the folder manually
            // in Finder is also a fully-supported clean-slate operation,
            // which is exactly what they asked for.
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                Text("Deleting the AgentOS folder in Finder while the app is closed is equivalent to a full reset — the setup screen reappears on next launch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
            .padding(.top, 2)
        }
        .confirmationDialog(
            "Reset AgentOS?",
            isPresented: $showResetConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete everything under \(rootPath)", role: .destructive) {
                Task { await resetAll() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All agent-created files, branches, shell history, conversations, memory graph, skills, plans, backups, your imported files (Files/), AND your encrypted credentials vault will be permanently deleted. The vault's master key will also be destroyed. API keys in the Keychain stay. This cannot be undone.")
        }
    }

    // MARK: State

    private var isReady: Bool { bridge?.isReady == true && rootExists && sandboxExists }

    private func refreshStatus() async {
        let fm = FileManager.default
        rootExists = fm.fileExists(atPath: rootPath)
        sandboxExists = fm.fileExists(atPath: AgentOSPaths.sandboxProfile.path)
        diskUsage = await bridge?.totalSize() ?? "N/A"
    }

    private func revealInFinder() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: rootPath) {
            try? AgentOSBootstrap.provision()
        }
        NSWorkspace.shared.activateFileViewerSelecting([AgentOSPaths.root])
    }

    private func reprovision() async {
        busy = true
        defer { busy = false }
        try? AgentOSBootstrap.provision()
        await refreshStatus()
    }

    private func rewriteSandbox() async {
        busy = true
        defer { busy = false }
        do {
            try FileManager.default.removeItem(at: AgentOSPaths.sandboxProfile)
        } catch {
            // Removal failure is acceptable if the file didn't exist.
            BiscuitsLog.vm.info("Sandbox profile removal: \(error.localizedDescription)")
        }
        do {
            try AgentOSSandbox.ensureProfileWritten()
        } catch {
            lastError = "Sandbox profile rewrite failed: \(error.localizedDescription)"
            BiscuitsLog.vm.error("Sandbox rewrite failed: \(error.localizedDescription)")
        }
        await refreshStatus()
    }

    /// Nuclear option: delete the AgentOS folder AND clear the stored
    /// root path. On next app activation the setup screen reappears.
    /// Users can also achieve this from Finder by deleting the folder
    /// while the app is closed (documented above).
    private func resetAll() async {
        busy = true
        defer { busy = false }
        let fm = FileManager.default
        // HIGH fix (deep-bug-hunt): capture removeItem errors instead of
        // silently swallowing them. Without this, a failed removal leaves
        // the workspace intact but UserDefaults wiped, orphaning the data.
        do {
            try fm.removeItem(at: AgentOSPaths.root)
        } catch {
            lastError = "Reset failed: \(error.localizedDescription). The workspace folder may still exist at \(AgentOSPaths.root.path)."
            BiscuitsLog.vm.error("AgentOS reset failed: \(error.localizedDescription)")
            await refreshStatus()
            return
        }
        AgentOSPaths.clearRoot()
        // Nudge the window so BiscuitsApp's didBecomeActive observer
        // re-reads isConfigured and re-shows the setup sheet.
        NSApp.deactivate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NSApp.activate(ignoringOtherApps: true)
        }
        // Keep the following line so the status row refreshes in the
        // unlikely event the user cancels the deactivate/activate.
        let _ = fm
        await refreshStatus()
    }
}
