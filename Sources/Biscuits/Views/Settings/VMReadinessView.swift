import SwiftUI

/// VM readiness manager panel. Shows image presence, disk status, boot logs,
/// shared folder status, and provides restart/rebuild/reset controls.
struct VMReadinessView: View {
    @ObservedObject var vmState: VMState
    @EnvironmentObject var coordinator: AppCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var bootLogs: [String] = []
    @State private var isRebooting = false
    @State private var isResetting = false
    @State private var showResetConfirmation = false
    @State private var diskInfo = DiskInfo()

    struct DiskInfo {
        var kernelPresent = false
        var rootfsPresent = false
        var rootfsSizeMB: UInt64 = 0
        var sharedFolderPresent = false
        var sharedFolderPath = ""
    }

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("VM Readiness")
                        .font(.headline)
                    Text("Linux virtual machine status and controls")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
            }
            .padding()

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // VM Status
                    statusSection

                    Divider()

                    // Boot Assets
                    assetsSection

                    Divider()

                    // Shared Folder
                    sharedFolderSection

                    Divider()

                    // Boot Logs
                    logsSection

                    Divider()

                    // Controls
                    controlsSection
                }
                .padding()
            }
        }
        .frame(width: 500, height: 520)
        .task { refreshDiskInfo() }
        .alert("Reset Agent Environment?", isPresented: $showResetConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Reset", role: .destructive) {
                performReset()
            }
        } message: {
            Text("This will factory-reset the Linux VM. All installed packages and in-VM files (except /workspace) will be lost. Files in your workspace folder are safe.")
        }
    }

    // MARK: - Status Section

    @ViewBuilder
    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Status")

            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(vmStatusColor.opacity(0.15))
                        .frame(width: 40, height: 40)
                    Image(systemName: vmStatusIcon)
                        .font(.system(size: 18))
                        .foregroundColor(vmStatusColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(vmStatusLabel)
                        .font(.system(size: 14, weight: .semibold))
                    Text(vmStatusDetail)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }

                Spacer()
            }
        }
    }

    private var vmStatusColor: Color {
        if let bridge = vmState.linuxBridge {
            if bridge.isReady { return .green }
            if bridge.isBooting { return .orange }
        }
        return .secondary
    }

    private var vmStatusIcon: String {
        if let bridge = vmState.linuxBridge {
            if bridge.isReady { return "checkmark.circle.fill" }
            if bridge.isBooting { return "arrow.triangle.2.circlepath" }
        }
        return "stop.circle"
    }

    private var vmStatusLabel: String {
        if let bridge = vmState.linuxBridge {
            if bridge.isReady { return "Running" }
            if bridge.isBooting { return "Booting..." }
            return "Stopped"
        }
        return "Not Initialized"
    }

    private var vmStatusDetail: String {
        if let bridge = vmState.linuxBridge {
            if bridge.isReady { return "Alpine Linux VM is running and accepting commands" }
            if bridge.isBooting { return "VM is starting up, please wait" }
            return "VM will auto-start on first use"
        }
        return "LinuxBridge not available"
    }

    // MARK: - Assets Section

    @ViewBuilder
    private var assetsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Boot Assets")

            assetRow("Kernel (vmlinuz)", present: diskInfo.kernelPresent, detail: diskInfo.kernelPresent ? "Present" : "Missing")
            assetRow("Root FS (rootfs.img)", present: diskInfo.rootfsPresent,
                     detail: diskInfo.rootfsPresent ? "\(diskInfo.rootfsSizeMB) MB" : "Missing")
        }
    }

    @ViewBuilder
    private func assetRow(_ label: String, present: Bool, detail: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: present ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundColor(present ? .green : .red)
                .frame(width: 16)
            Text(label)
                .font(.system(size: 13))
            Spacer()
            Text(detail)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Shared Folder Section

    @ViewBuilder
    private var sharedFolderSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Shared Folder")

            HStack(spacing: 8) {
                Image(systemName: diskInfo.sharedFolderPresent ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(diskInfo.sharedFolderPresent ? .green : .orange)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(diskInfo.sharedFolderPresent ? "Mounted" : "Not created yet")
                        .font(.system(size: 13))
                    if !diskInfo.sharedFolderPath.isEmpty {
                        Text(diskInfo.sharedFolderPath)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
                if diskInfo.sharedFolderPresent {
                    Button("Reveal") {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: diskInfo.sharedFolderPath)
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: - Logs Section

    @ViewBuilder
    private var logsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionHeader("Boot Log")
                Spacer()
                if !bootLogs.isEmpty {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(bootLogs.joined(separator: "\n"), forType: .string)
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                }
            }

            if bootLogs.isEmpty {
                Text("No boot logs available. Boot the VM to see logs.")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(bootLogs.suffix(50).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(8)
                }
                .frame(height: 100)
                .background(Color(nsColor: .controlBackgroundColor))
                .cornerRadius(6)
            }
        }
    }

    // MARK: - Controls Section

    @ViewBuilder
    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Controls")

            HStack(spacing: 12) {
                Button(action: bootVM) {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                        Text("Boot")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(vmState.linuxBridge?.isReady == true || vmState.linuxBridge?.isBooting == true)

                Button(action: restartVM) {
                    HStack(spacing: 4) {
                        if isRebooting {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text("Restart")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isRebooting || isResetting || vmState.linuxBridge == nil)

                Button(action: { showResetConfirmation = true }) {
                    HStack(spacing: 4) {
                        if isResetting {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.counterclockwise.circle")
                        }
                        Text("Reset Environment")
                    }
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .disabled(isResetting || isRebooting || vmState.linuxVM == nil)

                Spacer()

                Button("Refresh") { refreshDiskInfo() }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Actions

    private func bootVM() {
        guard let bridge = vmState.linuxBridge else { return }
        Task {
            try? await bridge.ensureRunning()
            refreshDiskInfo()
        }
    }

    private func restartVM() {
        guard let bridge = vmState.linuxBridge else { return }
        isRebooting = true
        // BUG FIX: hop to MainActor for @State mutation + refreshDiskInfo,
        // which touches FileManager and should also run on the main actor.
        Task { @MainActor in
            // BUG FIX (BH1 audit): same defer hardening as performReset() —
            // guarantee `isRebooting` clears even if a future throw is
            // introduced or the Task is cancelled mid-sleep. Previously a
            // future-introduced `try` inside this Task could skip the manual
            // reset and permanently disable the Restart button.
            defer {
                isRebooting = false
                refreshDiskInfo()
            }
            _ = await bridge.exec("reboot")
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            try? await bridge.ensureRunning()
        }
    }

    private func performReset() {
        isResetting = true
        Task { @MainActor in
            // BUG FIX (BH1 audit): guarantee `isResetting` is cleared even if
            // any path inside this Task throws or the Task is cancelled
            // mid-flight. Previously the manual `isResetting = false` lived
            // after the do/catch — safe in the happy + caught-throw paths but
            // not robust under future refactor (e.g. if a `try` is added
            // outside the catch). `defer` survives Task cancellation too,
            // so a stuck `true` cannot permanently disable the Reset button.
            defer {
                isResetting = false
                refreshDiskInfo()
            }
            do {
                try await coordinator.resetAgentEnvironment()
            } catch {
                BiscuitsLog.vm.error(
                    "VMReadinessView: reset failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private func refreshDiskInfo() {
        let vmDir = BiscuitsStorage.directory(named: "v2/LinuxVM")
        let sharedDir = BiscuitsStorage.directory(named: "v2/LinuxTransfer")
        let fm = FileManager.default

        let kernelPath = vmDir.appendingPathComponent("vmlinuz")
        let rootfsPath = vmDir.appendingPathComponent("rootfs.img")

        diskInfo.kernelPresent = fm.fileExists(atPath: kernelPath.path)
        diskInfo.rootfsPresent = fm.fileExists(atPath: rootfsPath.path)

        if diskInfo.rootfsPresent {
            let attrs = try? fm.attributesOfItem(atPath: rootfsPath.path)
            diskInfo.rootfsSizeMB = ((attrs?[.size] as? UInt64) ?? 0) / (1024 * 1024)
        }

        diskInfo.sharedFolderPresent = fm.fileExists(atPath: sharedDir.path)
        diskInfo.sharedFolderPath = sharedDir.path
    }

    // MARK: - Helpers

    @ViewBuilder
    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption)
            .foregroundColor(.secondary)
            .textCase(.uppercase)
    }
}
