// AgentOSBridge.swift — Primary AgentOS backend. Mirrors LinuxBridge's
// public API so every existing consumer keeps compiling. Under the hood,
// it delegates to AgentOSFilesystem (files) and AgentOSShell + Session
// (shell) for the in-process path. Phase 3 (LINUX_VM_GAPS.md, 2026-05-18)
// adds an optional VM-routed path: when `vmMode == true` and a `linuxVM`
// is attached, file + shell ops that resolve under the agent root
// (`<parent>/Workspace/` -> VM `/workspace`) route through the serial-
// console + virtio-fs share instead. Paths that resolve under the
// scratch root (`<parent>/Biscuits/vm/agent-state/`) stay in-process
// even in VM mode — the share doesn't expose them.
// Location: Sources/Biscuits/v2/

import Foundation
import Combine

@MainActor
final class AgentOSBridge: ObservableObject, OSBridge {
    @Published var fileTree: LinuxFileNode?
    @Published var isReady: Bool = false
    @Published var isBooting: Bool = false

    private(set) var shellSession: AgentOSShellSession?

    /// Directory the LEGACY consumers think of as "shared with the host".
    /// Points to AgentOSPaths.uploads so the old APIs that drop a file into
    /// `sharedDirectory` still work.
    let sharedDirectory: URL = AgentOSPaths.uploads

    /// Conceptual agent-visible home path. Kept as "/home" to match the
    /// AgentOSPaths layout (was "/root" under the Linux VM).
    let homeDir = "/home"

    weak var vmState: VMState? {
        didSet { fs.vmState = vmState }
    }
    weak var branchTracker: BranchTracker? {
        didSet { fs.branchTracker = branchTracker }
    }

    // MARK: - Phase 3 VM routing (Linux VM re-introduction)
    //
    // When `vmMode == true` AND `linuxVM` is attached, file + shell ops
    // whose path resolves under the AgentOSPaths.root subtree (i.e. inside
    // the `<parent>/Workspace/` virtio-fs share) route through
    // `linuxVM.runCommand(_:timeout:)` over the serial console. Paths
    // outside the share (scratch root, host-only metadata) keep the
    // in-process `fs` / `shell` path even in VM mode.
    //
    // Currently DEFAULT TRUE — Decision D (locked 2026-05-13) is "silent
    // always-on", and the end-to-end smoke test ran 2026-05-18, confirming
    // the bundled Recommended rootfs + the Phase 2b virtio-fs share at
    // `/workspace` are stable on hardware. Flip to `false` only to force
    // in-process routing for tests, the daemon fallback path, or a
    // diagnosis scenario where the VM is wedged. See LINUX_VM_GAPS.md
    // "Strategy — Two-Folder Approach" for the rationale.
    //
    // The `awaitVMReady` helper bridges the ~5-second window between app
    // launch and `linuxVMBootState == .ready`: callers wait for boot to
    // complete instead of failing fast against a still-warming VM, and
    // fall back to in-process I/O if boot never finishes.
    var vmMode: Bool = true

    /// Set by `WorkspaceBootstrap.build(...)` after the VM is constructed.
    /// Weak so the bridge doesn't keep the VM alive past
    /// `VMState.linuxVM`'s lifetime. Optional because `vmMode == false`
    /// setups (tests, daemon, the legacy zero-arg `init()` path) don't
    /// need a VM.
    weak var linuxVM: LinuxVM?

    /// Test-only seam for capturing the exact `runCommand` payload the
    /// bridge would send to a live VM. When set, this closure is used in
    /// place of `linuxVM.runCommand(_:timeout:)` for every routed call,
    /// even when `linuxVM` is also non-nil. Production wiring never
    /// touches this — `WorkspaceBootstrap.build(...)` only sets `linuxVM`.
    ///
    /// Internal-visibility (default) so `@testable import Biscuits`
    /// can drive it from `AgentOSBridgeVMRoutingTests`. We deliberately
    /// avoid a protocol around `LinuxVM` because `LinuxVM` is a `final
    /// class` with substantial main-actor coupling; a closure-shaped
    /// seam keeps the production type untouched.
    var vmCommandRunnerOverride: (@MainActor (_ command: String, _ timeout: Int) async -> (stdout: String, exitCode: Int))?

    /// One-shot guard for the "VM boot never finished, falling back to
    /// in-process" warning. Without this every routed call during a
    /// wedged boot would spam the log. Reset to `false` when `linuxVM`
    /// is re-attached (a future "restart VM" affordance) so the next
    /// failure logs once.
    private var didWarnAboutVMFallback: Bool = false

