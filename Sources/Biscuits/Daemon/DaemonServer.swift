import Foundation
import Combine

// MARK: - Daemon Server
//
// Lives inside the BiscuitsDaemon process. Owns the listening Unix socket,
// dispatches each incoming request to the right handler, and pushes
// notifications down every subscribed connection. The actual task execution
// is delegated to `DaemonTaskHost`; this file is the IPC layer only.
//
// Threading model:
// - The accept loop runs on a `DispatchQueue` inside `UnixSocketServer`.
// - Each accepted connection runs on its own `Thread`. The IO loop is
//   blocking; using a thread keeps the cooperative pool free.
// - State that's shared between connection threads (the subscriber map, the
//   shutdown flag) is guarded by a single `NSLock`.
// - All calls into `DaemonTaskHost` (which is @MainActor) bridge through a
//   `DispatchSemaphore` so the per-conn thread serializes its frames.

final class DaemonServer {
    private let socket: UnixSocketServer
    private let token: String
    private let host: DaemonTaskHost
    private let startTime: Date
    /// Captured at init from `host.stateMirror`. Read-only RPCs route
    /// through this — no MainActor hop, no semaphore wait. See
    /// `DaemonStateMirror.swift` for the rationale.
    private let stateMirror: DaemonStateMirror

    /// Active subscription connections, indexed by an arbitrary key. Each one
    /// has its own writeQueue so a slow consumer can't block other broadcasts.
    private var subscribers: [UUID: SubscriberConnection] = [:]
    private let stateLock = NSLock()

    /// Set to true once `shutdown()` has been called. Subsequent requests
    /// get a `daemonShuttingDown` error.
    private var isShuttingDown = false

    init(host: DaemonTaskHost, token: String) {
        self.socket = UnixSocketServer(path: DaemonProtocolConstants.socketPath)
        self.host = host
        self.token = token
        self.startTime = Date()
        // Capture the mirror reference up front so per-conn threads don't
        // have to go through `host` (which is @MainActor) just to find it.
        // `stateMirror` is `nonisolated` on `DaemonTaskHost`, so this read
        // is safe from any thread. The mirror itself is `@unchecked Sendable`
        // and serializes via its internal NSLock — see DaemonStateMirror.swift.
        self.stateMirror = host.stateMirror
    }

    // MARK: - Lifecycle

    @MainActor
    func start() throws {
        // BUG FIX: wire the host's broadcast hook BEFORE accepting connections.
        // The previous flow opened the listening socket first, then scheduled a
        // `Task { @MainActor in ... }` to install the handler. The Task could
        // run AFTER an early client connected and after `taskDidChange` fired
        // — any state transition in that window silently dropped its
        // notification. Since `start()` is invoked from `BiscuitsDaemon.runForever`
        // on the main actor already, marking the method `@MainActor` lets us
        // install the handler synchronously and only then open the socket. The
        // `host` is `@MainActor` too, so the assignment is now isolation-safe.
        host.broadcastHandler = { [weak self] note in
            self?.broadcast(note)
        }

        try socket.start { [weak self] conn in
            let thread = Thread {
                self?.handleConnection(conn)
            }
            thread.name = "biscuits.daemon.conn"
            thread.start()
        }

        BiscuitsLog.assistant.info("DaemonServer listening on \(DaemonProtocolConstants.socketPath, privacy: .public)")
    }

    func stop() {
        stateLock.lock()
        isShuttingDown = true
        let snapshot = subscribers
        subscribers.removeAll()
        stateLock.unlock()

        for (_, sub) in snapshot {
            sub.connection.close()
        }
        socket.stop()
    }

    // MARK: - Per-connection IO loop

