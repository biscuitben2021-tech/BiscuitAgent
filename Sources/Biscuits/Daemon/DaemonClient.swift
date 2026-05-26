import Foundation
import Combine

// MARK: - Daemon Client
//
// Async/await wrapper around `UnixSocketClient`. Used by the GUI process to
// talk to the daemon over the Unix domain socket. Connections are short-lived
// (one request → one response) for the basic RPC calls; the streaming
// `subscribe` flow keeps the socket open and feeds notifications into a
// Combine subject that the menu bar item can render.
//
// Lifetime model: instances are cheap. The GUI keeps one long-lived
// `DaemonClient` shared via `AppCoordinator.daemonClient`. It does NOT pin a
// connection — every RPC opens, talks, closes. This keeps the daemon free to
// restart at any time without leaving stale fds in the GUI.

@MainActor
final class DaemonClient: ObservableObject {
    /// True when the daemon answered the most recent ping. Drives the menu
    /// bar tint and the "background daemon: running / stopped" pill in
    /// settings. Updated by `pollHealth()` and after every successful RPC.
    @Published private(set) var isDaemonReachable: Bool = false
    /// Last status snapshot returned by the daemon. Cleared when the daemon
    /// becomes unreachable so stale numbers don't sit on the menu bar.
    @Published private(set) var lastStatus: DaemonStatus?
    /// Live task list — updated by `subscribe()` and after `submitTask`.
    @Published private(set) var tasks: [DaemonTaskSummary] = []
    /// Most recent error surfaced from the daemon. Used by the GUI to show
    /// a one-shot toast/banner.
    @Published private(set) var lastError: String?

    /// Stream subject that the menu bar item subscribes to. Each event is
    /// fired on the main actor.
    let notifications = PassthroughSubject<DaemonNotification, Never>()

    private let socketPath: String
    private var pollTimer: Timer?
    /// Long-lived subscription connection used by `subscribe()`. Stored so
    /// we can disconnect on `unsubscribe()` / app exit.
    private var subscriptionConnection: UnixSocketConnection?
    private var subscriptionThread: Thread?

    init(socketPath: String = DaemonProtocolConstants.socketPath) {
        self.socketPath = socketPath
    }

    deinit {
        // BUG FIX: Foundation `Timer.invalidate()` per Apple docs MUST be
        // called from the thread on which the timer was installed (the
        // main runloop, here). Calling it from a background-thread deinit
        // races the runloop's source removal and has been observed to
        // crash on shutdown. Hop to main via DispatchQueue (which CAN
        // carry the Timer reference since this isn't a Sendable boundary
        // — DispatchQueue.async captures aren't required to be Sendable
        // outside Swift concurrency).
        //
        // Deinit-vs-async-dispatch ordering: the captured `timer` outlives
        // the DaemonClient — but Timer's fire callback already holds
        // `[weak self]` (see `startHealthPolling`), so a fire racing the
        // invalidate is a benign no-op (weak self is nil → the closure
        // body returns immediately). A future refactor that replaces the
        // Timer with a structured-concurrency Task would let cancellation
        // ride the same actor as the deinit; for now the local copy +
        // weak-self invariant is the surgical safety net.
        if let timer = pollTimer {
            DispatchQueue.main.async { timer.invalidate() }
        }
        // Subscription connection is owned by us; closing the fd is safe to
        // do off-main since UnixSocketConnection.close() is idempotent and
        // doesn't touch any actor-isolated state.
        subscriptionConnection?.close()
    }

    // MARK: - Health polling