    private let fs = AgentOSFilesystem()
    private let shell = AgentOSShell()

    init() {
        // Only eager-provision when the user has already picked a root.
        // On first-ever launch we wait for FirstRunSetupView to call
        // `configureRoot(url:)` before doing anything on disk. That way
        // the app doesn't scatter folders into Application Support
        // behind the user's back.
        if AgentOSPaths.isConfigured {
            provisionNow()
        } else {
            self.isReady = false
            self.isBooting = false
        }
    }

    /// Called once the user has completed the first-run folder picker.
    /// Persists the chosen path, provisions the directory tree + sandbox
    /// profile, and flips `isReady` on.
    func configureRoot(_ url: URL) async {
        AgentOSPaths.setRoot(url)
        // Invalidate any stale cached state from the previous (unconfigured) root.
        fileTree = nil
        shellSession = nil
        provisionNow()
    }

    /// Run the standard provision sequence: create directories, write
    /// the sandbox profile, start the shell session, refresh the tree.
    /// Separated from `init` so `configureRoot` can re-use it after the
    /// user picks a folder.
    private func provisionNow() {
        isBooting = true
        defer { isBooting = false }
        do {
            try AgentOSBootstrap.provision()
            if shellSession == nil {
                shellSession = AgentOSShellSession(shell: shell)
            }
            isReady = true
            // Kick off an async tree refresh so the Files app has something
            // to show on first open without the user needing to click.
            // Default scope is the workspace root so user-visible top-level
            // dirs (Downloads/, Documents/) appear immediately.
            Task { await self.refreshFileTree(at: "/", depth: 2) }
        } catch {
            // Do NOT crash the app on provisioning failure — the user gets
            // a clear message from the health view and can hit "Reset".
            BiscuitsLog.vm.error("AgentOS provision failed: \(error.localizedDescription)")
            isReady = false
        }
    }

    // MARK: Lifecycle

    func ensureRunning() async throws {
        if isReady { return }
        guard AgentOSPaths.isConfigured else {
            throw LinuxBridgeError.vmNotReady(
                "AgentOS is not configured yet. Pick a folder on the setup screen first."
            )
        }
        isBooting = true
        defer { isBooting = false }
        try AgentOSBootstrap.provision()
        if shellSession == nil {
            shellSession = AgentOSShellSession(shell: shell)
        }
        isReady = true
        await refreshFileTree(at: "/", depth: 2)
    }

    // MARK: Shell

    func exec(_ command: String, timeout: Int = 30) async -> (stdout: String, exitCode: Int) {
        do { try await ensureRunning() } catch {
            return (error.localizedDescription, -1)
        }
        // Phase 3 VM routing: when `vmMode == true`, shell commands run
        // inside the VM via the serial console. We wait for the VM to
        // reach `.ready` (up to the boot cap) before dispatching so a
        // command fired during the first ~5s of app launch doesn't slip
        // past while the kernel is still warming. If the wait times out
        // (or no VM is attached), we fall back to the in-process shell
        // — see `awaitVMReady` doc for the rationale.
        if vmMode, await awaitVMReady() {
            if let runner = vmCommandRunnerOverride {
                let result = await runner(command, timeout)
                return (result.stdout, result.exitCode)
            }
            if let vm = linuxVM {
                let result = await vm.runCommand(command, timeout: timeout)
                return (result.stdout, result.exitCode)
            }
        }
        let result = await shell.exec(command, timeout: TimeInterval(timeout))
        return (result.stdout, Int(result.exitCode))
    }

    func exec(
        _ command: String,
        timeout: Int = 30,
        extraEnvironment: [String: String]
    ) async -> (stdout: String, exitCode: Int) {
        do { try await ensureRunning() } catch {
            return (error.localizedDescription, -1)
        }
        // HIGH fix (deep-bug-hunt): mirror the VM routing logic from the
        // single-arg exec overload. Previously, env-bearing exec ALWAYS
        // ran on the host, creating two divergent execution environments
        // for what is logically one tool. Note: the VM serial-console
        // path does not support per-command environment variables, so
        // when VM routing is active we prepend `env KEY=VALUE` to the
        // command string.
        if vmMode, await awaitVMReady() {
            let envPrefix = extraEnvironment.map { k, v in
                "export \(shellQuote(k))=\(shellQuote(v)) && "
            }.joined()
            let fullCmd = envPrefix + command
            if let runner = vmCommandRunnerOverride {
                let result = await runner(fullCmd, timeout)
                return (result.stdout, result.exitCode)
            }
            if let vm = linuxVM {
                let result = await vm.runCommand(fullCmd, timeout: timeout)
                return (result.stdout, result.exitCode)
            }
        }
        let result = await shell.exec(
            command,
            timeout: TimeInterval(timeout),
            extraEnvironment: extraEnvironment
        )
        return (result.stdout, Int(result.exitCode))
    }

