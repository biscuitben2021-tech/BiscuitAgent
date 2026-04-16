// LinuxBridge.swift — The single source of truth for all filesystem & shell operations.
// Replaces VMFileSystem. Every app (Files, Notes, IDE, Terminal) routes through this.
// All operations execute on the real Linux VM via serial console or shared directory.

import Foundation

@MainActor
final class LinuxBridge: ObservableObject {
    let linuxVM: LinuxVM
    let bootManager: LinuxBootManager
    let sharedDirectory: URL

    @Published var fileTree: LinuxFileNode?
    @Published var isReady: Bool = false
    @Published var isBooting: Bool = false

    /// Persistent shell session for interactive use. Initialized on first boot.
    /// Routes through `exec()` internally but maintains working directory and
    /// environment state across commands.
    private(set) var shellSession: VMShellSession?

    let treeCache = LinuxFileTreeCache()

    /// Default home directory in the Linux VM.
    let homeDir = "/root"

    /// Optional weak ref to the global VM state. When set, the bridge consults
    /// `vmState.shadowMode` and short-circuits every write/exec call so dry-run
    /// mode never touches the real filesystem. The router is the primary
    /// interception point — this is defense in depth for any code path that
    /// reaches the bridge directly (UI file open, etc.).
    weak var vmState: VMState?

    /// Branch tracker for workspace folder branching. When set, file operations
    /// targeting paths under `/mnt/workspace/` are intercepted:
    /// - Reads serve the branch copy if one exists, otherwise the original.
    /// - Writes create/update branch copies instead of modifying originals.
    /// - Deletes record intent without touching the original.
    /// Follows the same dual-interception pattern as shadow mode.
    weak var branchTracker: BranchTracker?

    init(linuxVM: LinuxVM, sharedDirectory: URL, bootManager: LinuxBootManager) {
        self.linuxVM = linuxVM
        self.sharedDirectory = sharedDirectory
        self.bootManager = bootManager
    }

    /// Whether shadow mode is currently active (cached read of `vmState.shadowMode`).
    /// `vmState` is `@MainActor` so accessing it from this `@MainActor` class is safe.
    private var isShadow: Bool { vmState?.shadowMode == true }

