// IDELSPServerProcess.swift — Spawn + manage a single language server
// subprocess. One instance per `(language, workspace)` pair.
// Location: Sources/Biscuits/v2/IDE/
//
// Per the v2 architecture, language servers run as host subprocesses.
// There is no Linux VM to tunnel through — the LSP plan's "vsock broker"
// design has no analogue in v2 because v2 IS the host. Each server
// process owns its own stdin/stdout pipe, its own message parser, and
// a table of in-flight requests so responses can be routed back to the
// correct awaiting continuation.
//
// Threading: `actor` — heavy I/O, serialises request sends and response
// dispatch. The readability handler hops back onto the actor for every
// incoming chunk.

import Foundation

actor IDELSPServerProcess {

    // MARK: - Identity

    /// Human-readable language tag, used in logs and errors. Matches the
    /// keys in `ServerRegistry.serverBinaries` (`python`, `rust`, ...).
    let language: String

    /// The executable path we launched. Kept for crash diagnostics.
    let executable: String

    /// Whether we successfully sent the `initialize` handshake. The server
    /// will reject other requests until we have.
    private(set) var isInitialized: Bool = false

    // MARK: - Process state

    private var process: Process?
    private var stdin: FileHandle?
    private var stdout: FileHandle?
    private var stderr: FileHandle?

    /// Parser that accumulates stdout bytes into complete LSP frames.
    private let parser = IDELSPMessageParser()

    /// FIFO queue of stdout chunks feeding the parser. The readability
    /// handler yields raw bytes into `stdoutContinuation`; a single
    /// long-lived processor Task drains the stream and calls
    /// `consumeStdout(_:)`. This is the serialization gate — spawning
    /// `Task { await self.consumeStdout(chunk) }` per callback does NOT
    /// preserve FIFO order (Swift makes no guarantee about the order in
    /// which suspended tasks resume on an actor), and the parser keeps
    /// stateful accumulation in `buffer`. A reordered chunk would corrupt
    /// the next LSP frame. Chatty servers (rust-analyzer, gopls) emit
    /// many chunks per frame, so the race is live in practice.
    private var stdoutContinuation: AsyncStream<Data>.Continuation?
    private var stdoutProcessorTask: Task<Void, Never>?

    /// In-flight requests keyed by our request ID. Continuations resume
    /// when the matching response arrives. Note that LSP servers can emit
    /// responses in any order, so we can't just queue FIFO.
    private var pendingRequests: [LSPRequestID: CheckedContinuation<LSPMessage, Error>] = [:]

    /// Monotonic counter for request IDs. LSP permits any JSON value; we
    /// stick to integers so the `id` field serialises compactly.
    private var nextRequestID: Int = 1

    // MARK: - Notification handler

    /// Closure invoked for every inbound server→client notification (no
    /// response expected). Set once at construction — multiplexing between
    /// multiple downstream listeners happens at a higher layer.
    var onNotification: ((LSPMessage) -> Void)?

    /// Closure invoked when the process terminates. Lets the registry
    /// clean up bookkeeping + optionally respawn.
    var onTerminated: ((Int32) -> Void)?

    // MARK: - Init

    init(language: String, executable: String) {
        self.language = language
        self.executable = executable
    }

    // MARK: - Spawn

    /// Launch the server. Throws if the binary can't be resolved or the
    /// Process() can't be started. After this returns, the server is up
    /// but `isInitialized` is still false — the caller must follow with
    /// `initialize(workspaceRoot:)`.
    func start(arguments: [String], workingDirectory: URL?) throws {
        guard process == nil else { return }  // already running

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let workingDirectory { proc.currentDirectoryURL = workingDirectory }

        // Sandbox-exec wrapping is intentionally skipped here. Language
        // servers spawn helper processes (npm scripts, build probes) that
        // our existing sandbox profile denies. We rely on:
        //   * Workspace path containment: only paths under the workspace
        //     root can reach the server via `IDELSPURIMapper.toURI`.
        //   * Permission matrix: `lsp_rename` and `lsp_code_action` are
        //     `.confirm` tier, so destructive follow-up requires user OK.
        //   * No network egress: the language servers don't call home
        //     except for update checks (off by default for the binaries
        //     we ship).

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Wire termination and readability handlers BEFORE we start the
        // process so we don't race a fast-exiting binary.
        proc.terminationHandler = { [weak self] p in
            let code = p.terminationStatus
            Task { [weak self] in
                await self?.handleTermination(code: code)
            }
        }

        // Build an AsyncStream feeding the stdout processor. The
        // readabilityHandler runs on a GCD serial source so callbacks
        // fire in order. We yield raw bytes DIRECTLY into the stream
        // from the handler (no actor hop — `yield(_:)` on an
        // AsyncStream.Continuation is a lock-guarded enqueue that
        // preserves call order). A single long-lived processor Task
        // drains the stream serially and feeds the stateful parser.
        //
        // Why this matters: the prior design spawned
        // `Task { await self?.consumeStdout(chunk) }` per callback.
        // Swift makes NO guarantee that suspended tasks resume on an
        // actor in enqueue order, so chunks could arrive at
        // `consumeStdout` out of order. Since the parser keeps a
        // stateful accumulating `buffer`, a reordered chunk splits
        // the next LSP length-prefixed frame and corrupts every
        // message after it. Chatty servers (rust-analyzer, gopls)
        // emit many chunks per frame, so the race is live in practice.
        let (stream, continuation) = AsyncStream<Data>.makeStream(
            bufferingPolicy: .unbounded
        )
        // Capture continuation locally for the nonisolated handler.
        // Note: `stdoutContinuation` on the actor is the SAME
        // continuation — stored only so `stop()` can finish it.
        self.stdoutContinuation = continuation
        self.stdoutProcessorTask = Task { [weak self] in
            for await chunk in stream {
                await self?.consumeStdout(chunk)
            }
        }

        // Capture continuation in the closure so the handler does
        // not need to hop through the actor to enqueue bytes.
        let handlerContinuation = continuation
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { return }
            handlerContinuation.yield(data)
        }

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else { return }
            Task { [weak self] in
                await self?.consumeStderr(line)
            }
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            // Tear down the stdout stream we wired above so the
            // processor task doesn't linger on a dead pipe.
            stdoutContinuation?.finish()
            stdoutContinuation = nil
            stdoutProcessorTask?.cancel()
            stdoutProcessorTask = nil
            throw LSPError.serverCrashed(language: language)
        }

        process = proc
        stdin = inPipe.fileHandleForWriting
        stdout = outPipe.fileHandleForReading
        stderr = errPipe.fileHandleForReading
    }

    /// Kill the server process. Safe to call even if already terminated.
    func stop() {
        // Drain the readability handler so GCD doesn't schedule further
        // chunks onto a dead pipe (see TunnelManager v2-L3 for the same
        // pattern).
        (stdout as FileHandle?)?.readabilityHandler = nil
        (stderr as FileHandle?)?.readabilityHandler = nil

        // Finish the stdout stream so the processor task exits its
        // `for await` loop. Cancel the task as a belt-and-braces
        // measure (yield-only streams don't honor cancellation mid-
        // drain but the task will exit on `finish()`).
        stdoutContinuation?.finish()
        stdoutContinuation = nil
        stdoutProcessorTask?.cancel()
        stdoutProcessorTask = nil

        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        stdin = nil
        stdout = nil
        stderr = nil

        // Fail every pending request with a crashed-server error so the
        // callers aren't left hanging on continuations that never resume.
        let frozen = pendingRequests
        pendingRequests.removeAll()
        for continuation in frozen.values {
            continuation.resume(throwing: LSPError.serverCrashed(language: language))
        }
        isInitialized = false
    }

    // MARK: - Send / Request

    /// Fire a request and await the response. Times out after
    /// `timeout` seconds — on timeout we abandon the pending entry and
    /// throw; a late response is dropped on the floor by `handleResponse`.
    func request(
        method: String,
        params: [String: Any]?,
        timeout: TimeInterval = 10.0
    ) async throws -> LSPMessage {
        guard process != nil else {
            throw LSPError.serverNotAvailable(language: language)
        }
        let id = nextID()
        let message = LSPMessage.request(id: id, method: method, params: params)

        // BUG FIX: Register the pending continuation BEFORE writing to the
        // server. Previously `writeMessage` could complete and the server
        // could respond fast enough that `consumeStdout` won the actor
        // re-entry race against the continuation registration — the
        // response was then silently dropped (no entry in pendingRequests)
        // and the caller hung until the timeout fired. The continuation
        // for `withCheckedThrowingContinuation` is captured synchronously
        // inside the body, so registering first then writing guarantees
        // FIFO: any response that arrives after the write will see the
        // continuation already in the table.
        return try await withCheckedThrowingContinuation { continuation in
            pendingRequests[id] = continuation

            do {
                try writeMessage(message)
            } catch {
                // Roll back the registration so the caller sees the write
                // failure, not a 10s timeout.
                pendingRequests.removeValue(forKey: id)
                continuation.resume(throwing: error)
                return
            }

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self else { return }
                await self.expireRequest(id: id, method: method, timeout: timeout)
            }
        }
    }

    /// Send a notification (no response). Used for `textDocument/didOpen`,
    /// `didChange`, `didClose`, etc.
    func notify(method: String, params: [String: Any]?) async throws {
        guard process != nil else {
            throw LSPError.serverNotAvailable(language: language)
        }
        let message = LSPMessage.notification(method: method, params: params)
        try writeMessage(message)
    }

    // MARK: - Initialize handshake

    /// Send `initialize` + `initialized`. Once this completes, `isInitialized`
    /// flips true and other methods are usable.
    func performInitializeHandshake(workspaceRoot: URL, clientCapabilities: [String: Any]) async throws {
        let rootURI = IDELSPURIMapper.uri(from: workspaceRoot)
        let params: [String: Any] = [
            "processId": NSNull(),
            "rootUri": rootURI,
            "capabilities": clientCapabilities,
            "workspaceFolders": [
                ["uri": rootURI, "name": workspaceRoot.lastPathComponent]
            ]
        ]
        _ = try await request(method: "initialize", params: params, timeout: 30.0)
        try await notify(method: "initialized", params: [:])
        isInitialized = true
    }

    /// Send `shutdown` + `exit` per the LSP spec. Graceful stop, called
    /// before `stop()` when the registry is evicting an idle server.
    func performShutdown() async {
        guard process != nil else { return }
        _ = try? await request(method: "shutdown", params: nil, timeout: 5.0)
        try? await notify(method: "exit", params: nil)
    }

    // MARK: - Inbound dispatch

    /// Stdout chunk arrived — feed into the parser and route complete
    /// frames by kind.
    private func consumeStdout(_ data: Data) async {
        let messages: [LSPMessage]
        do {
            messages = try parser.feed(data)
        } catch {
            // BUG FIX: previously we logged the parse failure and returned,
            // leaving the parser holding a stuck buffer (e.g. unparseable
            // headers, oversized frame, non-UTF-8 header block). Every
            // subsequent chunk would re-throw, the server would never make
            // progress, and outstanding `request()` calls would hang until
            // their per-call timeout. Treat irrecoverable parse failures
            // the same as a server crash — fail pending continuations and
            // tear the process down so callers see the error immediately
            // and the registry can respawn cleanly.
            BiscuitsLog.vm.error("LSP parse failure (\(self.language, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            await handleTermination(code: -1)
            return
        }
        for message in messages {
            if message.isResponse, let id = message.id {
                resumeResponse(id: id, message: message)
            } else if message.isNotification {
                onNotification?(message)
            } else {
                // Server-to-client request (e.g. `workspace/configuration`).
                // LSP requires us to respond; v1 ignores these — the server
                // will fall back to its defaults. Note in logs so we can
                // implement the ones that matter later.
                if let method = message.method {
                    BiscuitsLog.vm.info("LSP server→client request ignored: \(method, privacy: .public)")
                }
            }
        }
    }

    private func consumeStderr(_ line: String) async {
        // rust-analyzer and gopls are chatty on stderr with info-level
        // logs. Don't relay those as errors — record at debug verbosity so
        // real crashes are still visible.
        BiscuitsLog.vm.debug("LSP[\(self.language, privacy: .public)] stderr: \(line.trimmingCharacters(in: .whitespacesAndNewlines), privacy: .public)")
    }

    private func resumeResponse(id: LSPRequestID, message: LSPMessage) {
        guard let continuation = pendingRequests.removeValue(forKey: id) else {
            // Late response for a timed-out request. Safe to drop.
            return
        }
        if let errDict = message.error {
            let code = errDict["code"] as? Int ?? -32000
            let msg = errDict["message"] as? String ?? "unknown LSP error"
            continuation.resume(throwing: LSPError.rpcError(code: code, message: msg))
        } else {
            continuation.resume(returning: message)
        }
    }

    private func expireRequest(id: LSPRequestID, method: String, timeout: TimeInterval) {
        guard let continuation = pendingRequests.removeValue(forKey: id) else { return }
        continuation.resume(throwing: LSPError.timeout(method: method, seconds: timeout))
    }

    private func handleTermination(code: Int32) async {
        // BUG FIX: previously this only cleared pending requests but left
        // `process`, `stdin`, `stdout`, `stderr`, and the stdout processor
        // task wired. After the server died, subsequent `notify`/`request`
        // calls passed the `guard process != nil` check and only failed at
        // the write step — masking the crash behind a vague serverCrashed.
        // Worse, the stdout AsyncStream was never finished, so its
        // processor task leaked until the actor itself was deallocated.
        // Clear the process state so the server presents as fully dead.
        (stdout as FileHandle?)?.readabilityHandler = nil
        (stderr as FileHandle?)?.readabilityHandler = nil
        stdoutContinuation?.finish()
        stdoutContinuation = nil
        stdoutProcessorTask?.cancel()
        stdoutProcessorTask = nil
        process = nil
        stdin = nil
        stdout = nil
        stderr = nil

        // Fail every pending request; clear the table.
        let frozen = pendingRequests
        pendingRequests.removeAll()
        for continuation in frozen.values {
            continuation.resume(throwing: LSPError.serverCrashed(language: language))
        }
        isInitialized = false
        onTerminated?(code)
    }

    // MARK: - Writing

    private func writeMessage(_ message: LSPMessage) throws {
        guard let stdin else { throw LSPError.serverCrashed(language: language) }
        let data = try IDELSPJSONRPC.encode(message)
        do {
            try stdin.write(contentsOf: data)
        } catch {
            throw LSPError.serverCrashed(language: language)
        }
    }

    private func nextID() -> LSPRequestID {
        defer { nextRequestID += 1 }
        return .int(nextRequestID)
    }
}
