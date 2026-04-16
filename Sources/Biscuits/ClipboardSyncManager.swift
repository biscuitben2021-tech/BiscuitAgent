import AppKit
import Combine

/// Bidirectional clipboard sync between the host macOS pasteboard and the VM's internal clipboard.
/// Host clipboard changes take priority over VM changes (user action > agent action).
@MainActor
final class ClipboardSyncManager: ObservableObject {
    @Published var isEnabled: Bool = true {
        didSet {
            if isEnabled { startPolling() } else { stopPolling() }
        }
    }

    private weak var vmState: VMState?
    private var timer: Timer?
    private var lastHostChangeCount: Int = NSPasteboard.general.changeCount
    private var lastVMText: String = ""

    func start(vmState: VMState) {
        self.vmState = vmState
        lastVMText = vmState.session.clipboard.text
        lastHostChangeCount = NSPasteboard.general.changeCount
        startPolling()
    }

    func stop() {
        stopPolling()
    }

    // MARK: - Private

    private func startPolling() {
        stopPolling()
        guard isEnabled else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sync()
            }
        }
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    private func sync() {
        guard let vmState, isEnabled else { return }

        let pasteboard = NSPasteboard.general
        let currentHostCount = pasteboard.changeCount

        // 1. Host → VM: host clipboard changed (user copied something)
        if currentHostCount != lastHostChangeCount {
            lastHostChangeCount = currentHostCount
            if let hostText = pasteboard.string(forType: .string), !hostText.isEmpty {
                vmState.copyToClipboard(hostText, from: "host")
                lastVMText = hostText
            }
            return // Host takes priority — skip VM→Host check this tick
        }

        // 2. VM → Host: agent wrote to VM clipboard
        let vmText = vmState.session.clipboard.text
        if vmText != lastVMText && !vmText.isEmpty {
            lastVMText = vmText
            pasteboard.clearContents()
            pasteboard.setString(vmText, forType: .string)
            lastHostChangeCount = pasteboard.changeCount // Prevent echo
        }
    }
}
