// OS.swift — Linux Virtual Machine Integration for Biscuits
// Uses Apple Virtualization.framework to run a real Linux (Alpine) inside the app.
// The AI agent controls it via MCP tools. Users see everything in a real terminal.
// Users only need an API key — no MCP server connection required.

import Foundation
import SwiftUI
import Virtualization
import UniformTypeIdentifiers
#if canImport(Darwin)
import Darwin
#endif

// MARK: - 1. Linux VM State

enum LinuxVMStatus: String, Equatable {
    case stopped, preparing, booting, running, shuttingDown, error
    var display: String {
        switch self {
        case .stopped: return "Stopped"
        case .preparing: return "Preparing..."
        case .booting: return "Booting..."
        case .running: return "Running"
        case .shuttingDown: return "Shutting down..."
        case .error: return "Error"
        }
    }
}

// MARK: - 2. Linux VM Delegate

final class LinuxVMDelegate: NSObject, VZVirtualMachineDelegate {
    var onStop: (@Sendable () -> Void)?
    var onError: (@Sendable (Error) -> Void)?

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        onStop?()
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        onError?(error)
    }
}

// MARK: - 3. Linux VM Core

/// Manages the Virtualization.framework VM on the main thread (required by Apple).
/// All serial I/O and command execution is coordinated here.
/// Uses a marker-based protocol to reliably detect command output boundaries.
@MainActor
final class LinuxVM: ObservableObject {
    // VM
    private var vm: VZVirtualMachine?
    private let delegate = LinuxVMDelegate()
    private var serialInput: FileHandle?
    private var serialOutput: FileHandle?
    private var readSource: DispatchSourceRead?

    // State — all @Published, safe on MainActor
    @Published var status: LinuxVMStatus = .stopped
    @Published var outputBuffer: [String] = []
    @Published var errorMessage: String?

    private let maxOutputLines = 2000
    let vmDirectory: URL
    private let sharedDirectory: URL

    // Command execution — serialized queue prevents concurrent collision
    private var commandContinuation: CheckedContinuation<(stdout: String, exitCode: Int), Never>?
    private var commandOutputAccumulator = ""
    private var isCapturing = false
    private var pendingCommands: [(command: String, timeout: Int, continuation: CheckedContinuation<(stdout: String, exitCode: Int), Never>)] = []
    private var isExecutingCommand = false

    init(sharedDirectory: URL) {
        // Check bundle first (self-contained .app), then fall back to Application Support
        if let bundledVM = Bundle.main.resourceURL?.appendingPathComponent("LinuxVM"),
           FileManager.default.fileExists(atPath: bundledVM.appendingPathComponent("vmlinuz").path),
           FileManager.default.fileExists(atPath: bundledVM.appendingPathComponent("rootfs.img").path) {
            self.vmDirectory = bundledVM
            BiscuitsLog.vm.info("LinuxVM: using bundled VM images at \(bundledVM.path)")
        } else {
            let appSupportDir = BiscuitsStorage.directory(named: "v2/LinuxVM")
            self.vmDirectory = appSupportDir
            BiscuitsLog.vm.info("LinuxVM: using Application Support VM images at \(appSupportDir.path)")
        }
        self.sharedDirectory = sharedDirectory

        delegate.onStop = { [weak self] in
            Task { @MainActor in self?.status = .stopped }
        }
        delegate.onError = { [weak self] error in
            Task { @MainActor in
                self?.status = .error
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Boot

    func boot() async throws {
        guard status == .stopped || status == .error else { return }
        status = .booting

        let kernelPath = vmDirectory.appendingPathComponent("vmlinuz")
        let initrdPath = vmDirectory.appendingPathComponent("initrd.img")
        let rootFSPath = vmDirectory.appendingPathComponent("rootfs.img")

        guard FileManager.default.fileExists(atPath: kernelPath.path),
              FileManager.default.fileExists(atPath: rootFSPath.path) else {
            status = .error
            errorMessage = "Boot images not found at \(vmDirectory.path). Place vmlinuz and rootfs.img there."
            throw LinuxVMError.missingBootImages
        }

        // VM configuration
        let config = VZVirtualMachineConfiguration()

        // Boot loader
        let bootLoader = VZLinuxBootLoader(kernelURL: kernelPath)
        bootLoader.commandLine = "console=hvc0 root=/dev/vda rw quiet"
        if FileManager.default.fileExists(atPath: initrdPath.path) {
            bootLoader.initialRamdiskURL = initrdPath
        }
        config.bootLoader = bootLoader

        // CPU & Memory
        config.cpuCount = max(VZVirtualMachineConfiguration.minimumAllowedCPUCount, 2)
        config.memorySize = max(VZVirtualMachineConfiguration.minimumAllowedMemorySize, 256 * 1024 * 1024)

        // Storage — root filesystem
        let rootFSAttachment = try VZDiskImageStorageDeviceAttachment(url: rootFSPath, readOnly: false)
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: rootFSAttachment)]

        // Network — NAT for package installs
        let networkConfig = VZVirtioNetworkDeviceConfiguration()
        networkConfig.attachment = VZNATNetworkDeviceAttachment()
        config.networkDevices = [networkConfig]

        // Serial console via pipes
        // inputPipe: host writes -> VM reads (host writes to inputPipe.fileHandleForWriting, VM reads from inputPipe.fileHandleForReading)
        // outputPipe: VM writes -> host reads (VM writes to outputPipe.fileHandleForWriting, host reads from outputPipe.fileHandleForReading)
        let inputPipe = Pipe()   // Host -> VM
        let outputPipe = Pipe()  // VM -> Host

        let serialPort = VZVirtioConsoleDeviceSerialPortConfiguration()
        serialPort.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: inputPipe.fileHandleForReading,   // VM reads from here
            fileHandleForWriting: outputPipe.fileHandleForWriting   // VM writes to here
        )
        config.serialPorts = [serialPort]

        self.serialInput = inputPipe.fileHandleForWriting     // Host writes here -> VM
        self.serialOutput = outputPipe.fileHandleForReading   // Host reads here <- VM

        // Shared directory (host <-> guest file sharing)
        if #available(macOS 14.0, *) {
            let shareConfig = VZVirtioFileSystemDeviceConfiguration(tag: "shared")
            shareConfig.share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: sharedDirectory, readOnly: false)
            )
            config.directorySharingDevices = [shareConfig]
        }

        // Entropy
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        try config.validate()

        // Create and start VM — must be on main thread (we are @MainActor)
        let virtualMachine = VZVirtualMachine(configuration: config)
        virtualMachine.delegate = delegate
        self.vm = virtualMachine

        startReadingSerial()

        try await virtualMachine.start()
        status = .running

        // Wait for boot, then setup environment
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        await setupGuestEnvironment()
    }

    // MARK: - Serial I/O

    private func startReadingSerial() {
        guard let output = serialOutput else { return }

        output.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }

            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let lines = text.components(separatedBy: .newlines)
                for line in lines where !line.isEmpty {
                    self.outputBuffer.append(line)
                }
                if self.outputBuffer.count > self.maxOutputLines {
                    self.outputBuffer.removeFirst(self.outputBuffer.count - self.maxOutputLines)
                }

                // Check for command markers if capturing
                if self.isCapturing {
                    self.commandOutputAccumulator += text
                    self.checkForCommandCompletion()
                }
            }
        }
    }

    private func checkForCommandCompletion() {
        guard isCapturing else { return }
        guard let range = commandOutputAccumulator.range(of: "<<EXIT:") else { return }

        let afterMarker = commandOutputAccumulator[range.upperBound...]
        guard let endRange = afterMarker.range(of: ">>") else { return }

        let codeStr = String(afterMarker[afterMarker.startIndex..<endRange.lowerBound])
        let exitCode = Int(codeStr) ?? -1

        // Extract output between START and EXIT markers
        var stdout = commandOutputAccumulator
        if let startRange = stdout.range(of: "<<START>>\n") {
            stdout = String(stdout[startRange.upperBound...])
        }
        if let exitRange = stdout.range(of: "\n<<EXIT:") ?? stdout.range(of: "<<EXIT:") {
            stdout = String(stdout[..<exitRange.lowerBound])
        }

        isCapturing = false
        commandOutputAccumulator = ""
        commandContinuation?.resume(returning: (
            stdout: stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            exitCode: exitCode
        ))
        commandContinuation = nil
        isExecutingCommand = false
        drainCommandQueue()
    }

    private func writeToSerial(_ text: String) {
        guard let input = serialInput, let data = text.data(using: .utf8) else { return }
        input.write(data)
    }

    // MARK: - Command Execution (Serialized Queue)

    /// Execute a command in the VM. Commands are queued and run one at a time to prevent
    /// marker collision. This is safe to call concurrently from multiple tools.
    func runCommand(_ command: String, timeout: Int = 30) async -> (stdout: String, exitCode: Int) {
        guard status == .running else {
            return (stdout: "Error: VM is not running (status: \(status.rawValue))", exitCode: -1)
        }

        return await withCheckedContinuation { continuation in
            pendingCommands.append((command: command, timeout: timeout, continuation: continuation))
            drainCommandQueue()
        }
    }

    private func drainCommandQueue() {
        guard !isExecutingCommand, let next = pendingCommands.first else { return }
        pendingCommands.removeFirst()
        isExecutingCommand = true

        let wrapped = "echo '<<START>>' ; \(next.command) 2>&1 ; echo '<<EXIT:'$?'>>'\n"
        commandContinuation = next.continuation
        commandOutputAccumulator = ""
        isCapturing = true
        writeToSerial(wrapped)

        // Timeout safety
        let timeoutSec = next.timeout
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSec) * 1_000_000_000)
            guard let self = self, self.isCapturing else { return }
            self.isCapturing = false
            let partial = self.commandOutputAccumulator
            self.commandOutputAccumulator = ""
            self.commandContinuation?.resume(returning: (
                stdout: partial.isEmpty ? "Command timed out after \(timeoutSec)s" : partial,
                exitCode: -1
            ))
            self.commandContinuation = nil
            self.isExecutingCommand = false
            self.drainCommandQueue()
        }
    }

    func sendInput(_ text: String) {
        writeToSerial(text)
    }

    // MARK: - Guest Setup

    private func setupGuestEnvironment() async {
        _ = await runCommand("mkdir -p /mnt/shared", timeout: 5)
        if #available(macOS 14.0, *) {
            _ = await runCommand("mount -t virtiofs shared /mnt/shared 2>/dev/null || true", timeout: 5)
        }
        _ = await runCommand("export PS1='biscuits# '", timeout: 5)
        _ = await runCommand("export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", timeout: 5)
        _ = await runCommand("clear", timeout: 5)
    }

    // MARK: - Shutdown

    func shutdown() async {
        guard let vm = vm, status == .running else { return }
        status = .shuttingDown
        _ = await runCommand("poweroff", timeout: 5)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        if status != .stopped {
            try? vm.requestStop()
            status = .stopped
        }
        serialOutput?.readabilityHandler = nil
        readSource?.cancel()
        readSource = nil
        serialInput = nil
        serialOutput = nil
        self.vm = nil
    }

    var isRunning: Bool { status == .running }
}

