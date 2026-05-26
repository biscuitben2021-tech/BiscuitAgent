import Foundation

/// Manages running MCP server processes and communicates via JSON-RPC over stdin/stdout.
actor PluginExecutor {
    private var sessions: [String: PluginSession] = [:]
    private var requestID = 0

    enum PluginError: LocalizedError {
        case notRunning(String), startFailed(String), rpcError(String), timeout, invalidResponse
        var errorDescription: String? {
            switch self {
            case .notRunning(let id): return "Plugin '\(id)' is not running"
            case .startFailed(let m): return "Failed to start plugin: \(m)"
            case .rpcError(let m): return "Plugin RPC error: \(m)"
            case .timeout: return "Plugin call timed out"
            case .invalidResponse: return "Invalid response from plugin"
            }
        }
    }

    // MARK: - Lifecycle

    func start(manifest: PluginManifest, env: [String: String] = [:]) async throws -> PluginSession {
        if let existing = sessions[manifest.id] { return existing }

        let process = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        // WARNING: npx downloads and executes the package from npm with the full
        // privileges of the Biscuits process (not sandboxed in the VM). A typosquatted
        // or compromised npm package would have full filesystem access on the host Mac.
        // The environment is filtered to safe variables, but the code itself is untrusted.
        //
        // Bundled-local branch: when `manifest.bundledLocalPath` is non-nil, the
        // server source lives inside the .app bundle at a path we control
        // (resolved from `Bundle.module` by `BundledMCPToolsLoader`). The signed
        // bundle is read-only in normal installs and does not include node_modules,
        // so we first mirror the server into a writable runtime cache and run
        // `npm install --omit=dev` there with an isolated npm cache. Then we spawn
        // `node <runtime>/src/index.js`. This keeps first launch honest: a bundled
        // MCP server either really initializes and lists tools, or start() reports
        // the install/start error instead of claiming the plugin is usable.
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        if let bundledPath = manifest.bundledLocalPath {
            let runtime = try await prepareBundledRuntime(manifest: manifest, bundledEntrypointPath: bundledPath)
            process.arguments = ["node", runtime.entrypoint.path]
            process.currentDirectoryURL = runtime.root
        } else {
            // Validate the package ID against a basic allowlist pattern to reduce supply
            // chain attack surface. Only scoped packages (@scope/name) or simple package
            // names (alphanumeric, hyphens, dots, underscores) are allowed. This blocks
            // obvious injection vectors like shell metacharacters or path traversal.
            let packageID = manifest.mcpPackageID
            if !Self.isValidMCPPackageID(packageID) {
                throw PluginError.startFailed(
                    "Invalid MCP package ID '\(packageID)'. "
                    + "Only scoped npm packages (@scope/name) or simple package names "
                    + "(letters, numbers, hyphens, dots, underscores) are allowed."
                )
            }
            process.arguments = ["npx", "-y", packageID]
        }
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // Drain stderr asynchronously. If we leave the pipe attached with no
        // reader, npm/Node logs fill the 16-64 KB kernel buffer and the child
        // deadlocks on its next write(2) to stderr — every subsequent JSON-RPC
        // response over stdout stalls and the 30s sendRPC timeout fires. Log
        // the stderr lines at debug level so plugin startup errors surface.
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            if let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !line.isEmpty {
                BiscuitsLog.plugin.debug("[\(manifest.id, privacy: .public) stderr] \(line, privacy: .public)")
            }
        }

        // Set up environment — allowlist only safe, non-sensitive variables.
        // Plugin-specific vars (from the env parameter) are added explicitly by
        // the caller based on the manifest's envVarKeys, so they contain only
        // what the plugin declared it needs. Never pass through API keys, tokens,
        // or credentials from the parent process.
        let allowedKeys: Set<String> = [
            "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR",
            "TERM", "LANG", "LC_ALL", "LC_CTYPE",
            "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME",
            "NODE_PATH", "NPM_CONFIG_PREFIX", "NVM_DIR"
        ]
        let parentEnv = ProcessInfo.processInfo.environment
        var processEnv: [String: String] = [:]
        for key in allowedKeys {
            if let value = parentEnv[key] { processEnv[key] = value }
        }
        for (k, v) in env { processEnv[k] = v }
        process.environment = processEnv

        do {
            try process.run()
        } catch {
            throw PluginError.startFailed(error.localizedDescription)
        }

        // Give the process a moment to start
        try? await Task.sleep(nanoseconds: 500_000_000)

        guard process.isRunning else {
            throw PluginError.startFailed("Process exited immediately")
        }

        var session = PluginSession(
            pluginID: manifest.id,
            manifest: manifest,
            process: process,
            stdinPipe: stdinPipe,
            stdoutPipe: stdoutPipe,
            tools: []
        )

        sessions[manifest.id] = session

        // Initialize the MCP session
        let tools = try await initialize(session: session)
        session.tools = tools
        sessions[manifest.id] = session

        return session
    }

    // MARK: - Bundled MCP runtime preparation

    private struct BundledRuntime {
        let root: URL
        let entrypoint: URL
    }

    /// Prepare a bundled MCP server for execution.
    ///
    /// The bundled resources are source files only. Node cannot import
    /// `@modelcontextprotocol/sdk` or package-specific deps until `node_modules`
    /// exists, and writing into a signed app bundle is the wrong place to create
    /// it. We mirror the bundle folder into app data and install deps there.
    private func prepareBundledRuntime(manifest: PluginManifest,
                                       bundledEntrypointPath: String) async throws -> BundledRuntime {
        let fm = FileManager.default
        let sourceEntrypoint = URL(fileURLWithPath: bundledEntrypointPath)
        let sourceRoot = sourceEntrypoint
            .deletingLastPathComponent()   // src
            .deletingLastPathComponent()   // <plugin id>

        let sourcePackage = sourceRoot.appendingPathComponent("package.json")
        guard fm.fileExists(atPath: sourcePackage.path),
              fm.fileExists(atPath: sourceEntrypoint.path) else {
            throw PluginError.startFailed("Bundled MCP source for '\(manifest.id)' is missing package.json or src/index.js")
        }

        let runtimeBase = BiscuitsStorage.directory(named: "v2/BundledMCPRuntime")
        let runtimeRoot = runtimeBase.appendingPathComponent(manifest.id, isDirectory: true)
        let markerURL = runtimeRoot.appendingPathComponent(".biscuits-source-fingerprint")
        let fingerprint = Self.bundledSourceFingerprint(sourceRoot: sourceRoot)
        let existingFingerprint = (try? String(contentsOf: markerURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let nodeModules = runtimeRoot.appendingPathComponent("node_modules", isDirectory: true)

        if existingFingerprint != fingerprint || !fm.fileExists(atPath: nodeModules.path) {
            try? fm.removeItem(at: runtimeRoot)
            try fm.createDirectory(at: runtimeRoot, withIntermediateDirectories: true)
            try Self.copyBundledSource(from: sourceRoot, to: runtimeRoot)
            try await Self.installBundledDependencies(runtimeRoot: runtimeRoot, pluginID: manifest.id)
            try fingerprint.write(to: markerURL, atomically: true, encoding: .utf8)
        }

        let runtimeEntrypoint = runtimeRoot.appendingPathComponent("src/index.js")
        guard fm.fileExists(atPath: runtimeEntrypoint.path) else {
            throw PluginError.startFailed("Prepared bundled MCP runtime for '\(manifest.id)' has no src/index.js")
        }
        return BundledRuntime(root: runtimeRoot, entrypoint: runtimeEntrypoint)
    }

    private static func copyBundledSource(from sourceRoot: URL, to runtimeRoot: URL) throws {
        let fm = FileManager.default
        let entries = try fm.contentsOfDirectory(at: sourceRoot, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
        for entry in entries {
            let name = entry.lastPathComponent
            if name == "node_modules" || name == ".DS_Store" || name == "audit.log" { continue }
            let dest = runtimeRoot.appendingPathComponent(name, isDirectory: false)
            try fm.copyItem(at: entry, to: dest)
        }
    }

    private static func installBundledDependencies(runtimeRoot: URL, pluginID: String) async throws {
        let cacheDir = runtimeRoot.appendingPathComponent(".npm-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let hasLock = FileManager.default.fileExists(atPath: runtimeRoot.appendingPathComponent("package-lock.json").path)
        let npmCommand = hasLock ? "ci" : "install"
        let args = ["npm", npmCommand, "--omit=dev", "--no-audit", "--no-fund"]

        let result = try await ProcessRunner.runCapturing(
            executable: "/usr/bin/env",
            arguments: args,
            environment: npmInstallEnvironment(cacheDir: cacheDir),
            currentDirectory: runtimeRoot,
            timeout: 300
        )
        guard result.exitCode == 0 else {
            let stderr = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            let stdout = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = stderr.isEmpty ? stdout : stderr
            throw PluginError.startFailed(
                "npm \(npmCommand) failed for bundled MCP '\(pluginID)' (exit \(result.exitCode)): \(String(detail.prefix(800)))"
            )
        }
    }

    private static func npmInstallEnvironment(cacheDir: URL) -> [String: String] {
        let allowedKeys: Set<String> = [
            "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR",
            "TERM", "LANG", "LC_ALL", "LC_CTYPE",
            "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME",
            "NVM_DIR"
        ]
        let parent = ProcessInfo.processInfo.environment
        var env: [String: String] = [:]
        for key in allowedKeys {
            if let value = parent[key] { env[key] = value }
        }
        env["NPM_CONFIG_CACHE"] = cacheDir.path
        env["npm_config_cache"] = cacheDir.path
        env["NPM_CONFIG_AUDIT"] = "false"
        env["NPM_CONFIG_FUND"] = "false"
        return env
    }

    private static func bundledSourceFingerprint(sourceRoot: URL) -> String {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: sourceRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return sourceRoot.path
        }

        var parts: [String] = []
        for case let url as URL in enumerator {
            if url.pathComponents.contains("node_modules") { continue }
            if url.lastPathComponent == ".DS_Store" || url.lastPathComponent == "audit.log" { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }
            let rel = url.path.replacingOccurrences(of: sourceRoot.path + "/", with: "")
            let size = values?.fileSize ?? 0
            let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            parts.append("\(rel):\(size):\(String(format: "%.3f", mtime))")
        }
        return parts.sorted().joined(separator: "\n")
    }

    func stop(pluginID: String) async {
        guard let session = sessions[pluginID] else { return }
        // Send shutdown notification
        let shutdown: [String: Any] = ["jsonrpc": "2.0", "method": "shutdown", "id": nextID()]
        writeJSON(shutdown, to: session.stdinPipe)

        // Wait briefly for graceful shutdown
        try? await Task.sleep(nanoseconds: 200_000_000)

        if session.process.isRunning {
            session.process.terminate()
        }
        sessions.removeValue(forKey: pluginID)
    }

    func stopAll() async {
        for id in sessions.keys {
            await stop(pluginID: id)
        }
    }

    func isRunning(_ pluginID: String) -> Bool {
        sessions[pluginID]?.process.isRunning ?? false
    }

    func session(for pluginID: String) -> PluginSession? {
        sessions[pluginID]
    }

    // MARK: - MCP Protocol

    func initialize(session: PluginSession) async throws -> [MCPToolDef] {
        let request: [String: Any] = [
            "jsonrpc": "2.0",
            "id": nextID(),
            "method": "initialize",
            "params": [
                "protocolVersion": "2024-11-05",
                "capabilities": [:] as [String: Any],
                "clientInfo": ["name": "Biscuits", "version": "1.0.0"]
            ] as [String: Any]
        ]

        _ = try await sendRPC(request, to: session)

        // Send initialized notification
        let notification: [String: Any] = ["jsonrpc": "2.0", "method": "notifications/initialized"]
        writeJSON(notification, to: session.stdinPipe)

        // List tools
        let listRequest: [String: Any] = [
            "jsonrpc": "2.0",
            "id": nextID(),
            "method": "tools/list"
        ]

        let toolsResponse = try await sendRPC(listRequest, to: session)

        guard let result = toolsResponse["result"] as? [String: Any],
              let toolsArray = result["tools"] as? [[String: Any]] else {
            return []
        }

        return toolsArray.compactMap { dict in
            guard let name = dict["name"] as? String,
                  let desc = dict["description"] as? String else { return nil }
            return MCPToolDef(
                name: name,
                description: desc,
                inputSchema: dict["inputSchema"] as? [String: Any]
            )
        }
    }

    func callTool(pluginID: String, name: String, arguments: [String: Any]) async throws -> String {
        guard let session = sessions[pluginID] else {
            throw PluginError.notRunning(pluginID)
        }

        let request: [String: Any] = [
            "jsonrpc": "2.0",
            "id": nextID(),
            "method": "tools/call",
            "params": [
                "name": name,
                "arguments": arguments
            ] as [String: Any]
        ]

        let response = try await sendRPC(request, to: session)

        if let error = response["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "Unknown error"
            throw PluginError.rpcError(message)
        }

        guard let result = response["result"] as? [String: Any] else {
            // No `result` and no `error` — the server returned a malformed
            // JSON-RPC response. Surface a parse error rather than silently
            // claiming success ("OK"); the previous behaviour caused the
            // agent to believe a broken MCP server had completed the call.
            throw PluginError.rpcError("MCP server returned no result and no error for tools/call '\(name)' — response was \(response)")
        }

        // Per the MCP spec, a tool may signal an error via `result.isError`
        // while still returning a `content[]` describing what went wrong.
        // Surface that as an RPC error so the assistant treats it like one.
        let isError = (result["isError"] as? Bool) ?? false

        // Extract text content from the MCP response. Per spec, every block
        // has a `type` discriminator — "text", "image", "resource", etc.
        // We surface "text" blocks verbatim and describe the non-text block
        // kinds inline so the agent at least knows something came back.
        if let content = result["content"] as? [[String: Any]] {
            let pieces = content.compactMap { block -> String? in
                let kind = block["type"] as? String ?? "unknown"
                switch kind {
                case "text":
                    return block["text"] as? String
                case "image":
                    let mime = block["mimeType"] as? String ?? "image"
                    return "[image (\(mime)) — \(((block["data"] as? String)?.count ?? 0)) bytes base64]"
                case "resource":
                    let uri = (block["resource"] as? [String: Any])?["uri"] as? String ?? "?"
                    return "[resource: \(uri)]"
                default:
                    return "[\(kind) content block]"
                }
            }
            let text = pieces.joined(separator: "\n")
            if isError {
                throw PluginError.rpcError(text.isEmpty ? "MCP tool reported an error" : text)
            }
            return text.isEmpty ? "(MCP tool returned an empty content array)" : text
        }

        // No `content` array at all — uncommon but allowed when the tool's
        // result schema is purely structured. Surface the structured result
        // verbatim instead of silently dropping it on the floor.
        if isError {
            throw PluginError.rpcError("MCP tool reported an error with no content array: \(result)")
        }
        if let json = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: json, encoding: .utf8) {
            return str
        }
        return "(MCP tool returned a result with no decodable content)"
    }

    // MARK: - Package ID Validation

    /// Validate that an MCP package ID is a safe npm package reference.
    /// Accepts: scoped packages (@scope/name), simple names, and names
    /// with version suffixes (name@version). Rejects shell metacharacters,
    /// path traversal, and anything that doesn't look like a legitimate
    /// npm package identifier.
    private static func isValidMCPPackageID(_ id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Reject obvious shell injection vectors
        let forbidden: [Character] = [";", "&", "|", "`", "$", "(", ")", "{", "}", "<", ">", "!", "\\", "\n", "\r", "\0", " "]
        for ch in forbidden {
            if trimmed.contains(ch) { return false }
        }
        // Reject path traversal
        if trimmed.contains("..") { return false }
        // Must match: @scope/name[@version] or name[@version]
        // Scope: @[a-zA-Z0-9_-]+
        // Name: [a-zA-Z0-9._-]+
        // Version: @[a-zA-Z0-9._^~>=<-]+
        let pattern = #"^(@[a-zA-Z0-9_-]+/)?[a-zA-Z0-9._-]+(@[a-zA-Z0-9._^~>=<-]+)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        return regex.firstMatch(in: trimmed, range: range) != nil
    }

    // MARK: - Private

    private func nextID() -> Int {
        requestID += 1
        return requestID
    }

    private func writeJSON(_ dict: [String: Any], to pipe: Pipe) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let line = String(data: data, encoding: .utf8) else { return }
        let message = line + "\n"
        // FileHandle.write(_:) variants without `contentsOf:` raise an
        // *uncatchable* Objective-C `NSException` on broken pipe (EPIPE)
        // — when the plugin subprocess has died, the next write tears
        // down the host process. Use the throwing variant
        // (`write(contentsOf:)`, macOS 10.15.4+) and swallow errors:
        // the next read will time out and surface the failure cleanly.
        do {
            try pipe.fileHandleForWriting.write(contentsOf: Data(message.utf8))
        } catch {
            BiscuitsLog.assistant.warning("PluginExecutor: writeJSON failed (plugin likely exited) — \(error.localizedDescription, privacy: .public)")
        }
    }

    private func sendRPC(_ request: [String: Any], to session: PluginSession) async throws -> [String: Any] {
        writeJSON(request, to: session.stdinPipe)

        // Read response with timeout
        return try await withThrowingTaskGroup(of: [String: Any].self) { group in
            group.addTask {
                try await self.readJSONLine(from: session.stdoutPipe)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 30_000_000_000) // 30s timeout
                throw PluginError.timeout
            }

            guard let result = try await group.next() else {
                throw PluginError.invalidResponse
            }
            group.cancelAll()
            return result
        }
    }

    private func readJSONLine(from pipe: Pipe) async throws -> [String: Any] {
        let handle = pipe.fileHandleForReading

        // Use a `DispatchSourceRead` so the read is event-driven and doesn't block a global queue thread
        // forever if the plugin process dies between the request being written and the response arriving.
        // The outer `withThrowingTaskGroup` in sendRPC still enforces a 30s wall-clock timeout, but we
        // also need to actually be cancellable so that timeout doesn't leak a continuation.
        let buffer = ReadBuffer()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
                let source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: .global(qos: .userInitiated))
                buffer.source = source

                source.setEventHandler {
                    let available = Int(source.data)
                    guard available > 0 else { return }
                    var bytes = [UInt8](repeating: 0, count: available)
                    let n = bytes.withUnsafeMutableBufferPointer { ptr -> Int in
                        guard let base = ptr.baseAddress else { return 0 }
                        return read(handle.fileDescriptor, base, available)
                    }
                    if n <= 0 { return }
                    buffer.appendBytes(Array(bytes.prefix(n)))

                    // Try to extract a complete JSON line from the buffer
                    while let line = buffer.takeLine() {
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty { continue }
                        if let data = trimmed.data(using: .utf8),
                           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            source.cancel()
                            buffer.resumeOnce { cont.resume(returning: json) }
                            return
                        }
                    }
                }

                source.setCancelHandler {
                    // If cancelled before a result was delivered (e.g. timeout / task cancel),
                    // surface invalidResponse. The resumeOnce guard prevents double-resume if
                    // the event handler already delivered a result before the cancel fired.
                    buffer.resumeOnce { cont.resume(throwing: PluginError.invalidResponse) }
                }

                buffer.resumeSourceOnce()
            }
        } onCancel: {
            buffer.cancel()
        }
    }
}