    func interactiveExec(_ command: String, timeout: Int = 30) async
        -> (stdout: String, exitCode: Int, workingDirectory: String, duration: TimeInterval) {
        do { try await ensureRunning() } catch {
            return (error.localizedDescription, -1, homeDir, 0)
        }
        guard let session = shellSession else {
            let r = await exec(command, timeout: timeout)
            return (r.stdout, r.exitCode, homeDir, 0)
        }
        let r = await session.execute(command: command, timeout: TimeInterval(timeout))
        return (r.stdout, r.exitCode, r.workingDirectory, r.duration)
    }

    // MARK: Files

    func readFileRaw(_ path: String) async throws -> String {
        try await ensureRunning()
        if let vmPath = try await resolveVMRoute(forAgentPath: path) {
            return try await vmRun("cat \(shellQuote(vmPath))", timeout: 30)
        }
        return try await fs.readFileRaw(path)
    }
    func readFileBytes(_ path: String) async throws -> Data {
        try await ensureRunning()
        // Phase 3: binary I/O stays on the HOST side even in vmMode.
        // HIGH note (deep-bug-hunt): this means readFileBytes and readFile
        // read from DIFFERENT filesystems when vmMode is on and the share
        // is configured. This is accepted because binary I/O cannot safely
        // round-trip through the serial console (no base64 decode path for
        // reads). Callers must be aware that VM-routed writes via writeFile
        // may not be visible through readFileBytes until the virtio-fs
        // share is properly synced.
        return try await fs.readFileBytes(path)
    }
    func readFile(_ path: String) async throws -> String {
        try await ensureRunning()
        if let vmPath = try await resolveVMRoute(forAgentPath: path) {
            return try await vmRun("cat \(shellQuote(vmPath))", timeout: 30)
        }
        return try await fs.readFile(path)
    }
    func writeFile(_ path: String, content: String) async throws {
        try await ensureRunning()
        if let vmPath = try await resolveVMRoute(forAgentPath: path) {
            // BUG FIX (C4-1, deep bug hunt): heredoc-style write collides with
            // LinuxVM.runCommand's wrapper which appends ` 2>&1 ; echo '<<EXIT:…>>'`
            // on the same line as the heredoc terminator. Bash requires the
            // terminator on its own line with no trailing characters, so the
            // wrapper text leaked into file content AND the exit marker was
            // consumed by the heredoc body — hanging the command for 30s.
            //
            // Fix: encode content as base64 and decode inside the VM with a
            // single-line pipeline. No heredoc, no multi-line command, so
            // runCommand's wrapper stays on its own line after the pipeline.
            let parentDir = (vmPath as NSString).deletingLastPathComponent
            let b64 = Data(content.utf8).base64EncodedString()
            let cmd =
                "mkdir -p \(shellQuote(parentDir)) && " +
                "printf '%s' \(shellQuote(b64)) | base64 -d > \(shellQuote(vmPath))"
            _ = try await vmRun(cmd, timeout: 30)
            return
        }
        try await fs.writeFile(path, content: content)
    }
    func writeFileData(_ path: String, data: Data) async throws {
        try await ensureRunning()
        // Phase 3: binary writes stay on the HOST side even in vmMode.
        try await fs.writeFileData(path, data: data)
    }
    func appendFile(_ path: String, content: String) async throws {
        try await ensureRunning()
        if let vmPath = try await resolveVMRoute(forAgentPath: path) {
            // BUG FIX (C4-1, deep bug hunt): same heredoc-marker collision as
            // writeFile — see the comment there. Use base64 pipeline with `>>`.
            let parentDir = (vmPath as NSString).deletingLastPathComponent
            let b64 = Data(content.utf8).base64EncodedString()
            let cmd =
                "mkdir -p \(shellQuote(parentDir)) && " +
                "printf '%s' \(shellQuote(b64)) | base64 -d >> \(shellQuote(vmPath))"
            _ = try await vmRun(cmd, timeout: 30)
            return
        }
        try await fs.appendFile(path, content: content)
    }
    func deleteFile(_ path: String) async throws {
        try await ensureRunning()
        if let vmPath = try await resolveVMRoute(forAgentPath: path) {
            _ = try await vmRun("rm -rf \(shellQuote(vmPath))", timeout: 30)
            return
        }
        try await fs.deleteFile(path)
    }
    func moveFile(from: String, to: String) async throws {
        try await ensureRunning()
        // Both endpoints must be on the SAME side for `mv` to work in one call.
        if let srcVM = try await resolveVMRoute(forAgentPath: from),
           let dstVM = try vmVisiblePath(forAgentPath: to) {
            let dstDir = (dstVM as NSString).deletingLastPathComponent
            let cmd = "mkdir -p \(shellQuote(dstDir)) && " +
                "mv \(shellQuote(srcVM)) \(shellQuote(dstVM))"
            _ = try await vmRun(cmd, timeout: 30)
            return
        }
        try await fs.moveFile(from: from, to: to)
    }
    func createDirectory(_ path: String) async throws {
        try await ensureRunning()
        if let vmPath = try await resolveVMRoute(forAgentPath: path) {
            _ = try await vmRun("mkdir -p \(shellQuote(vmPath))", timeout: 30)
            return
        }
        try await fs.createDirectory(path)
    }
    func listDirectory(_ path: String?) async throws -> [LinuxFileNode] {
        try await ensureRunning()
        // Phase 3: directory listings stay on the HOST side even in vmMode.
        return try await fs.listDirectory(path)
    }
    func exists(_ path: String) async -> Bool {
        if let vmPath = try? await resolveVMRoute(forAgentPath: path) {
            if let runner = vmCommandRunnerOverride {
                let result = await runner("test -e \(shellQuote(vmPath))", 10)
                return result.exitCode == 0
            }
            guard let vm = linuxVM else {
                return await fs.exists(path)
            }
            let result = await vm.runCommand(
                "test -e \(shellQuote(vmPath))",
                timeout: 10
            )
            return result.exitCode == 0
        } else if vmMode {
            // `vmVisiblePath` can throw (traversal, outside-workspace) OR
            // return nil (path is valid but resolves outside the share).
            // We bind the inner value via a do/catch + `if let` chain rather
            // than pattern-matching the `String??` from `try?` — Swift's
            // pattern matcher can't infer the nested Optional types in a
            // single switch without a contextual cast.
            let resolved: String?
            do {
                resolved = try vmVisiblePath(forAgentPath: path)
            } catch {
                // Path invalid (traversal, outside workspace). Mirror the
                // in-process `fs.exists`, which would also return false here.
                return false
            }
            if resolved != nil {
                return await fs.exists(path)
            }
            // Path resolved but falls outside the share — defer to host fs.exists.
        }
        return await fs.exists(path)
    }
    func search(query: String, path: String? = nil, nameOnly: Bool = false)
        async throws -> [(path: String, preview: String)] {
        try await ensureRunning()
        return try await fs.search(query: query, agentPath: path, nameOnly: nameOnly)
    }
    func fileInfo(_ path: String) async throws -> LinuxFileInfo {
        try await ensureRunning()
        return try await fs.fileInfo(path)
    }
    func uploadFile(from localURL: URL, to path: String) async throws {
        try await ensureRunning()
        try await fs.uploadFile(from: localURL, toAgentPath: path)
    }
    func downloadFile(from path: String) async throws -> URL {
        try await ensureRunning()
        return try await fs.downloadFile(fromAgentPath: path)
    }
    func cleanupDownload(_ url: URL) {
        fs.cleanupDownload(url)
    }