enum LinuxVMError: LocalizedError {
    case missingBootImages, vmNotRunning, commandFailed(String), timeout
    var errorDescription: String? {
        switch self {
        case .missingBootImages: return "Linux boot images not found."
        case .vmNotRunning: return "Linux VM is not running."
        case .commandFailed(let msg): return "Command failed: \(msg)"
        case .timeout: return "Command timed out."
        }
    }
}

// MARK: - 4. Linux Boot Manager

@MainActor
final class LinuxBootManager: ObservableObject {
    @Published var isReady = false
    @Published var statusMessage = ""

    let vmDirectory: URL
    private let fm = FileManager.default

    init() {
        // Check bundle first (self-contained .app), then fall back to Application Support
        if let bundledVM = Bundle.main.resourceURL?.appendingPathComponent("LinuxVM"),
           FileManager.default.fileExists(atPath: bundledVM.appendingPathComponent("vmlinuz").path),
           FileManager.default.fileExists(atPath: bundledVM.appendingPathComponent("rootfs.img").path) {
            self.vmDirectory = bundledVM
            BiscuitsLog.vm.info("LinuxBootManager: using bundled VM images at \(bundledVM.path)")
        } else {
            let appSupportDir = BiscuitsStorage.directory(named: "v2/LinuxVM")
            self.vmDirectory = appSupportDir
            BiscuitsLog.vm.info("LinuxBootManager: using Application Support VM images at \(appSupportDir.path)")
        }
        try? fm.createDirectory(at: vmDirectory, withIntermediateDirectories: true)
        checkReady()
    }

    var kernelPath: URL { vmDirectory.appendingPathComponent("vmlinuz") }
    var initrdPath: URL { vmDirectory.appendingPathComponent("initrd.img") }
    var rootFSPath: URL { vmDirectory.appendingPathComponent("rootfs.img") }

    func checkReady() {
        isReady = fm.fileExists(atPath: kernelPath.path) && fm.fileExists(atPath: rootFSPath.path)
    }

    func createRootFS(sizeMB: Int = 2048) throws {
        let path = rootFSPath.path
        guard !fm.fileExists(atPath: path) else { return }
        statusMessage = "Creating \(sizeMB)MB disk image..."
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/dd")
        process.arguments = ["if=/dev/zero", "of=\(path)", "bs=1m", "count=0", "seek=\(sizeMB)"]
        try process.run()
        process.waitUntilExit()
        statusMessage = "Disk image created."
        checkReady()
    }

