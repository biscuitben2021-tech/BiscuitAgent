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
    }

    // MARK: - Lifecycle

    func start() throws {
        try socket.start { [weak self] conn in
            let thread = Thread {
                self?.handleConnection(conn)
            }
            thread.name = "biscuits.daemon.conn"
            thread.start()
        }

        // Wire the host's broadcast hook so task state changes get pushed to
        // every subscriber.
        Task { @MainActor [weak self] in
            self?.host.broadcastHandler = { note in
                self?.broadcast(note)
            }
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

        while !conn.isClosed {
            let env: DaemonEnvelope
            do {
                let body = try conn.readFrame()
                env = try DaemonFrameCodec.decode(body)
            } catch UnixSocketError.peerClosed {
                if let key = subscriberKey { removeSubscriber(key: key) }
                return
            } catch {
                BiscuitsLog.assistant.error("DaemonServer read error: \(String(describing: error))")
                if let key = subscriberKey { removeSubscriber(key: key) }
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
            let providedToken = env.token ?? ""
            if providedToken != token {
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
                let response = dispatchOnMain(request: request)
                writeResponse(conn, response, correlationID: env.correlationID)
                if subscriberKey == nil {
                    return  // Non-subscribers: one round-trip and out.
                }
            }
        }
    }

    /// Bridge to MainActor for the host calls. Synchronous from the per-conn
    /// thread's perspective so the IO loop stays linear.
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