    // MARK: Tree + size

    func refreshFileTree(at path: String? = nil, depth: Int = 2) async {
        let root = path ?? "/"
        do {
            let children = try await fs.listDirectory(root)
            var expanded = children
            if depth > 1 {
                for i in expanded.indices where expanded[i].isDirectory {
                    if let sub = try? await fs.listDirectory(expanded[i].path) {
                        expanded[i].children = sub
                    }
                }
            }
            let displayName: String = {
                let trimmed = (root as NSString).lastPathComponent
                // MEDIUM fix (deep-bug-hunt): "/" returns "/" from
                // lastPathComponent (not ""), so the "Workspace" fallback
                // never fired. Check for both empty and bare "/".
                return (trimmed.isEmpty || trimmed == "/") ? "Workspace" : trimmed
            }()
            fileTree = LinuxFileNode(
                path: root, name: displayName,
                isDirectory: true, children: expanded,
                permissions: "rwxr-xr-x", owner: NSUserName(),
                fileSize: nil, modifiedAt: Date()
            )
        } catch {
            fileTree = nil
        }
    }

    func totalSize() async -> String {
        fs.totalSize()
    }

    // MARK: - Phase 3 VM routing helpers

    /// Translate an agent-visible path into the VM-visible string, when the
    /// path falls inside the virtio-fs share. Returns `nil` when the path
    /// resolves OUTSIDE the share (e.g. scratch root) — those callers stay
    /// in-process even in `vmMode`. Throws when the path is unresolvable
    /// (traversal, outside the workspace) — same failure semantics as
    /// `AgentOSFilesystem.containedURL`.
    ///
    /// The mapping is conceptually:
    ///   `<AgentOSPaths.root>/foo/bar`  -> `/workspace/foo/bar`
    ///   `<AgentOSPaths.scratchRoot>/...` -> nil (don't route through VM)
    private func vmVisiblePath(forAgentPath agentPath: String) throws -> String? {
        // BUG FIX (C4-2, deep bug hunt): guard against the case where
        // vmVisiblePath returns a /workspace path but no virtio-fs share was
        // configured on the VM. Without a share, /workspace doesn't exist in
        // the guest — writes would land in transient VM rootfs (lost on
        // shutdown), reads would diverge from the host filesystem. Return nil
        // so callers fall back to in-process I/O when the share isn't mounted.
        guard linuxVM?.configuredWorkspaceShareURL != nil else { return nil }

        let hostURL = try AgentOSPaths.hostURL(forAgentPath: agentPath)
        let resolvedComps = hostURL.resolvingSymlinksInPath()
            .standardizedFileURL
            .pathComponents
        let rootComps = AgentOSPaths.root
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .pathComponents

        guard resolvedComps.count >= rootComps.count else { return nil }
        for (lhs, rhs) in zip(resolvedComps.prefix(rootComps.count), rootComps) {
            if lhs.lowercased() != rhs.lowercased() { return nil }
        }
        let remainder = resolvedComps.dropFirst(rootComps.count)
        if remainder.isEmpty {
            return "/workspace"
        }
        return "/workspace/" + remainder.joined(separator: "/")
    }