    func prepareBootImages() -> String {
        var msgs: [String] = []
        if !fm.fileExists(atPath: kernelPath.path) {
            msgs.append("Missing: vmlinuz (Linux kernel for arm64)")
            msgs.append("  Place at: \(kernelPath.path)")
            msgs.append("  Download from: https://alpinelinux.org/downloads/ (Virtual, aarch64)")
        }
        if !fm.fileExists(atPath: rootFSPath.path) {
            msgs.append("Missing: rootfs.img (Root filesystem disk image)")
            msgs.append("  Place at: \(rootFSPath.path)")
        }
        if msgs.isEmpty {
            msgs.append("Boot images ready at \(vmDirectory.path)")
        }
        checkReady()
        return msgs.joined(separator: "\n")
    }
}

// MARK: - 5. VMFileSystem Extension — Binary Data Support

extension VMFileSystem {
    /// Write raw binary data to the sandboxed filesystem.
    func writeData(_ path: String, data: Data) async throws {
        // We access `root` which is a `let` property — safe from any isolation context via nonisolated access.
        let cleaned = path.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        guard !cleaned.isEmpty else { throw VMFileSystemError.invalidPath(path) }
        let resolved = root.appendingPathComponent(cleaned).standardizedFileURL
        guard resolved.path.hasPrefix(root.path) else { throw VMFileSystemError.pathEscapesSandbox(path) }
        guard data.count <= 10_485_760 else { throw VMFileSystemError.fileTooLarge }
        let parent = resolved.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try data.write(to: resolved, options: .atomic)
    }

    /// Read raw binary data from the sandboxed filesystem.
    func readData(_ path: String) async throws -> Data {
        let cleaned = path.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        guard !cleaned.isEmpty else { throw VMFileSystemError.invalidPath(path) }
        let resolved = root.appendingPathComponent(cleaned).standardizedFileURL
        guard resolved.path.hasPrefix(root.path) else { throw VMFileSystemError.pathEscapesSandbox(path) }
        guard FileManager.default.fileExists(atPath: resolved.path) else { throw VMFileSystemError.fileNotFound(path) }
        return try Data(contentsOf: resolved)
    }
}

// MARK: - 6. VMLinuxApp — MCP Tool Provider

@MainActor
final class VMLinuxApp: VMApp, ObservableObject {
    let descriptor: VMAppDescriptor
    let vmState: VMState
    let linuxVM: LinuxVM
    let bootManager: LinuxBootManager
    weak var terminalApp: VMTerminalApp?

    @Published var isBooted = false

    init(vmState: VMState, linuxVM: LinuxVM, bootManager: LinuxBootManager) {
        self.descriptor = VMAppDescriptor(
            id: "linux",
            name: "Linux",
            systemImage: "desktopcomputer",
            colorHex: "#E95420",
            category: .system,
            defaultWindowSize: VMWindowFrame(x: 60, y: 40, width: 720, height: 480)
        )
        self.vmState = vmState
        self.linuxVM = linuxVM
        self.bootManager = bootManager
    }

    var appID: String { descriptor.id }

    func onOpen(windowID: UUID) {
        if bootManager.isReady && !linuxVM.isRunning {
            Task {
                try? await linuxVM.boot()
                isBooted = linuxVM.isRunning
            }
        }
    }

    func readableState() -> String {
        var parts = ["Linux VM: \(linuxVM.status.display)"]
        if linuxVM.isRunning {
            parts.append("Recent output:")
            parts.append(contentsOf: linuxVM.outputBuffer.suffix(20))
        } else if !bootManager.isReady {
            parts.append("Boot images not found. Place vmlinuz and rootfs.img in:")
            parts.append(bootManager.vmDirectory.path)
        }
        return parts.joined(separator: "\n")
    }

    // MARK: - MCP Tool Definitions

    var providedToolNames: [String] {
        [
            "linux_exec", "linux_exec_background", "linux_kill",
            "linux_install",
            "linux_fs_read", "linux_fs_write", "linux_fs_list",
            "linux_fs_upload", "linux_fs_download",
            "linux_ps", "linux_net_curl", "linux_env_set",
            "linux_status", "linux_boot"
        ]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "linux_exec",
                description: "Execute any shell command in the Linux VM. Returns stdout/stderr and exit code. The VM runs Alpine Linux with full package management.",
                schema: h.schema(properties: [
                    "command": h.stringProp("Shell command to execute (e.g., 'ls -la /home', 'python3 script.py')"),
                    "timeout": h.intProp("Timeout in seconds (default: 30, max: 300)")
                ], required: ["command"]), format: format),

            h.tool(name: "linux_exec_background",
                description: "Run a long-running process in the background (e.g., a web server). Returns the PID.",
                schema: h.schema(properties: [
                    "command": h.stringProp("Command to run in background")
                ], required: ["command"]), format: format),

            h.tool(name: "linux_kill",
                description: "Kill a running process by PID.",
                schema: h.schema(properties: [
                    "pid": h.intProp("Process ID to kill"),
                    "signal": h.stringProp("Signal (default: TERM). Use KILL for force kill.")
                ], required: ["pid"]), format: format),

            h.tool(name: "linux_install",
                description: "Install packages using the system package manager (apk for Alpine). Example: 'python3 nodejs npm gcc'",
                schema: h.schema(properties: [
                    "package": h.stringProp("Package name(s) separated by spaces")
                ], required: ["package"]), format: format),