    /// Runs on the per-conn background thread. Reads frames in a loop and
    /// dispatches each one. The connection stays open across multiple
    /// frames (so subscribe + N notifications work on one socket); for
    /// non-subscriber clients we close after one round-trip.
    private func handleConnection(_ conn: UnixSocketConnection) {
        defer { conn.close() }
        var subscriberKey: UUID? = nil

        // Centralised cleanup so every early-return path drops the
        // subscriber entry from the broadcast map. Before this consolidation
        // a protocol-version mismatch, auth failure, or shutdown-gate
        // rejection would `return` without removing the subscriber, leaving
        // a stale entry that the broadcast loop kept attempting to push
        // notifications onto a closed socket. (LOW-9.)
        defer {
            if let key = subscriberKey {
                removeSubscriber(key: key)
            }
        }

        while !conn.isClosed {
            let env: DaemonEnvelope
            do {
                let body = try conn.readFrame()
                env = try DaemonFrameCodec.decode(body)
            } catch UnixSocketError.peerClosed {
                // Cleanup runs via the centralised defer at the top
                // of this function — no explicit removeSubscriber needed.
                return
            } catch {
                BiscuitsLog.assistant.error("DaemonServer read error: \(String(describing: error))")
                return
            }

            // 0. Per-frame peer-uid revalidation. The original
            //    accept-time `getpeereid` already rejected foreign uids,
            //    but a trusted client process that forks (e.g. a
            //    Biscuits CLI tool that exec()'d curl without FD_CLOEXEC
            //    on its end) could leak the socket fd to a child running
            //    under a different security context. Re-checking every
            //    frame is the defense-in-depth that catches stale fds
            //    from defunct trusted processes.
            if !conn.validatePeerUID() {
                BiscuitsLog.assistant.error("DaemonServer: per-frame peer-uid revalidation failed — closing connection")
                return
            }

            // 1. Protocol version check.
            if env.protocolVersion != DaemonProtocolConstants.currentVersion {
                writeResponse(conn,
                    .error(.versionMismatch(
                        local: DaemonProtocolConstants.currentVersion,
                        remote: env.protocolVersion
                    )),
                    correlationID: env.correlationID
                )
                return
            }

            guard let request = env.request else {
                // Notifications/responses from the client are never expected.
                return
            }

            // 2. Auth gate.
            //
            // Constant-time comparison on the token. The socket is chmod 0600
            // so only the current user should reach this path, but a byte-by-
            // byte string `!=` leaks the token prefix through per-frame timing
            // if any local process (browser extension, homebrew service, even
            // a compromised curl wrapper) can open the socket. Matches the
            // posture we already hold for PIN/pairing-token compares.
            let providedToken = env.token ?? ""
            if !Self.constantTimeEquals(providedToken, token) {
                writeResponse(conn, .error(.unauthorized()), correlationID: env.correlationID)
                return
            }

            // 3. Shutdown gate.
            stateLock.lock()
            let shuttingDown = isShuttingDown
            stateLock.unlock()
            if shuttingDown && request != .shutdown {
                writeResponse(conn, .error(.shuttingDown()), correlationID: env.correlationID)
                return
            }

            // 4. Special-case subscribe / unsubscribe / shutdown so the per-conn
            //    loop can manage its own state. Everything else routes through
            //    `dispatchOnMain`.
            switch request {
            case .subscribe:
                if subscriberKey == nil {
                    let key = UUID()
                    let sub = SubscriberConnection(connection: conn)
                    addSubscriber(key: key, sub: sub)
                    subscriberKey = key
                }
                writeResponse(conn, .subscribed, correlationID: env.correlationID)
                continue  // Stay open for broadcasts.

            case .unsubscribe:
                if let key = subscriberKey {
                    removeSubscriberWithoutClosing(key: key)
                    subscriberKey = nil
                }
                writeResponse(conn, .unsubscribed, correlationID: env.correlationID)
                return

            case .shutdown:
                writeResponse(conn, .acknowledged, correlationID: env.correlationID)
                BiscuitsLog.assistant.info("DaemonServer shutdown requested — exiting")
                // Hop to MainActor so we can stop the host cleanly, then exit.
                DispatchQueue.main.async { [weak self] in
                    Task { @MainActor in
                        self?.host.stopAll()
                        self?.stop()
                        exit(0)
                    }
                }
                return

            default:
                // Read-only RPCs (`ping`, `status`, `listTasks`, `taskDetail`)
                // can be answered straight from the thread-safe state mirror.
                // No MainActor hop. No semaphore wait. The contention reason
                // is documented at the head of `DaemonStateMirror.swift` —
                // short version: the daemon's MainActor is also where every
                // autonomous task runs, so any RPC that bridges to MainActor
                // sits behind LLM streams that can run for minutes.
                if let mirrored = answerFromMirror(request: request) {
                    writeResponse(conn, mirrored, correlationID: env.correlationID)
                } else {
                    // Mutating RPC (`submit`, `stop`, `stopAll`) — these
                    // operate on the live object graph and must run on
                    // MainActor.
                    let response = dispatchOnMain(request: request)
                    writeResponse(conn, response, correlationID: env.correlationID)
                }
                if subscriberKey == nil {
                    return  // Non-subscribers: one round-trip and out.
                }
            }
        }
    }

    /// Try to answer the request from the thread-safe mirror without crossing
    /// into MainActor. Returns `nil` when the request is a mutating one that
    /// must go through `dispatchOnMain`.
    private func answerFromMirror(request: DaemonRequest) -> DaemonResponse? {
        switch request {
        case .ping:
            // Uptime is recomputed inside `currentStatus()` against the live
            // wall-clock so the value is fresh even between mirror updates.
            return .pong(uptime: stateMirror.currentStatus().uptimeSeconds)
        case .status:
            return .status(stateMirror.currentStatus())
        case .listTasks:
            return .taskList(stateMirror.currentSummaries())
        case .taskDetail(let id):
            if let detail = stateMirror.currentDetail(taskID: id) {
                return .taskDetail(detail)
            } else {
                return .error(.unknownTask(id))
            }
        case .submitTask, .stopTask, .stopAllTasks,
             .subscribe, .unsubscribe, .shutdown:
            return nil
        }
    }