    /// POSIX shell single-quote the supplied string. Wraps in `'...'`, escapes
    /// embedded single quotes via `'\''`. Safe to concatenate inside a
    /// single-quoted command fragment.
    private func shellQuote(_ raw: String) -> String {
        let escaped = raw.replacingOccurrences(of: "'", with: "'\\''")
        return "'" + escaped + "'"
    }

    /// Run a command in the VM and adapt the result to an `async throws`
    /// signature. Maps a non-zero exit code to
    /// `LinuxBridgeError.commandFailed(stdout)`.
    ///
    /// Dispatches through `vmCommandRunnerOverride` first (test-only seam,
    /// see the property doc); otherwise calls `linuxVM.runCommand`. The
    /// override takes precedence even when a live VM is attached so tests
    /// can intercept routed commands without disturbing the production
    /// `LinuxVM` lifecycle.
    private func vmRun(
        _ command: String,
        timeout: Int = 30
    ) async throws -> String {
        let result: (stdout: String, exitCode: Int)
        if let runner = vmCommandRunnerOverride {
            result = await runner(command, timeout)
        } else if let vm = linuxVM {
            result = await vm.runCommand(command, timeout: timeout)
        } else {
            throw LinuxBridgeError.vmNotReady("VM mode is enabled but no LinuxVM is attached")
        }
        if result.exitCode != 0 {
            // HIGH fix (deep-bug-hunt): detect "No such file or directory"
            // in VM stdout and surface LinuxBridgeError.fileNotFound instead
            // of the generic commandFailed, so callers that catch fileNotFound
            // (VMNotesApp, VMFilesApp, DaemonReadOnlyFilesProvider) see the
            // correct error semantics when commands run through the VM.
            let stdout = result.stdout
            if stdout.contains("No such file or directory") || stdout.contains("ENOENT") {
                // Extract a path hint from the output for the error message.
                throw LinuxBridgeError.fileNotFound(stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            throw LinuxBridgeError.commandFailed(stdout)
        }
        return result.stdout
    }

    /// Block until the attached Linux VM is ready to receive commands, up
    /// to `timeout` seconds. Returns `true` when the VM is ready (or was
    /// already ready); returns `false` when there is no VM attached, the
    /// VM has reached `.failed`, the boot has not finished within the cap,
    /// or no `vmState` was wired in (so we cannot observe boot progress).
    ///
    /// Used by routed file/shell methods to bridge the ~5s window between
    /// app launch and `linuxVMBootState == .ready`. Without this, agent
    /// commands fired during the first ~5s either fail with `vmNotReady`
    /// (commands that go through `vmRun`'s strict guard) or succeed
    /// against a serial console that has not produced a shell yet
    /// (commands that go through `LinuxVM.runCommand`'s `status` check —
    /// they return `"Error: VM is not running..."` with exit code `-1`).
    /// Both are bad UX during normal startup.
    ///
    /// The test-only `vmCommandRunnerOverride` is treated as "ready"
    /// without any waiting — the override is the mock VM, by definition
    /// it answers immediately. Production callers with `linuxVM == nil`
    /// AND no override get `false` so the routed method falls through to
    /// the in-process path.
    ///
    /// We poll instead of subscribing to `@Published` updates because the
    /// state lives on `VMState` (a separate `@MainActor` object) and the
    /// bridge already runs on the main actor — a 100ms poll on the same
    /// actor is essentially free, and avoids a Combine-cancellable that
    /// would need cleanup. A 30s default cap is conservative: typical
    /// Alpine boot resolves in ~2–4s post-mount; anything longer is a
    /// genuine wedge and should trip the fallback.
    private func awaitVMReady(timeout: TimeInterval = 30) async -> Bool {
        // Test-only override — treat the mock as instantly ready.
        if vmCommandRunnerOverride != nil { return true }
        guard linuxVM != nil else { return false }
        guard let state = vmState else {
            // No way to observe boot progress. The conservative choice is
            // to fall back to in-process I/O rather than hammer a VM we
            // can't see the state of.
            return false
        }
        // Fast path: already ready.
        if state.linuxVMBootState == .ready { return true }
        if case .failed = state.linuxVMBootState { return false }

        let deadline = Date().addingTimeInterval(timeout)
        // 100ms tick: short enough that a sub-second boot resolves before
        // the agent perceives any pause; long enough that we don't burn
        // the main actor with a tight loop.
        let pollInterval: UInt64 = 100_000_000 // 100ms in ns
        while Date() < deadline {
            // HIGH fix (deep-bug-hunt, from AgentOSBridge findings):
            // check Task.isCancelled to avoid a hot loop when the parent
            // task is cancelled (user presses Stop). Previously `try?`
            // swallowed CancellationError, causing Task.sleep to throw
            // immediately on every iteration until the 30s deadline.
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: pollInterval)
            switch state.linuxVMBootState {
            case .ready: return true
            case .failed: return false
            case .idle, .booting: continue
            }
        }
        return false
    }

    /// Decide whether a routed call should use the VM. Returns the
    /// VM-visible path when YES, `nil` when the caller should use the
    /// in-process path (either because the path resolves outside the
    /// share, or because the VM never came up within the boot cap).
    /// Logs the fallback exactly once per bridge lifetime.
    ///
    /// Throws on path traversal / outside-workspace — same failure
    /// semantics as `vmVisiblePath` / `containedURL`.
    private func resolveVMRoute(forAgentPath agentPath: String) async throws -> String? {
        guard vmMode else { return nil }
        // HIGH fix (deep-bug-hunt): after the first fallback fires, short-
        // circuit immediately instead of waiting 30s on every subsequent call.
        // Reset the latch when the VM actually reaches .ready.
        if didWarnAboutVMFallback {
            // Check if the VM has recovered since the last fallback.
            if let state = vmState, state.linuxVMBootState == .ready {
                didWarnAboutVMFallback = false
            } else {
                return nil
            }
        }
        guard let vmPath = try vmVisiblePath(forAgentPath: agentPath) else {
            return nil
        }
        if await awaitVMReady() {
            return vmPath
        }
        // VM never came up. Log once and let the caller fall back.
        if !didWarnAboutVMFallback {
            didWarnAboutVMFallback = true
            BiscuitsLog.vm.warning(
                "AgentOSBridge: VM boot did not reach .ready within the boot cap — falling back to in-process I/O for this and subsequent calls until VM recovers."
            )
        }
        return nil
    }
}