            h.tool(name: "linux_fs_read",
                description: "Read a file from the Linux filesystem.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Absolute path of the file")
                ], required: ["path"]), format: format),

            h.tool(name: "linux_fs_write",
                description: "Write content to a file in the Linux filesystem. Creates parent directories automatically.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Absolute path for the file"),
                    "content": h.stringProp("File content")
                ], required: ["path", "content"]), format: format),

            h.tool(name: "linux_fs_list",
                description: "List directory contents with permissions, size, and date.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Directory path (default: /home)")
                ]), format: format),

            h.tool(name: "linux_fs_upload",
                description: "Copy a file from the shared folder (/mnt/shared, mapped to Biscuits downloads/) into the Linux filesystem.",
                schema: h.schema(properties: [
                    "source": h.stringProp("Filename in /mnt/shared/"),
                    "destination": h.stringProp("Destination path in Linux")
                ], required: ["source", "destination"]), format: format),

            h.tool(name: "linux_fs_download",
                description: "Copy a file from the Linux filesystem to the shared folder, making it visible in Biscuits Files app.",
                schema: h.schema(properties: [
                    "source": h.stringProp("Source path in Linux"),
                    "destination": h.stringProp("Filename for /mnt/shared/")
                ], required: ["source", "destination"]), format: format),

            h.tool(name: "linux_ps",
                description: "List running processes in the Linux VM.",
                schema: h.schema(properties: [:]), format: format),

            h.tool(name: "linux_net_curl",
                description: "Make an HTTP request from within the Linux VM (curl must be installed or will be auto-installed).",
                schema: h.schema(properties: [
                    "url": h.stringProp("URL to request"),
                    "method": h.stringProp("HTTP method (default: GET)"),
                    "data": h.stringProp("Request body for POST/PUT")
                ], required: ["url"]), format: format),

            h.tool(name: "linux_env_set",
                description: "Set an environment variable in the current Linux session.",
                schema: h.schema(properties: [
                    "name": h.stringProp("Variable name"),
                    "value": h.stringProp("Variable value")
                ], required: ["name", "value"]), format: format),

            h.tool(name: "linux_status",
                description: "Get Linux VM status: uptime, memory, disk usage, process count, and shared directory info.",
                schema: h.schema(properties: [:]), format: format),

            h.tool(name: "linux_boot",
                description: "Boot, reboot, or shutdown the Linux VM.",
                schema: h.schema(properties: [
                    "action": h.stringProp("'boot', 'reboot', or 'shutdown'")
                ], required: ["action"]), format: format),
        ]
    }

    // MARK: - Tool Execution

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id

        if call.name == "linux_boot" { return await executeBoot(call) }

        // Auto-boot if needed
        if !linuxVM.isRunning {
            if bootManager.isReady {
                do {
                    try await linuxVM.boot()
                    isBooted = true
                } catch {
                    return err(id, "Failed to boot Linux VM: \(error.localizedDescription)")
                }
            } else {
                return ToolResultPayload(toolCallID: id, content: """
                    Linux VM is not set up yet. To get started:
                    1. Download Alpine Linux (Virtual, aarch64) from https://alpinelinux.org/downloads/
                    2. Extract the kernel (vmlinuz-virt) and rename it to 'vmlinuz'
                    3. Create or download a root filesystem disk image as 'rootfs.img'
                    4. Place both files in: \(bootManager.vmDirectory.path)
                    5. Try your command again — the VM will auto-boot.

                    Use linux_status for current state, or linux_boot action='boot' after placing the files.
                    """, isError: true)
            }
        }

        switch call.name {
        case "linux_exec": return await executeExec(call)
        case "linux_exec_background": return await executeExecBackground(call)
        case "linux_kill": return await executeKill(call)
        case "linux_install": return await executeInstall(call)
        case "linux_fs_read": return await executeFSRead(call)
        case "linux_fs_write": return await executeFSWrite(call)
        case "linux_fs_list": return await executeFSList(call)
        case "linux_fs_upload": return await executeFSUpload(call)
        case "linux_fs_download": return await executeFSDownload(call)
        case "linux_ps": return await executePS(call)
        case "linux_net_curl": return await executeCurl(call)
        case "linux_env_set": return await executeEnvSet(call)
        case "linux_status": return await executeStatus(call)
        default: return err(id, "Unknown tool: \(call.name)")
        }
    }

    // MARK: - Tool Implementations

    private func executeExec(_ call: ToolCall) async -> ToolResultPayload {
        guard let cmd = call.arguments["command"]?.stringValue else { return err(call.id, "Missing command") }
        let timeout = min(call.arguments["timeout"]?.intValue ?? 30, 300)
        vmState.updateAgentStatus(.working, task: "Running: \(cmd)", appID: "linux")
        terminalApp?.appendOutput("> \(cmd)", kind: .input)
        let result = await linuxVM.runCommand(cmd, timeout: timeout)
        terminalApp?.appendOutput(result.stdout, kind: result.exitCode == 0 ? .output : .error)
        vmState.logActivity(.toolCalled, appID: "linux", title: "exec: \(cmd)", detail: String(result.stdout.prefix(200)))
        return ToolResultPayload(toolCallID: call.id,
            content: result.exitCode != 0 ? "Exit code \(result.exitCode):\n\(result.stdout)" : result.stdout,
            isError: result.exitCode != 0)
    }

    private func executeExecBackground(_ call: ToolCall) async -> ToolResultPayload {
        guard let cmd = call.arguments["command"]?.stringValue else { return err(call.id, "Missing command") }
        vmState.updateAgentStatus(.working, task: "Starting: \(cmd)", appID: "linux")
        terminalApp?.appendOutput("> nohup \(cmd) &", kind: .input)
        let result = await linuxVM.runCommand("nohup \(cmd) > /tmp/bg_$$.log 2>&1 & echo $!", timeout: 5)
        let pid = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        terminalApp?.appendOutput("PID: \(pid)", kind: .system)
        return ok(call.id, "Background process started, PID: \(pid)")
    }

    private func executeKill(_ call: ToolCall) async -> ToolResultPayload {
        guard let pid = call.arguments["pid"]?.intValue else { return err(call.id, "Missing pid") }
        let sig = call.arguments["signal"]?.stringValue ?? "TERM"
        let result = await linuxVM.runCommand("kill -\(sig) \(pid)", timeout: 5)
        return ok(call.id, result.exitCode == 0 ? "Killed process \(pid)" : result.stdout)
    }

    private func executeInstall(_ call: ToolCall) async -> ToolResultPayload {
        guard let pkg = call.arguments["package"]?.stringValue else { return err(call.id, "Missing package") }
        vmState.updateAgentStatus(.working, task: "Installing \(pkg)", appID: "linux")
        terminalApp?.appendOutput("> apk add \(pkg)", kind: .input)
        var result = await linuxVM.runCommand("apk add --no-cache \(pkg)", timeout: 120)
        if result.exitCode != 0 {
            result = await linuxVM.runCommand("apt-get update -qq && apt-get install -y -qq \(pkg)", timeout: 120)
        }
        terminalApp?.appendOutput(result.stdout, kind: result.exitCode == 0 ? .output : .error)
        return result.exitCode == 0 ? ok(call.id, "Installed \(pkg)") :
            ToolResultPayload(toolCallID: call.id, content: "Install failed:\n\(result.stdout)", isError: true)
    }

    private func executeFSRead(_ call: ToolCall) async -> ToolResultPayload {
        guard let path = call.arguments["path"]?.stringValue else { return err(call.id, "Missing path") }
        let result = await linuxVM.runCommand("cat '\(path.replacingOccurrences(of: "'", with: "'\\''"))'", timeout: 10)
        return result.exitCode == 0 ? ok(call.id, result.stdout) : err(call.id, "Cannot read: \(path)")
    }

    private func executeFSWrite(_ call: ToolCall) async -> ToolResultPayload {
        guard let path = call.arguments["path"]?.stringValue,
              let content = call.arguments["content"]?.stringValue else { return err(call.id, "Missing path or content") }
        vmState.updateAgentStatus(.writing, task: "Writing \(path)", appID: "linux", file: path)
        let safePath = path.replacingOccurrences(of: "'", with: "'\\''")
        let dir = (path as NSString).deletingLastPathComponent
        _ = await linuxVM.runCommand("mkdir -p '\(dir)'", timeout: 5)

        let data = Data(content.utf8)
        if data.count < 60_000 {
            // Small file — single base64 command
            let b64 = data.base64EncodedString()
            let result = await linuxVM.runCommand("echo '\(b64)' | base64 -d > '\(safePath)'", timeout: 10)
            if result.exitCode != 0 { return err(call.id, "Write failed: \(result.stdout)") }
        } else {
            // Large file — write in chunks to avoid shell argument length limits
            _ = await linuxVM.runCommand("rm -f '\(safePath)' && touch '\(safePath)'", timeout: 5)
            let chunkSize = 48_000 // ~64KB after base64 encoding, well under shell limits
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunkSize, data.count)
                let chunk = data[offset..<end].base64EncodedString()
                let result = await linuxVM.runCommand("echo '\(chunk)' | base64 -d >> '\(safePath)'", timeout: 10)
                if result.exitCode != 0 { return err(call.id, "Write failed at offset \(offset): \(result.stdout)") }
                offset = end
            }
        }
        vmState.logActivity(.fileCreated, appID: "linux", title: "Created \(path)")
        return ok(call.id, "Written \(content.count) chars to \(path)")
    }

    private func executeFSList(_ call: ToolCall) async -> ToolResultPayload {
        let path = call.arguments["path"]?.stringValue ?? "/home"
        let result = await linuxVM.runCommand("ls -la '\(path)'", timeout: 10)
        return ok(call.id, result.stdout)
    }

    private func executeFSUpload(_ call: ToolCall) async -> ToolResultPayload {
        guard let src = call.arguments["source"]?.stringValue,
              let dst = call.arguments["destination"]?.stringValue else { return err(call.id, "Missing source/destination") }
        _ = await linuxVM.runCommand("mkdir -p '\((dst as NSString).deletingLastPathComponent)'", timeout: 5)
        let result = await linuxVM.runCommand("cp '/mnt/shared/\(src)' '\(dst)'", timeout: 10)
        return result.exitCode == 0 ? ok(call.id, "Copied \(src) -> \(dst)") : err(call.id, result.stdout)
    }

    private func executeFSDownload(_ call: ToolCall) async -> ToolResultPayload {
        guard let src = call.arguments["source"]?.stringValue,
              let dst = call.arguments["destination"]?.stringValue else { return err(call.id, "Missing source/destination") }
        let result = await linuxVM.runCommand("cp '\(src)' '/mnt/shared/\(dst)'", timeout: 10)
        if result.exitCode == 0 {
            vmState.refreshFileTree()
            return ok(call.id, "Downloaded to shared folder as \(dst)")
        }
        return err(call.id, result.stdout)
    }

    private func executePS(_ call: ToolCall) async -> ToolResultPayload {
        let result = await linuxVM.runCommand("ps aux", timeout: 5)
        return ok(call.id, result.stdout)
    }

    private func executeCurl(_ call: ToolCall) async -> ToolResultPayload {
        guard let url = call.arguments["url"]?.stringValue else { return err(call.id, "Missing url") }
        let method = call.arguments["method"]?.stringValue ?? "GET"
        _ = await linuxVM.runCommand("which curl >/dev/null 2>&1 || apk add --no-cache curl >/dev/null 2>&1", timeout: 30)
        var cmd = "curl -s -X \(method)"
        if let d = call.arguments["data"]?.stringValue { cmd += " -d '\(d)' -H 'Content-Type: application/json'" }
        cmd += " '\(url)'"
        let result = await linuxVM.runCommand(cmd, timeout: 30)
        return ok(call.id, result.stdout)
    }

    private func executeEnvSet(_ call: ToolCall) async -> ToolResultPayload {
        guard let name = call.arguments["name"]?.stringValue,
              let value = call.arguments["value"]?.stringValue else { return err(call.id, "Missing name/value") }
        _ = await linuxVM.runCommand("export \(name)='\(value)'", timeout: 5)
        return ok(call.id, "Set \(name)=\(value)")
    }

    private func executeStatus(_ call: ToolCall) async -> ToolResultPayload {
        if !linuxVM.isRunning {
            return ok(call.id, "Linux VM status: \(linuxVM.status.display)\nBoot images: \(bootManager.isReady ? "ready" : "missing")\nImages directory: \(bootManager.vmDirectory.path)")
        }
        let uptime = await linuxVM.runCommand("uptime", timeout: 5)
        let mem = await linuxVM.runCommand("free -m 2>/dev/null || echo 'N/A'", timeout: 5)
        let disk = await linuxVM.runCommand("df -h / 2>/dev/null | tail -1 || echo 'N/A'", timeout: 5)
        let procs = await linuxVM.runCommand("ps aux 2>/dev/null | wc -l || echo '0'", timeout: 5)
        return ok(call.id, """
            VM: \(linuxVM.status.display)
            Uptime: \(uptime.stdout)
            Memory: \(mem.stdout)
            Disk: \(disk.stdout)
            Processes: \(procs.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            Shared: /mnt/shared (mapped to Biscuits downloads/)
            """)
    }

    private func executeBoot(_ call: ToolCall) async -> ToolResultPayload {
        let action = call.arguments["action"]?.stringValue ?? "boot"
        switch action {
        case "boot":
            guard !linuxVM.isRunning else { return ok(call.id, "Already running.") }
            guard bootManager.isReady else { return err(call.id, bootManager.prepareBootImages()) }
            do {
                try await linuxVM.boot()
                isBooted = true
                vmState.logActivity(.appOpened, appID: "linux", title: "Linux VM booted")
                return ok(call.id, "Linux VM booted.")
            } catch { return err(call.id, "Boot failed: \(error.localizedDescription)") }
        case "reboot":
            if linuxVM.isRunning { await linuxVM.shutdown() }
            do {
                try await linuxVM.boot(); isBooted = true
                return ok(call.id, "Rebooted.")
            } catch { return err(call.id, "Reboot failed: \(error.localizedDescription)") }
        case "shutdown":
            guard linuxVM.isRunning else { return ok(call.id, "Already stopped.") }
            await linuxVM.shutdown(); isBooted = false
            vmState.logActivity(.appClosed, appID: "linux", title: "Linux VM shut down")
            return ok(call.id, "Shut down.")
        default: return err(call.id, "Unknown action. Use: boot, reboot, shutdown")
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "linux_exec": return "Linux: \(call.arguments["command"]?.stringValue ?? "")"
        case "linux_install": return "Install: \(call.arguments["package"]?.stringValue ?? "")"
        case "linux_fs_write": return "Write: \(call.arguments["path"]?.stringValue ?? "")"
        case "linux_boot": return "VM: \(call.arguments["action"]?.stringValue ?? "boot")"
        default: return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["linux_fs_read", "linux_fs_list", "linux_ps", "linux_net_curl", "linux_status"].contains(toolName)
    }

    private func ok(_ id: String, _ c: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: c) }
    private func err(_ id: String, _ m: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: "Error: \(m)", isError: true) }
}

