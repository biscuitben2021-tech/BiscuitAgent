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

        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["npx", "-y", packageID]
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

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

        guard let result = response["result"] as? [String: Any],
              let content = result["content"] as? [[String: Any]] else {
            return "OK"
        }

        // Extract text content from MCP response
        return content.compactMap { block in
            if block["type"] as? String == "text" {
                return block["text"] as? String
            }
            return nil
        }.joined(separator: "\n")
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
        pipe.fileHandleForWriting.write(Data(message.utf8))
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