    /// Bridge to MainActor for mutating host calls (`submit`, `stop`,
    /// `stopAll`). Synchronous from the per-conn thread's perspective so the
    /// IO loop stays linear. Read-only RPCs must NEVER reach this path —
    /// they go through `answerFromMirror` instead.
    private func dispatchOnMain(request: DaemonRequest) -> DaemonResponse {
        let semaphore = DispatchSemaphore(value: 0)
        var captured: DaemonResponse = .acknowledged
        Task { @MainActor [host] in
            captured = await Self.runHostRequest(request, host: host)
            semaphore.signal()
        }
        semaphore.wait()
        return captured
    }

    @MainActor
    private static func runHostRequest(_ request: DaemonRequest, host: DaemonTaskHost) async -> DaemonResponse {
        switch request {
        case .ping:
            return .pong(uptime: Date().timeIntervalSince(host.serverStartTime))

        case .status:
            return .status(host.snapshotStatus())

        case .listTasks:
            return .taskList(host.listTaskSummaries())

        case .submitTask(let payload):
            do {
                let id = try await host.submit(payload)
                return .taskSubmitted(taskID: id)
            } catch let err as DaemonError {
                return .error(err)
            } catch {
                return .error(.wrap(error))
            }

        case .stopTask(let id):
            if host.stop(taskID: id) {
                return .taskStopped(taskID: id)
            } else {
                return .error(.unknownTask(id))
            }

        case .stopAllTasks:
            host.stopAll()
            return .acknowledged

        case .taskDetail(let id):
            if let detail = host.detail(taskID: id) {
                return .taskDetail(detail)
            } else {
                return .error(.unknownTask(id))
            }

        case .subscribe, .unsubscribe, .shutdown:
            // These are handled by the per-conn loop directly, never routed here.
            return .acknowledged
        }
    }

    /// Length-safe, constant-time byte compare. Delegates to the shared
    /// `CryptoUtilities.constantTimeEquals` — see that file for rationale
    /// and implementation notes. Kept as a thin wrapper so existing
    /// `Self.constantTimeEquals` call sites don't have to change.
    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        CryptoUtilities.constantTimeEquals(a, b)
    }

    private func writeResponse(_ conn: UnixSocketConnection, _ response: DaemonResponse, correlationID: UUID) {
        let env = DaemonEnvelope.response(response, id: correlationID)
        guard let frame = try? DaemonFrameCodec.encode(env) else { return }
        do {
            try conn.writeAll(frame)
        } catch {
            BiscuitsLog.assistant.error("DaemonServer write error: \(String(describing: error))")
        }
    }

    // MARK: - Subscribers

    /// Per-subscriber wrapper. The write queue serializes broadcasts to one
    /// connection so a slow client can't reorder its own frame stream.
    final class SubscriberConnection {
        let connection: UnixSocketConnection
        let writeQueue: DispatchQueue
        init(connection: UnixSocketConnection) {
            self.connection = connection
            self.writeQueue = DispatchQueue(label: "biscuits.daemon.broadcast.\(connection.fd)")
        }
    }

    private func addSubscriber(key: UUID, sub: SubscriberConnection) {
        stateLock.lock()
        subscribers[key] = sub
        stateLock.unlock()
    }

    /// Remove and close the subscriber.
    private func removeSubscriber(key: UUID) {
        stateLock.lock()
        let sub = subscribers.removeValue(forKey: key)
        stateLock.unlock()
        sub?.connection.close()
    }

    /// Remove without closing — used by `unsubscribe` where the per-conn loop
    /// still owns the fd and will close it on its own.
    private func removeSubscriberWithoutClosing(key: UUID) {
        stateLock.lock()
        subscribers.removeValue(forKey: key)
        stateLock.unlock()
    }

    /// Push a notification to every connected subscriber. Called by the
    /// task host on every state change. Best-effort: a failed write closes
    /// that subscriber but doesn't bubble up.
    func broadcast(_ notification: DaemonNotification) {
        let env = DaemonEnvelope.notification(notification)
        guard let frame = try? DaemonFrameCodec.encode(env) else { return }

        stateLock.lock()
        let snapshot = Array(subscribers)
        stateLock.unlock()

        for (key, sub) in snapshot {
            sub.writeQueue.async { [weak self] in
                do {
                    try sub.connection.writeAll(frame)
                } catch {
                    self?.removeSubscriber(key: key)
                }
            }
        }
    }
}