// MARK: - 7. Linux Terminal View

struct LinuxTerminalView: View {
    @EnvironmentObject var linuxApp: VMLinuxApp
    @State private var inputText = ""
    @State private var autoScroll = true

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            Divider()

            if linuxApp.linuxVM.status == .stopped && linuxApp.linuxVM.outputBuffer.isEmpty {
                // Empty state — guide the user
                VStack(spacing: 16) {
                    Spacer()
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 44))
                        .foregroundColor(.gray.opacity(0.5))
                    Text("Linux Virtual Machine")
                        .font(.title3.weight(.medium))
                        .foregroundColor(.white.opacity(0.7))

                    if linuxApp.bootManager.isReady {
                        Text("Ready to boot. Click Boot or let the AI start it automatically.")
                            .font(.caption).foregroundColor(.white.opacity(0.4))
                    } else {
                        VStack(spacing: 6) {
                            Text("Setup required — place boot images in:")
                                .font(.caption).foregroundColor(.white.opacity(0.5))
                            Text(linuxApp.bootManager.vmDirectory.path)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.orange.opacity(0.8))
                                .textSelection(.enabled)
                            Text("Need: vmlinuz (kernel) + rootfs.img (disk image)")
                                .font(.caption).foregroundColor(.white.opacity(0.4))
                        }
                        .padding(.horizontal, 20)