    /// Build a stringified preview of a command/path for shadow logging.
    private func shadowPreview(_ s: String, max: Int = 200) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count <= max ? trimmed : String(trimmed.prefix(max)) + "…"
    }

    // MARK: - VM Lifecycle

    /// Ensure the VM is running. Auto-boots on first use. Called before every operation.
    func ensureRunning() async throws {
        if linuxVM.isRunning { isReady = true; return }
        guard bootManager.isReady else {
            throw LinuxBridgeError.vmNotReady(
                "Boot images not found. Place vmlinuz and rootfs.img in \(bootManager.vmDirectory.path)"
            )
        }
        isBooting = true
        defer { isBooting = false }
        try await linuxVM.boot()
        isReady = true
        // Initialize persistent shell session
        if shellSession == nil {
            shellSession = VMShellSession(bridge: self)
        }
        // Prefetch home directory tree
        await refreshFileTree(at: homeDir, depth: 2)
    }

    // MARK: - Shell Execution

    /// Run any shell command in the Linux VM.
    func exec(_ command: String, timeout: Int = 30) async -> (stdout: String, exitCode: Int) {
        if isShadow {
            return (
                stdout: "[SHADOW] Would have run: \(shadowPreview(command))",
                exitCode: 0
            )
        }
        do { try await ensureRunning() } catch {
            return (stdout: error.localizedDescription, exitCode: -1)
        }
        return await linuxVM.runCommand(command, timeout: timeout)
    }

    /// Run a command through the persistent shell session, which maintains
    /// working directory and environment state across commands.
    /// Falls back to one-shot `exec()` if the shell session is not ready.
    func interactiveExec(_ command: String, timeout: Int = 30) async -> (stdout: String, exitCode: Int, workingDirectory: String, duration: TimeInterval) {
        if isShadow {
            return (
                stdout: "[SHADOW] Would have run: \(shadowPreview(command))",
                exitCode: 0,
                workingDirectory: "/root",
                duration: 0
            )
        }

        guard let session = shellSession else {
            // Fallback to one-shot exec
            let result = await exec(command, timeout: timeout)
            return (stdout: result.stdout, exitCode: result.exitCode, workingDirectory: "/root", duration: 0)
        }

        let result = await session.execute(command: command, timeout: TimeInterval(timeout))
        return (
            stdout: result.stdout,
            exitCode: result.exitCode,
            workingDirectory: result.workingDirectory,
            duration: result.duration
        )
    }

    /// Validate a package name: only allow alphanumeric characters, hyphens,
    /// dots, underscores, and plus signs. This prevents shell injection via
    /// crafted package names like `curl; rm -rf /`.
    private static func isValidPackageName(_ name: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._+"))
        return !name.isEmpty && name.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Install packages (tries apk first, falls back to apt).
    func install(_ packages: String) async -> (stdout: String, exitCode: Int) {
        if isShadow {
            return (
                stdout: "[SHADOW] Would have installed packages: \(shadowPreview(packages))",
                exitCode: 0
            )
        }
        do { try await ensureRunning() } catch {
            return (stdout: error.localizedDescription, exitCode: -1)
        }

        // Validate each package name to prevent shell injection.
        let packageNames = packages.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        for name in packageNames {
            guard Self.isValidPackageName(name) else {
                BiscuitsLog.vm.warning("Rejected invalid package name: \(name)")
                return (stdout: "Invalid package name: \(name). Only alphanumeric, hyphens, dots, and underscores are allowed.", exitCode: -1)
            }
        }
        let sanitizedPackages = packageNames.joined(separator: " ")

        var result = await linuxVM.runCommand("apk add --no-cache \(sanitizedPackages)", timeout: 120)
        if result.exitCode != 0 {
            result = await linuxVM.runCommand("apt-get update -qq && apt-get install -y -qq \(sanitizedPackages)", timeout: 120)
        }
        return result
    }

    // MARK: - File Operations

    /// Normalize a path. Relative paths get homeDir prepended.
    private func normalize(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return homeDir }
        if trimmed.hasPrefix("/") { return trimmed }
        return "\(homeDir)/\(trimmed)"
    }

    /// Shell-escape a path for safe use in single-quoted strings.
    private func escape(_ path: String) -> String {
        path.replacingOccurrences(of: "'", with: "'\\''")
    }

    /// Core file-reading implementation shared by `readFileRaw` and `readFile`.
    /// Checks file size first; large files (>32KB) are transferred via the shared
    /// directory for better throughput, while small files use a direct `cat` read.
    ///
    /// Extracted to eliminate code duplication between the raw (branch-bypass) and
    /// branch-intercepted read paths. Any bug fix here automatically applies to both.
    private func readFileCore(_ normalizedPath: String) async throws -> String {
        let p = normalizedPath
        let sizeResult = await linuxVM.runCommand("stat -c '%s' '\(escape(p))' 2>/dev/null", timeout: 5)
        let size = Int(sizeResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        if size > 32_768 {
            // Large file — use shared directory fast path
            let uuid = UUID().uuidString
            let transferName = ".transfer_\(uuid)"
            let sharedPath = "/mnt/shared/\(transferName)"
            let result = await linuxVM.runCommand("cp '\(escape(p))' '\(sharedPath)'", timeout: 15)
            guard result.exitCode == 0 else { throw LinuxBridgeError.fileNotFound(p) }
            let localURL = sharedDirectory.appendingPathComponent(transferName)
            defer { try? FileManager.default.removeItem(at: localURL) }
            guard let content = try? String(contentsOf: localURL, encoding: .utf8) else {
                throw LinuxBridgeError.commandFailed("Cannot read transferred file")
            }
            _ = await linuxVM.runCommand("rm -f '\(sharedPath)'", timeout: 5)
            return content
        } else {
            // Small file — direct serial read
            let result = await linuxVM.runCommand("cat '\(escape(p))'", timeout: 10)
            guard result.exitCode == 0 else { throw LinuxBridgeError.fileNotFound(p) }
            return result.stdout
        }
    }

    /// Raw read bypassing branch interception. Used by `BranchTracker` to read
    /// branch copies directly without triggering recursive lookups.
    func readFileRaw(_ path: String) async throws -> String {
        try await ensureRunning()
        let p = normalize(path)
        return try await readFileCore(p)
    }

    func readFile(_ path: String) async throws -> String {
        try await ensureRunning()
        let p = normalize(path)

        // Branch interception: if this file has a branch copy, serve that instead.
        if let tracker = branchTracker, tracker.isWorkspacePath(p) {
            if tracker.isBranchDeleted(p) {
                throw LinuxBridgeError.fileNotFound(p)
            }
            if let branchPath = tracker.branchPathFor(p) {
                return try await readFileCore(normalize(branchPath))
            }
            // Not branched — fall through to read original from workspace mount
        }

        return try await readFileCore(p)
    }

    func writeFile(_ path: String, content: String) async throws {
        if isShadow {
            BiscuitsLog.assistant.info("[SHADOW] Would have written \(content.count) bytes to \(self.normalize(path))")
            return
        }
        try await ensureRunning()
        let p = normalize(path)

        // Branch interception: redirect workspace writes to a branch copy.
        if let tracker = branchTracker, tracker.isWorkspacePath(p) {
            let contentBefore = try? await readFileRaw(p)
            let branchPath = await tracker.branchForWrite(p, contentBefore: contentBefore)
            // Write to branch path instead of original — reuse the same write logic below
            let branchDir = (branchPath as NSString).deletingLastPathComponent
            _ = await linuxVM.runCommand("mkdir -p '\(escape(branchDir))'", timeout: 5)
            let data = Data(content.utf8)
            if data.count > 32_768 {
                let uuid = UUID().uuidString
                let transferName = ".transfer_\(uuid)"
                let localURL = sharedDirectory.appendingPathComponent(transferName)
                try data.write(to: localURL, options: .atomic)
                let result = await linuxVM.runCommand("cp '/mnt/shared/\(transferName)' '\(escape(branchPath))'", timeout: 15)
                try? FileManager.default.removeItem(at: localURL)
                guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed("Branch write failed: \(result.stdout)") }
            } else {
                let b64 = data.base64EncodedString()
                let result = await linuxVM.runCommand("echo '\(b64)' | base64 -d > '\(escape(branchPath))'", timeout: 10)
                guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed("Branch write failed: \(result.stdout)") }
            }
            tracker.updateContentAfter(p, content: content)
            treeCache.invalidate((branchPath as NSString).deletingLastPathComponent)
            return
        }

        let dir = (p as NSString).deletingLastPathComponent
        _ = await linuxVM.runCommand("mkdir -p '\(escape(dir))'", timeout: 5)

        let data = Data(content.utf8)
        if data.count > 32_768 {
            // Large file — use shared directory fast path
            let uuid = UUID().uuidString
            let transferName = ".transfer_\(uuid)"
            let localURL = sharedDirectory.appendingPathComponent(transferName)
            try data.write(to: localURL, options: .atomic)
            let result = await linuxVM.runCommand("cp '/mnt/shared/\(transferName)' '\(escape(p))'", timeout: 15)
            try? FileManager.default.removeItem(at: localURL)
            guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed("Write failed: \(result.stdout)") }
        } else {
            // Small file — base64 via serial
            let b64 = data.base64EncodedString()
            let result = await linuxVM.runCommand("echo '\(b64)' | base64 -d > '\(escape(p))'", timeout: 10)
            guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed("Write failed: \(result.stdout)") }
        }
        treeCache.invalidate((p as NSString).deletingLastPathComponent)
    }

    func appendFile(_ path: String, content: String) async throws {
        if isShadow {
            BiscuitsLog.assistant.info("[SHADOW] Would have appended \(content.count) bytes to \(self.normalize(path))")
            return
        }
        try await ensureRunning()
        let p = normalize(path)

        // Branch interception: append to branch copy instead of original.
        if let tracker = branchTracker, tracker.isWorkspacePath(p) {
            // Read the current content (branch copy or original), create branch, write combined
            let existing = (try? await readFile(p)) ?? ""
            let combined = existing + content
            try await writeFile(path, content: combined)
            return
        }
        let data = Data(content.utf8)
        if data.count > 32_768 {
            // Large content — use shared directory fast path
            let uuid = UUID().uuidString
            let transferName = ".transfer_\(uuid)"
            let localURL = sharedDirectory.appendingPathComponent(transferName)
            try data.write(to: localURL, options: .atomic)
            let result = await linuxVM.runCommand("cat '/mnt/shared/\(transferName)' >> '\(escape(p))'", timeout: 15)
            try? FileManager.default.removeItem(at: localURL)
            _ = await linuxVM.runCommand("rm -f '/mnt/shared/\(transferName)'", timeout: 5)
            guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed("Append failed: \(result.stdout)") }
        } else {
            // Small content — base64 via serial
            let b64 = data.base64EncodedString()
            let result = await linuxVM.runCommand("echo '\(b64)' | base64 -d >> '\(escape(p))'", timeout: 10)
            guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed(result.stdout) }
        }
        treeCache.invalidate((p as NSString).deletingLastPathComponent)
    }

    func deleteFile(_ path: String) async throws {
        if isShadow {
            BiscuitsLog.assistant.info("[SHADOW] Would have deleted \(self.normalize(path))")
            return
        }
        try await ensureRunning()
        let p = normalize(path)

        // Branch interception: record delete intent, don't touch original.
        if let tracker = branchTracker, tracker.isWorkspacePath(p) {
            let contentBefore = try? await readFileRaw(p)
            tracker.branchForDelete(p, contentBefore: contentBefore)
            return
        }

        let result = await linuxVM.runCommand("rm -rf '\(escape(p))'", timeout: 10)
        guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed(result.stdout) }
        treeCache.invalidate((p as NSString).deletingLastPathComponent)
    }

    func moveFile(from: String, to: String) async throws {
        if isShadow {
            BiscuitsLog.assistant.info("[SHADOW] Would have moved \(self.normalize(from)) → \(self.normalize(to))")
            return
        }
        try await ensureRunning()
        let src = normalize(from); let dst = normalize(to)

        // Branch interception: handle moves in branch space.
        if let tracker = branchTracker, tracker.isWorkspacePath(src) || tracker.isWorkspacePath(dst) {
            let contentBefore = try? await readFile(from)
            // Record as a move: create at destination, mark source as deleted
            if let content = contentBefore {
                try await writeFile(to, content: content)
            }
            if tracker.isWorkspacePath(src) {
                tracker.branchForDelete(src, contentBefore: contentBefore)
            }
            return
        }
        let dstDir = (dst as NSString).deletingLastPathComponent
        _ = await linuxVM.runCommand("mkdir -p '\(escape(dstDir))'", timeout: 5)
        let result = await linuxVM.runCommand("mv '\(escape(src))' '\(escape(dst))'", timeout: 10)
        guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed(result.stdout) }
        treeCache.invalidate((src as NSString).deletingLastPathComponent)
        treeCache.invalidate(dstDir)
    }

    func createDirectory(_ path: String) async throws {
        if isShadow {
            BiscuitsLog.assistant.info("[SHADOW] Would have created directory \(self.normalize(path))")
            return
        }
        try await ensureRunning()
        let p = normalize(path)
        let result = await linuxVM.runCommand("mkdir -p '\(escape(p))'", timeout: 5)
        guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed(result.stdout) }
        treeCache.invalidate((p as NSString).deletingLastPathComponent)
    }

    func listDirectory(_ path: String?) async throws -> [LinuxFileNode] {
        try await ensureRunning()
        let p = normalize(path ?? homeDir)
        // Check cache first
        if let cached = treeCache.get(p) { return cached }
        let result = await linuxVM.runCommand("ls -la --time-style=long-iso '\(escape(p))' 2>/dev/null || ls -la '\(escape(p))'", timeout: 10)
        guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed(result.stdout) }
        let nodes = LinuxOutputParser.parseLsOutput(result.stdout, parentPath: p)
        treeCache.set(p, nodes: nodes)
        return nodes
    }

    func exists(_ path: String) async -> Bool {
        guard linuxVM.isRunning else { return false }
        let p = normalize(path)
        let result = await linuxVM.runCommand("test -e '\(escape(p))' && echo YES || echo NO", timeout: 5)
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "YES"
    }

    /// Sanitize a string for safe literal use in shell commands.
    /// Removes/escapes characters that could be interpreted as shell
    /// metacharacters, glob wildcards, backtick execution, or variable
    /// expansion — even inside single quotes.
    private func sanitizeForShell(_ s: String) -> String {
        var result = s
        // Strip characters that can never appear safely in a shell argument,
        // even inside single quotes: newlines, carriage returns, null bytes.
        result = result.replacingOccurrences(of: "\0", with: "")
        result = result.replacingOccurrences(of: "\n", with: " ")
        result = result.replacingOccurrences(of: "\r", with: "")
        // Escape single quotes for use inside single-quoted strings.
        result = result.replacingOccurrences(of: "'", with: "'\\''")
        // Remove glob metacharacters so find -name treats the query literally.
        for ch in ["*", "?", "[", "]"] {
            result = result.replacingOccurrences(of: ch, with: "")
        }
        // Remove characters that enable command/variable substitution.
        for ch in ["`", "$", "\\", "!", "{", "}"] {
            result = result.replacingOccurrences(of: ch, with: "")
        }
        return result
    }

    func search(query: String, path: String? = nil, nameOnly: Bool = false) async throws -> [(path: String, preview: String)] {
        try await ensureRunning()
        let searchPath = normalize(path ?? homeDir)
        let q = sanitizeForShell(query)

        if nameOnly {
            // Use find with a sanitized literal pattern (no glob metacharacters).
            let result = await linuxVM.runCommand("find '\(escape(searchPath))' -name '*\(q)*' -maxdepth 5 2>/dev/null | head -50", timeout: 15)
            return result.stdout.components(separatedBy: .newlines)
                .filter { !$0.isEmpty }
                .map { ($0, ($0 as NSString).lastPathComponent) }
        } else {
            // Use printf + xargs grep -F for safe literal matching.
            // grep -F disables regex interpretation, preventing injection.
            let result = await linuxVM.runCommand("printf '%s' '\(q)' | xargs -I{} grep -rFn --include='*' '{}' '\(escape(searchPath))' 2>/dev/null | head -50", timeout: 15)
            return result.stdout.components(separatedBy: .newlines)
                .filter { !$0.isEmpty }
                .compactMap { line in
                    guard let colonRange = line.range(of: ":") else { return nil }
                    let path = String(line[line.startIndex..<colonRange.lowerBound])
                    let preview = String(line[colonRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                    return (path, String(preview.prefix(200)))
                }
        }
    }

    func fileInfo(_ path: String) async throws -> LinuxFileInfo {
        try await ensureRunning()
        let p = normalize(path)
        let result = await linuxVM.runCommand("stat -c '%s %Y %U %G %A %F' '\(escape(p))' 2>/dev/null", timeout: 5)
        guard result.exitCode == 0,
              let info = LinuxOutputParser.parseStatOutput(result.stdout, path: p) else {
            throw LinuxBridgeError.fileNotFound(p)
        }
        return info
    }

    // MARK: - Bulk Transfer (via shared directory)

    func uploadFile(from localURL: URL, to linuxPath: String) async throws {
        if isShadow {
            BiscuitsLog.assistant.info("[SHADOW] Would have uploaded \(localURL.lastPathComponent) → \(self.normalize(linuxPath))")
            return
        }
        try await ensureRunning()
        let fileName = localURL.lastPathComponent
        let transferURL = sharedDirectory.appendingPathComponent(fileName)
        try FileManager.default.copyItem(at: localURL, to: transferURL)
        let p = normalize(linuxPath)
        let dir = (p as NSString).deletingLastPathComponent
        _ = await linuxVM.runCommand("mkdir -p '\(escape(dir))'", timeout: 5)
        let result = await linuxVM.runCommand("cp '/mnt/shared/\(escape(fileName))' '\(escape(p))'", timeout: 15)
        try? FileManager.default.removeItem(at: transferURL)
        guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed(result.stdout) }
        treeCache.invalidate(dir)
    }

    /// Download a file from the Linux VM to the shared directory.
    /// Returns a URL to the local copy. The caller is responsible for
    /// removing the file when done — or calling `cleanupDownload(_:)`.
    ///
    /// Uses a `.download_<uuid>` prefix to avoid filename collisions and
    /// enable cleanup. Unlike `readFile` which uses `.transfer_` with
    /// immediate `defer` cleanup, downloads are intentionally long-lived
    /// since the caller needs the file to persist.
    func downloadFile(from linuxPath: String) async throws -> URL {
        try await ensureRunning()
        let p = normalize(linuxPath)
        let baseName = (p as NSString).lastPathComponent
        let uuid = UUID().uuidString
        let transferName = ".download_\(uuid)_\(baseName)"
        let result = await linuxVM.runCommand("cp '\(escape(p))' '/mnt/shared/\(transferName)'", timeout: 15)
        guard result.exitCode == 0 else { throw LinuxBridgeError.commandFailed(result.stdout) }
        return sharedDirectory.appendingPathComponent(transferName)
    }

    /// Clean up a previously downloaded file. Call this when the downloaded
    /// file is no longer needed to prevent disk space leaks.
    func cleanupDownload(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - File Tree

    func refreshFileTree(at path: String? = nil, depth: Int = 2) async {
        let root = path ?? homeDir
        treeCache.invalidateAll()
        guard linuxVM.isRunning else { fileTree = nil; return }
        do {
            let children = try await listDirectory(root)
            // For depth > 1, also load first-level subdirectory children
            var expandedChildren = children
            if depth > 1 {
                for i in expandedChildren.indices where expandedChildren[i].isDirectory {
                    if let subChildren = try? await listDirectory(expandedChildren[i].path) {
                        expandedChildren[i].children = subChildren
                    }
                }
            }
            fileTree = LinuxFileNode(
                path: root, name: (root as NSString).lastPathComponent,
                isDirectory: true, children: expandedChildren
            )
        } catch {
            fileTree = nil
        }
    }

    // MARK: - Formatted Size

    func totalSize() async -> String {
        guard linuxVM.isRunning else { return "N/A" }
        let result = await linuxVM.runCommand("df -h / 2>/dev/null | tail -1 | awk '{print $3\"/\"$2}'", timeout: 5)
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