    /// Start a background timer that pings the daemon every `interval` seconds
    /// and republishes the status. Used by the menu bar to keep the dot fresh.
    func startHealthPolling(interval: TimeInterval = 5) {
        stopHealthPolling()
        // Kick a poll right away so the GUI doesn't wait `interval` for
        // first-paint.
        Task { await self.pollHealth() }
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.pollHealth() }
        }
        pollTimer = timer
        // Run on common modes so the timer keeps firing while menus are open.
        RunLoop.main.add(timer, forMode: .common)
    }

    func stopHealthPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// One-shot health probe. Called by the timer above and after every RPC.
    func pollHealth() async {
        do {
            let resp = try await call(.status)
            if case .status(let status) = resp {
                self.isDaemonReachable = true
                self.lastStatus = status
                // Refresh task list opportunistically.
                if let listResp = try? await call(.listTasks),
                   case .taskList(let summaries) = listResp {
                    self.tasks = summaries
                }
                self.lastError = nil
                // Re-subscribe if the long-lived notification connection
                // dropped — this covers two cases:
                //   (1) The daemon restarted and our prior connection went
                //       silent. The new daemon has no record of our
                //       subscription, so we need to re-`.subscribe`.
                //   (2) The daemon token rotated (uninstall/reinstall,
                //       manual `daemon.token` delete). Our subscription
                //       reuses the OLD token snapshot taken at subscribe()
                //       time, so the daemon's auth check now rejects every
                //       frame. The read loop catches the close and we
                //       re-subscribe here with `DaemonTokenStore.load()`
                //       — which picks up the fresh token from disk.
                if subscriptionConnection == nil {
                    subscribe()
                }
            }
        } catch {
            self.isDaemonReachable = false
            self.lastStatus = nil
            self.tasks = []
            // Don't set lastError here — silent unreachability is normal when
            // the daemon hasn't been started yet, and we don't want to spam
            // the GUI with toasts on every failed poll.
        }
    }

    // MARK: - High-level RPCs

    /// Submit a long-running task to the daemon. Returns the assigned task id.
    /// Throws on auth failure or daemon-side validation error.
    func submitTask(_ payload: SubmitTaskPayload) async throws -> UUID {
        let resp = try await call(.submitTask(payload))
        switch resp {
        case .taskSubmitted(let id):
            // Optimistically refresh the task list so the menu bar updates
            // before the next poll.
            await pollHealth()
            return id
        case .error(let err):
            self.lastError = err.message
            throw err
        default:
            throw DaemonError(code: .internalError, message: "Unexpected response: \(resp)")
        }
    }

    /// Stop a single task. Idempotent on the daemon side.
    func stopTask(_ taskID: UUID) async throws {
        let resp = try await call(.stopTask(taskID: taskID))
        if case .error(let err) = resp {
            self.lastError = err.message
            throw err
        }
        await pollHealth()
    }

    /// Emergency: stop every running task. Wired to the menu bar's red button.
    func stopAllTasks() async throws {
        let resp = try await call(.stopAllTasks)
        if case .error(let err) = resp {
            self.lastError = err.message
            throw err
        }
        await pollHealth()
    }

    /// Fetch full detail for one task — including recent log lines.
    func taskDetail(_ taskID: UUID) async throws -> DaemonTaskDetail {
        let resp = try await call(.taskDetail(taskID: taskID))
        switch resp {
        case .taskDetail(let detail): return detail
        case .error(let err): throw err
        default:
            throw DaemonError(code: .internalError, message: "Unexpected response: \(resp)")
        }
    }

    /// Politely ask the daemon to shut down. The launchd plist will restart
    /// it on next boot if `KeepAlive=true`; this is mostly used by the
    /// uninstall flow.
    func shutdownDaemon() async throws {
        let resp = try await call(.shutdown)
        if case .error(let err) = resp {
            // shuttingDown is expected if multiple shutdowns race.
            if err.code != .daemonShuttingDown {
                self.lastError = err.message
                throw err
            }
        }
        self.isDaemonReachable = false
        self.lastStatus = nil
    }

    // MARK: - Subscription stream

    /// Open a long-lived connection and pump notifications into the
    /// `notifications` subject until `unsubscribe()` is called or the daemon
    /// closes its end. Caller is expected to call this once on app start.
    func subscribe() {
        guard subscriptionConnection == nil else { return }
        guard let token = DaemonTokenStore.load() else {
            // No token yet — daemon hasn't been started. The poll loop will
            // pick up the connection once the daemon comes online.
            return
        }

        let client = UnixSocketClient(path: socketPath)
        do {
            try client.connect()
        } catch {
            return
        }
        guard let conn = client.connection else { return }
        subscriptionConnection = conn

        // Send the subscribe request.
        do {
            let env = DaemonEnvelope.request(.subscribe, token: token)
            let frame = try DaemonFrameCodec.encode(env)
            try conn.writeAll(frame)
        } catch {
            conn.close()
            subscriptionConnection = nil
            return
        }

        // Read frames in a background thread; bridge to MainActor when
        // publishing notifications. We use Thread (not Task) because the
        // read loop is blocking and shouldn't squat on a cooperative pool.
        // Capture the connection and a weak self up front so the Sendable
        // thread closure never touches MainActor-isolated `self.subscriptionConnection`.
        let capturedConn = conn
        let thread = Thread { [weak self] in
            while !capturedConn.isClosed {
                do {
                    let body = try capturedConn.readFrame()
                    let env = try DaemonFrameCodec.decode(body)
                    if let note = env.notification {
                        let captured = note
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.notifications.send(captured)
                            self.applyNotificationLocally(captured)
                        }
                    } else if let resp = env.response,
                              case .error(let err) = resp,
                              err.code == .unauthorized {
                        // Auth rejected — most likely the daemon token
                        // rotated (uninstall/reinstall, manual
                        // `daemon.token` delete) and our cached token is
                        // stale. Close the connection so `pollHealth`
                        // sees `subscriptionConnection == nil` on its
                        // next tick and re-subscribes with a fresh token
                        // via `DaemonTokenStore.load()`. Without this
                        // tear-down, the read loop would silently
                        // discard every error response (no
                        // `notification` to publish) and never recover.
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.subscriptionConnection?.close()
                            self.subscriptionConnection = nil
                            self.lastError = "Subscription rejected — token rotated; will re-subscribe on next poll"
                        }
                        return
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.subscriptionConnection?.close()
                        self.subscriptionConnection = nil
                    }
                    return
                }
            }
        }
        thread.name = "biscuits.daemon.subscribe"
        thread.start()
        subscriptionThread = thread
    }

    func unsubscribe() {
        guard let conn = subscriptionConnection else { return }
        if let token = DaemonTokenStore.load() {
            let env = DaemonEnvelope.request(.unsubscribe, token: token)
            if let frame = try? DaemonFrameCodec.encode(env) {
                _ = try? conn.writeAll(frame)
            }
        }
        conn.close()
        subscriptionConnection = nil
        subscriptionThread = nil
    }

    /// Update local mirrors when a push notification arrives so the menu bar
    /// updates without waiting for the next poll.
    private func applyNotificationLocally(_ note: DaemonNotification) {
        switch note {
        case .taskStateChanged(let summary):
            if let idx = tasks.firstIndex(where: { $0.id == summary.id }) {
                tasks[idx] = summary
            } else {
                tasks.append(summary)
            }
        case .taskCompleted(let id, _):
            if let idx = tasks.firstIndex(where: { $0.id == id }) {
                let s = tasks[idx]
                tasks[idx] = DaemonTaskSummary(
                    id: s.id, title: s.title, state: .completed,
                    conversationID: s.conversationID, conversationTitle: s.conversationTitle,
                    createdAt: s.createdAt, updatedAt: Date(),
                    progress: 1.0, stepsCompleted: s.stepsTotal, stepsTotal: s.stepsTotal,
                    errorCount: s.errorCount
                )
            }
        case .taskFailed(let id, _):
            if let idx = tasks.firstIndex(where: { $0.id == id }) {
                let s = tasks[idx]
                tasks[idx] = DaemonTaskSummary(
                    id: s.id, title: s.title, state: .failed,
                    conversationID: s.conversationID, conversationTitle: s.conversationTitle,
                    createdAt: s.createdAt, updatedAt: Date(),
                    progress: s.progress, stepsCompleted: s.stepsCompleted, stepsTotal: s.stepsTotal,
                    errorCount: s.errorCount + 1
                )
            }
        case .daemonStateChanged(let status):
            self.lastStatus = status
            self.isDaemonReachable = status.isRunning
        case .taskLogLine:
            break  // Per-task log lines are pulled on demand via taskDetail.
        }
    }

    // MARK: - Low-level RPC

    /// Open a one-shot connection, write a request frame, read one response.
    /// All blocking I/O happens off the main actor on a detached task.
    private func call(_ request: DaemonRequest) async throws -> DaemonResponse {
        let path = socketPath
        let token = DaemonTokenStore.load() ?? ""
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<DaemonResponse, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let client = UnixSocketClient(path: path)
                    try client.connect()
                    guard let conn = client.connection else {
                        throw DaemonError(code: .internalError, message: "No connection after connect()")
                    }
                    defer { client.disconnect() }

                    let env = DaemonEnvelope.request(request, token: token)
                    let frame = try DaemonFrameCodec.encode(env)
                    try conn.writeAll(frame)

                    let body = try conn.readFrame()
                    let respEnv = try DaemonFrameCodec.decode(body)
                    if let resp = respEnv.response {
                        cont.resume(returning: resp)
                    } else if let err = respEnv.notification {
                        // Shouldn't happen — single-shot calls always get a
                        // response, never a notification.
                        cont.resume(throwing: DaemonError(
                            code: .internalError,
                            message: "Expected response, got notification: \(err)"
                        ))
                    } else {
                        cont.resume(throwing: DaemonError(
                            code: .internalError,
                            message: "Empty envelope"
                        ))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}