                        Button("Open Folder in Finder") {
                            NSWorkspace.shared.open(linuxApp.bootManager.vmDirectory)
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            } else {
                // Terminal output
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(linuxApp.linuxVM.outputBuffer.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundColor(colorForLine(line))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                                    .id(index)
                            }
                        }
                        .padding(8)
                    }
                    .background(Color.black)
                    .onChange(of: linuxApp.linuxVM.outputBuffer.count) { _ in
                        if autoScroll, let last = linuxApp.linuxVM.outputBuffer.indices.last {
                            withAnimation(.easeOut(duration: 0.1)) { proxy.scrollTo(last, anchor: .bottom) }
                        }
                    }
                }
            }

            Divider()
            inputBar
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(linuxApp.linuxVM.status.display)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)

            if let err = linuxApp.linuxVM.errorMessage {
                Text(err).font(.system(size: 10)).foregroundColor(.red).lineLimit(1)
            }

            Spacer()

            if !linuxApp.bootManager.isReady && !linuxApp.linuxVM.isRunning {
                Button("Setup Info") {
                    let msg = linuxApp.bootManager.prepareBootImages()
                    linuxApp.linuxVM.outputBuffer.append(contentsOf: msg.components(separatedBy: "\n"))
                }
                .buttonStyle(.bordered).controlSize(.small)
            }

            if linuxApp.bootManager.isReady && !linuxApp.linuxVM.isRunning {
                Button("Boot") {
                    Task { try? await linuxApp.linuxVM.boot(); linuxApp.isBooted = true }
                }
                .buttonStyle(.bordered).controlSize(.small).tint(.green)
            }

            if linuxApp.linuxVM.isRunning {
                Button("Shutdown") {
                    Task { await linuxApp.linuxVM.shutdown() }
                }
                .buttonStyle(.bordered).controlSize(.small).tint(.red)
            }

            Toggle("Auto-scroll", isOn: $autoScroll)
                .toggleStyle(.checkbox).font(.system(size: 10)).foregroundColor(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color(hex: "#2D2D2D").opacity(0.15))
    }

    private var inputBar: some View {
        HStack(spacing: 6) {
            Text("$").font(.system(size: 12, design: .monospaced)).foregroundColor(.green)
            TextField("Enter command...", text: $inputText)
                .font(.system(size: 12, design: .monospaced))
                .textFieldStyle(.plain)
                .onSubmit { submitCommand() }
                .disabled(!linuxApp.linuxVM.isRunning)
            Button { submitCommand() } label: {
                Image(systemName: "return").font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .disabled(!linuxApp.linuxVM.isRunning || inputText.isEmpty)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.black.opacity(0.8))
    }

    private func submitCommand() {
        guard !inputText.isEmpty, linuxApp.linuxVM.isRunning else { return }
        let cmd = inputText; inputText = ""
        Task { _ = await linuxApp.linuxVM.runCommand(cmd) }
    }

    private var statusColor: Color {
        switch linuxApp.linuxVM.status {
        case .running: return .green
        case .booting, .preparing: return .yellow
        case .error: return .red
        default: return .gray
        }
    }

    private func colorForLine(_ line: String) -> Color {
        if line.hasPrefix(">") || line.hasPrefix("$") || line.hasPrefix("biscuits#") { return .green }
        if line.lowercased().contains("error") || line.lowercased().contains("failed") { return .red }
        if line.lowercased().contains("warning") { return .yellow }
        return .white
    }
}

// MARK: - 8. File Upload — Desktop Drop Zone

struct DesktopDropZone<Content: View>: View {
    /// Files larger than this trigger a confirmation alert before upload.
    /// 100 MB picked because the shared-directory copy path is fast but
    /// users still want a heads-up before a multi-hundred-MB transfer.
    private static var largeFileThreshold: Int64 { 100 * 1024 * 1024 }

    @ViewBuilder let content: () -> Content
    @EnvironmentObject var vmState: VMState
    @EnvironmentObject var workspaceOrganizer: WorkspaceOrganizer
    @Environment(\.dismiss) private var dismiss
    @State private var isTargeted = false
    @State private var uploadFeedback: String?
    @State private var uploadError: String?
    @State private var isExporting = false
    @State private var exportFeedback: String?
    @State private var exportError: String?

    /// Files queued behind a large-file confirmation alert. The small files
    /// in a drop run upload immediately; the large ones wait here until the
    /// user accepts.
    @State private var pendingLargeFiles: [URL] = []
    @State private var showLargeFileAlert = false