/// Helper that buffers partial reads from a pipe and tracks whether the continuation has been resumed.
/// Used by `PluginExecutor.readJSONLine` to prevent double-resume and to deliver line-delimited JSON.
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - Every mutable field (`data`, `resumed`, `sourceResumed`) is read
//    and written exclusively inside `lock`-guarded blocks. The `source`
//    didSet observer also enters the lock to reset `sourceResumed`.
//  - The pipe's GCD source callback and the caller awaiting a JSON
//    line both enter the same lock before touching state.
// All mutation is gated through the private `lock: NSLock`.
private final class ReadBuffer: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    private var resumed = false
    /// Tracks whether the dispatch source has been resumed (started) to prevent
    /// double-resume, which would crash.
    private var sourceResumed = false
    var source: DispatchSourceRead? {
        didSet {
            lock.lock()
            sourceResumed = false
            lock.unlock()
        }
    }

    func appendBytes(_ bytes: [UInt8]) {
        lock.lock(); defer { lock.unlock() }
        data.append(contentsOf: bytes)
    }

    func takeLine() -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let nl = data.firstIndex(of: 0x0A) else { return nil }
        let lineData = data.subdata(in: data.startIndex..<nl)
        data.removeSubrange(data.startIndex...nl)
        return String(data: lineData, encoding: .utf8)
    }

    /// Resume the source exactly once. Prevents double-resume crashes when
    /// the source is set up but cancel() fires before or concurrently with
    /// the first resume.
    func resumeSourceOnce() {
        lock.lock()
        let shouldResume = !sourceResumed
        sourceResumed = true
        lock.unlock()
        if shouldResume {
            source?.resume()
        }
    }

    func resumeOnce(_ block: () -> Void) {
        lock.lock()
        let shouldRun = !resumed
        resumed = true
        lock.unlock()
        if shouldRun { block() }
    }

    func cancel() {
        lock.lock()
        let src = source
        let wasResumed = sourceResumed
        // Mark as resumed so no one else tries to resume it after we cancel
        sourceResumed = true
        lock.unlock()
        // Only cancel if the source was actually resumed (started). Cancelling
        // a source that was never resumed is a no-op on most platforms, but
        // explicitly guarding prevents edge cases with orphaned sources.
        if let src, wasResumed {
            src.cancel()
        } else if let src, !wasResumed {
            // Source was never started — resume it first so cancel can fire
            // the cancel handler and deliver the continuation.
            src.resume()
            src.cancel()
        }
    }
}