    var body: some View {
        ZStack {
            content()

            if isTargeted { dropOverlay }

            // Upload success toast
            if let feedback = uploadFeedback {
                VStack {
                    toast(feedback, icon: "checkmark.circle.fill", color: .green)
                        .padding(.top, 20)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(.easeInOut(duration: 0.3), value: uploadFeedback)
            }

            // Upload error toast
            if let error = uploadError {
                VStack {
                    toast(error, icon: "exclamationmark.triangle.fill", color: .orange)
                        .padding(.top, 20)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(.easeInOut(duration: 0.3), value: uploadError)
            }

            // Export feedback toast
            if let feedback = exportFeedback {
                VStack {
                    toast(feedback, icon: "checkmark.circle.fill", color: .blue)
                        .padding(.top, 62)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(.easeInOut(duration: 0.3), value: exportFeedback)
            }

            // Export error toast
            if let error = exportError {
                VStack {
                    toast(error, icon: "exclamationmark.triangle.fill", color: .orange)
                        .padding(.top, 62)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(.easeInOut(duration: 0.3), value: exportError)
            }

            // Exit button (top-right)
            VStack {
                HStack {
                    Spacer()
                    exitButton
                        .padding(.top, 16)
                        .padding(.trailing, 16)
                }
                Spacer()
            }

            // Upload + Export buttons (bottom-right)
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    VStack(spacing: 10) {
                        exportButton
                        uploadButton
                    }
                    .padding(.trailing, 20).padding(.bottom, 80)
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            handleDrop(providers); return true
        }
        .alert("Upload large file?", isPresented: $showLargeFileAlert) {
            Button("Cancel", role: .cancel) {
                pendingLargeFiles.removeAll()
            }
            Button("Upload") {
                let queued = pendingLargeFiles
                pendingLargeFiles.removeAll()
                Task { @MainActor in await uploadFiles(queued) }
            }
        } message: {
            Text(largeFileAlertMessage)
        }
    }

    private var largeFileAlertMessage: String {
        if pendingLargeFiles.count == 1, let url = pendingLargeFiles.first {
            let size = formattedFileSize(at: url)
            return "“\(url.lastPathComponent)” is \(size). Upload it to the workspace anyway?"
        }
        let total = pendingLargeFiles.reduce(Int64(0)) { $0 + (fileSize(at: $1) ?? 0) }
        let totalStr = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return "\(pendingLargeFiles.count) files exceed 100 MB (\(totalStr) total). Upload them anyway?"
    }

    private var dropOverlay: some View {
        ZStack {
            Color.black.opacity(0.3).ignoresSafeArea()
            VStack(spacing: 12) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 48)).foregroundColor(.white)
                Text("Drop files to upload")
                    .font(.title2.weight(.semibold)).foregroundColor(.white)
                Text("Files will be saved to your virtual filesystem")
                    .font(.caption).foregroundColor(.white.opacity(0.7))
            }
            .padding(40)
            .background(
                RoundedRectangle(cornerRadius: 20)
                    .strokeBorder(.white.opacity(0.5), style: StrokeStyle(lineWidth: 2, dash: [10]))
                    .background(RoundedRectangle(cornerRadius: 20).fill(.ultraThinMaterial))
            )
        }
    }

    private func toast(_ message: String, icon: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundColor(color)
            Text(message).font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.1), radius: 4, y: 2)
    }

    private var uploadButton: some View {
        Button { openFilePicker() } label: {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 36))
                .foregroundStyle(.white, Color(hex: "#E95420"))
                .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
        }
        .buttonStyle(.plain)
        .help("Upload files to virtual filesystem")
    }

    private var exportButton: some View {
        Button { openExportPanel() } label: {
            Image(systemName: "square.and.arrow.up.circle.fill")
                .font(.system(size: 36))
                .foregroundStyle(.white, Color(hex: "#4A90D9"))
                .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                .opacity(isExporting ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .help("Export files from workspace")
        .disabled(isExporting)
    }

    private var exitButton: some View {
        Button { dismiss() } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 28))
                .foregroundStyle(Color(.darkGray), Color(.windowBackgroundColor).opacity(0.8))
                .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
        }
        .buttonStyle(.plain)
        .help("Close workspace")
    }

    // MARK: - File Export

    private func openExportPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder to export workspace files into"
        panel.prompt = "Export Here"
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        isExporting = true
        Task { @MainActor in
            defer { isExporting = false }
            var exported = 0
            var failed = 0

            if let bridge = vmState.linuxBridge {
                let paths = flatFilePaths(from: vmState.fileTree)
                for path in paths {
                    do {
                        let tempURL = try await bridge.downloadFile(from: path)
                        let fileName = (path as NSString).lastPathComponent
                        var destFile = destURL.appendingPathComponent(fileName)
                        // Avoid overwriting — append a suffix if needed
                        var counter = 1
                        while FileManager.default.fileExists(atPath: destFile.path) {
                            let base = (fileName as NSString).deletingPathExtension
                            let ext  = (fileName as NSString).pathExtension
                            let name = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
                            destFile = destURL.appendingPathComponent(name)
                            counter += 1
                        }
                        try FileManager.default.copyItem(at: tempURL, to: destFile)
                        exported += 1
                    } catch {
                        failed += 1
                    }
                }
            } else {
                showExportError("No active VM — nothing to export")
                return
            }

            if exported > 0 {
                let msg = exported == 1 ? "Exported 1 file" : "Exported \(exported) files"
                showExportFeedback(failed > 0 ? "\(msg) (\(failed) failed)" : msg)
                vmState.logActivity(.fileCreated, appID: "files", title: "Exported \(exported) file(s)")
            } else if failed > 0 {
                showExportError("\(failed) file(s) failed to export")
            } else {
                showExportError("No files found to export")
            }
        }
    }

    private func flatFilePaths(from node: VMFileNode?) -> [String] {
        guard let node else { return [] }
        if !node.isDirectory { return [node.path] }
        return (node.children ?? []).flatMap { flatFilePaths(from: $0) }
    }

    private func showExportFeedback(_ msg: String) {
        withAnimation { exportFeedback = msg }
        Task { try? await Task.sleep(nanoseconds: 2_500_000_000); withAnimation { exportFeedback = nil } }
    }

    private func showExportError(_ msg: String) {
        withAnimation { exportError = msg }
        Task { try? await Task.sleep(nanoseconds: 3_000_000_000); withAnimation { exportError = nil } }
    }

    // MARK: - File Import

    private func handleDrop(_ providers: [NSItemProvider]) {
        Task { @MainActor in
            // Resolve every provider to a URL first so we can split the run
            // into "small" (upload now) and "large" (confirm first) before
            // touching the bridge.
            var urls: [URL] = []
            for provider in providers {
                if let url = await loadFileURL(from: provider) {
                    urls.append(url)
                }
            }

            var smallFiles: [URL] = []
            var largeFiles: [URL] = []
            for url in urls {
                if let size = fileSize(at: url), size > Self.largeFileThreshold {
                    largeFiles.append(url)
                } else {
                    smallFiles.append(url)
                }
            }

            if !smallFiles.isEmpty {
                await uploadFiles(smallFiles)
            }
            if !largeFiles.isEmpty {
                pendingLargeFiles = largeFiles
                showLargeFileAlert = true
            }
        }
    }

    private func openFilePicker() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.message = "Select files to upload to the virtual filesystem"
        guard panel.runModal() == .OK else { return }

        let urls = panel.urls
        Task { @MainActor in await uploadFiles(urls) }
    }

    /// Upload an array of file URLs into the VM, posting a per-file toast +
    /// notification as each one completes. Refreshes the file tree once at
    /// the end so the desktop icons appear without flickering for every file.
    private func uploadFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        var imported = 0
        var failed = 0
        let total = urls.count

        for (idx, url) in urls.enumerated() {
            do {
                let destination = try await importFile(from: url)
                imported += 1
                let label = total == 1
                    ? "Uploaded \(url.lastPathComponent)"
                    : "Uploaded \(url.lastPathComponent) (\(idx + 1)/\(total))"
                showFeedback(label)
                vmState.postNotification(
                    appID: "files",
                    title: "Upload complete",
                    body: "\(url.lastPathComponent) → \(destination)"
                )
            } catch {
                failed += 1
                showError("Failed to upload \(url.lastPathComponent)")
            }
        }

        if imported > 0 {
            vmState.refreshFileTree()
        }
        if imported == 0 && failed > 0 {
            showError("\(failed) file(s) failed to upload")
        }
    }

    /// Upload one file. Returns the final VM path so the toast/notification
    /// layer can tell the user which workspace bucket it landed in.
    private func importFile(from sourceURL: URL) async throws -> String {
        let fileName = sourceURL.lastPathComponent

        if let bridge = vmState.linuxBridge {
            // Workspace organizer picks the bucket from the file extension
            // and ensures the destination folder exists. This replaces the
            // old hardcoded `/root/uploads/` dump.
            let resolved = await workspaceOrganizer.resolve(filename: fileName)
            try await bridge.uploadFile(from: sourceURL, to: resolved.vmPath)
            vmState.logActivity(
                .fileCreated, appID: "files",
                title: "Uploaded \(fileName) to \(resolved.kind.displayName)"
            )
            return resolved.vmPath
        } else {
            // Fallback: import directly into VMFileSystem (non-Linux mode).
            let data = try Data(contentsOf: sourceURL)
            let path = "downloads/\(fileName)"
            try await vmState.fileSystem.writeData(path, data: data)
            vmState.logActivity(.fileCreated, appID: "files", title: "Uploaded \(fileName) to downloads/")
            return path
        }
    }

    // MARK: - File size helpers

    private func fileSize(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        if let size = values?.fileSize { return Int64(size) }
        // Fall back to FileManager if the resource-values call fails for
        // some sandboxed locations.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber {
            return size.int64Value
        }
        return nil
    }

    private func formattedFileSize(at url: URL) -> String {
        guard let size = fileSize(at: url) else { return "an unknown size" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    private func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func showFeedback(_ msg: String) {
        withAnimation { uploadFeedback = msg }
        Task { try? await Task.sleep(nanoseconds: 2_500_000_000); withAnimation { uploadFeedback = nil } }
    }

    private func showError(_ msg: String) {
        withAnimation { uploadError = msg }
        Task { try? await Task.sleep(nanoseconds: 3_000_000_000); withAnimation { uploadError = nil } }
    }
}

// MARK: - 9. File Type Associations

enum VMFileAssociation {
    static let extensionToApp: [String: String] = {
        var map: [String: String] = [:]
        for ext in ["txt", "rtf", "log", "csv"] { map[ext] = "notes" }
        for ext in ["swift", "js", "ts", "jsx", "tsx", "py", "rb", "go", "rs", "java", "kt",
                     "c", "cpp", "h", "hpp", "cs", "php", "html", "css", "scss", "less",
                     "json", "xml", "yaml", "yml", "toml", "ini", "conf", "cfg",
                     "sh", "bash", "zsh", "fish", "ps1", "bat",
                     "sql", "graphql", "proto", "makefile",
                     "r", "lua", "perl", "scala", "dart", "vue", "svelte"] { map[ext] = "code" }
        // Preview app handles all viewer-friendly formats: images, PDFs,
        // markdown, video, audio, 3D models. Archives stay in Files for now.
        for ext in ["png", "jpg", "jpeg", "gif", "svg", "webp", "bmp", "tiff", "tif",
                     "heic", "heif", "ico", "icns",
                     "pdf",
                     "md", "markdown", "mdown", "mkd",
                     "mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv",
                     "mp3", "wav", "m4a", "aac", "flac", "ogg", "opus",
                     "usdz", "obj", "stl", "scn", "dae", "ply"] { map[ext] = "preview" }
        for ext in ["zip", "tar", "gz", "dmg", "iso"] { map[ext] = "files" }
        return map
    }()

    static func appID(for fileName: String) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return extensionToApp[ext] ?? "files"
    }

    static func icon(for fileName: String) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "js", "ts", "jsx", "tsx": return "curlybraces"
        case "py": return "chevron.left.forwardslash.chevron.right"
        case "html", "css", "vue", "svelte": return "globe"
        case "json", "xml", "yaml", "yml": return "curlybraces.square"
        case "md", "txt", "rtf", "log": return "doc.text"
        case "png", "jpg", "jpeg", "gif", "svg", "webp", "bmp": return "photo"
        case "pdf": return "doc.richtext"
        case "zip", "tar", "gz": return "doc.zipper"
        case "sh", "bash", "zsh": return "terminal"
        default: return "doc"
        }
    }
}

// MARK: - 10. File Opener

@MainActor
final class VMFileOpener {
    let vmState: VMState
    let notesApp: VMNotesApp
    let codeApp: VMIDEApp

    init(vmState: VMState, notesApp: VMNotesApp, codeApp: VMIDEApp) {
        self.vmState = vmState; self.notesApp = notesApp; self.codeApp = codeApp
    }

    func openFile(path: String) async {
        let fileName = (path as NSString).lastPathComponent
        let targetApp = VMFileAssociation.appID(for: fileName)

        // Preview app reads its own bytes via FilePreviewView, so don't pre-load
        // text content here — that would block on huge media files.
        if targetApp == "preview" {
            vmState.openWindow(appID: "preview", title: fileName)
            vmState.logActivity(.userAction, title: "Opened \(fileName)")
            return
        }

        guard let bridge = vmState.linuxBridge,
              let content = try? await bridge.readFile(path) else {
            vmState.openWindow(appID: "files"); return
        }
        switch targetApp {
        case "notes":
            notesApp.openDocPath = path; notesApp.openDocContent = content; notesApp.isDirty = false
            vmState.openWindow(appID: "notes", title: fileName)
        case "code":
            _ = codeApp.editor.openTab(path: path, content: content)
            vmState.openWindow(appID: "code", title: fileName)
        default:
            vmState.openWindow(appID: "files")
        }
        vmState.logActivity(.userAction, title: "Opened \(fileName)")
    }
}

// MARK: - 11. Desktop File Icons

struct DesktopIconsView: View {
    @EnvironmentObject var vmState: VMState
    let onOpen: (String) -> Void

    var body: some View {
        let files = downloadFiles
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 4)], alignment: .leading, spacing: 4) {
                    ForEach(files, id: \.path) { node in
                        DesktopFileIcon(node: node)
                            .onTapGesture(count: 2) { onOpen(node.path) }
                    }
                }
                Spacer()
            }
            .padding(.top, 16).padding(.leading, 16)
        }
    }

    private var downloadFiles: [VMFileNode] {
        // Show files and directories from the Linux home (/root) tree
        guard let tree = vmState.fileTree,
              let children = tree.children else { return [] }
        return Array(children.prefix(24))
    }
}

struct DesktopFileIcon: View {
    let node: VMFileNode
    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: VMFileAssociation.icon(for: node.name))
                .font(.system(size: 28)).foregroundColor(.white)
                .frame(width: 48, height: 48)
                .background(RoundedRectangle(cornerRadius: 8).fill(isHovered ? Color.white.opacity(0.2) : Color.white.opacity(0.1)))
            Text(node.name)
                .font(.system(size: 10)).foregroundColor(.white)
                .lineLimit(2).multilineTextAlignment(.center)
                .frame(width: 72)
                .shadow(color: .black.opacity(0.5), radius: 1, y: 1)
        }
        .frame(width: 76, height: 80)
        .onHover { isHovered = $0 }
    }
}
