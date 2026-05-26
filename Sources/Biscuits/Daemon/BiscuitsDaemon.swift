import Foundation

// MARK: - BiscuitsDaemon Entry Point
//
// Called from `Sources/Biscuits/Evals/main.swift` when the binary is launched
// with `--daemon`. Builds the task host, the IPC server, the sleep/wake
// monitor, and the resource governor, then spins the main runloop forever.
//
// The daemon process is normally spawned by launchd via the plist installed
// by `DaemonControl.install()`. It can also be run directly from the command
// line for debugging:
//
//     Biscuits --daemon
//
// On startup the daemon writes its PID to `daemon.pid` so the GUI can detect
// "is the daemon already running" without having to poll the socket. The PID
// file is removed on clean shutdown.

enum BiscuitsDaemon {
    // BUG FIX (C4-8, deep bug hunt): pre-computed C-string buffer for the
    // PID file path. `handleTerminationSignal` runs inside a POSIX signal
    // handler where malloc, Foundation locks, and UserDefaults are all
    // forbidden (async-signal-unsafe). The previous code evaluated
    // `DaemonProtocolConstants.pidPath` inside the handler, which
    // transitively called UserDefaults, FileManager, URL allocation, and
    // createDirectory — any of which can deadlock when the signal interrupts
    // a thread mid-allocation or mid-lock. By pre-computing the path once
    // during runForever() (before signal handler installation), the handler
    // can call `unlink` on a static C buffer with zero allocation.
    private static var pidPathBuffer: [CChar] = []

    /// Main entry point. Never returns under normal operation — call `exit(_:)`
    /// or send SIGTERM to stop. Returns to the caller only on a startup error
    /// so `main.swift` can print a useful diagnostic and exit non-zero.
    static func runForever() -> Never {
        // Set the daemon-mode environment marker so any subsystem that asks
        // can short-circuit GUI-only initialization paths.
        setenv("BISCUITS_DAEMON_MODE", "1", 1)

        // Pre-compute the PID file path as a C string BEFORE installing
        // signal handlers, so the handler can use it without any Foundation
        // calls. This MUST happen before installSignalHandlers().
        pidPathBuffer = Array(DaemonProtocolConstants.pidPath.utf8CString)

        installSignalHandlers()
        writePIDFile()

        BiscuitsLog.assistant.info("BiscuitsDaemon starting (pid=\(ProcessInfo.processInfo.processIdentifier))")

        // The token must exist before any client can talk to us. We create
        // it on first launch and persist with chmod 0600. Failure here is
        // fatal — without auth we can't accept connections.
        let token: String
        do {
            token = try DaemonTokenStore.loadOrCreate()
        } catch {
            fatalStart("Failed to create auth token: \(error)")
        }

        // Build the host on the main actor. We use a semaphore so this
        // synchronous entry point can wait for the @MainActor work without
        // taking over the main thread before the runloop starts. The
        // built objects are retained inside `DaemonRuntime` (a @MainActor
        // singleton) so they live for the full process lifetime without
        // requiring an `@unchecked Sendable` handoff vehicle. The error
        // back-channel is a lock-guarded box (`Sendable` by construction)
        // so it can be set from the @MainActor task and read from the
        // surrounding sync scope after `setupSemaphore.wait()` returns.
        let setupSemaphore = DispatchSemaphore(value: 0)
        let setupErrorBox = SetupErrorBox()

        Task { @MainActor in
            do {
                let governor = ResourceGovernor()
                governor.install()

                let host = DaemonTaskHost(resourceGovernor: governor)
                DaemonRuntime.host = host

                // When the resource governor crosses its CPU cap, pause every
                // running task to give the rest of the system breathing room.
                // The host's `pauseAll` is reversible — wake/CPU-recovery
                // can call `resumeAll` to bring tasks back.
                governor.pauseHandler = { [weak host] in
                    host?.pauseAll()
                }

                let server = DaemonServer(host: host, token: token)
                try server.start()
                DaemonRuntime.server = server

                let monitor = SleepWakeMonitor()
                monitor.onWillSleep = { [weak host] in
                    host?.pauseAll()
                }
                monitor.onDidWake = { [weak host] in
                    host?.resumeAll()
                }
                monitor.start()
                DaemonRuntime.monitor = monitor
            } catch {
                setupErrorBox.set(error)
            }
            setupSemaphore.signal()
        }
        setupSemaphore.wait()

        if let error = setupErrorBox.value {
            fatalStart("BiscuitsDaemon setup failed: \(error)")
        }

        BiscuitsLog.assistant.info("BiscuitsDaemon ready — entering runloop")

        // Spin the main runloop forever. The IPC server's accept loop, the
        // resource governor's sample timer, and the sleep/wake monitor's
        // CFRunLoopSource all dispatch onto this loop.
        RunLoop.main.run()

        // Unreachable in practice — RunLoop.main.run() never returns.
        exit(0)
    }

    // MARK: - PID file

    private static func writePIDFile() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let str = "\(pid)\n"
        try? str.write(
            toFile: DaemonProtocolConstants.pidPath,
            atomically: true,
            encoding: .utf8
        )
    }

    private static func removePIDFile() {
        try? FileManager.default.removeItem(atPath: DaemonProtocolConstants.pidPath)
    }

    /// Read the PID file. Returns nil if the daemon isn't running or the
    /// file is stale. Used by the GUI to detect "daemon installed but
    /// crashed" without having to open a socket.
    static func readPIDFile() -> Int32? {
        guard let str = try? String(contentsOfFile: DaemonProtocolConstants.pidPath, encoding: .utf8) else {
            return nil
        }
        return Int32(str.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Signal handling

    /// Install handlers for SIGTERM/SIGINT so launchctl can stop us cleanly,
    /// and SIGPIPE so a closed peer doesn't crash the process.
    private static func installSignalHandlers() {
        // SIGPIPE → ignore. Without this, writing to a closed socket would
        // kill the daemon. The transport layer surfaces the EPIPE through
        // its normal error path instead.
        signal(SIGPIPE, SIG_IGN)

        // SIGTERM/SIGINT → graceful shutdown. We use sigaction with a tiny
        // C function pointer because Swift closures aren't @convention(c).
        //
        // sa_mask: block BOTH SIGTERM and SIGINT during handler execution
        // so a second signal cannot recurse into the handler mid-cleanup.
        // Without this, a SIGTERM arriving while a SIGINT handler is still
        // running between `unlink(2)` and `_exit(2)` would re-enter the
        // handler, double-unlink the (already-deleted) PID file (harmless
        // on its own), then `_exit(newsig)` with the second signal as the
        // exit code — bad signal-recursion hygiene historically responsible
        // for "fork+exec corrupted state" bugs in long-running daemons.
        var action = sigaction()
        action.__sigaction_u.__sa_handler = BiscuitsDaemonSignalHandler
        sigemptyset(&action.sa_mask)
        sigaddset(&action.sa_mask, SIGTERM)
        sigaddset(&action.sa_mask, SIGINT)
        action.sa_flags = 0
        sigaction(SIGTERM, &action, nil)
        sigaction(SIGINT, &action, nil)
    }

    /// Called from the C signal handler. Removes the PID file and exits.
    fileprivate static func handleTerminationSignal(_ sig: Int32) {
        // BUG FIX (C4-8, deep bug hunt): use the pre-computed C-string buffer
        // instead of evaluating `DaemonProtocolConstants.pidPath` here. The
        // prior code's `unlink(DaemonProtocolConstants.pidPath)` was NOT
        // async-signal-safe because `pidPath` is a computed property that
        // calls UserDefaults, FileManager, URL.appendingPathComponent, and
        // createDirectory — all of which allocate and take locks. The
        // pre-computed `pidPathBuffer` is a plain `[CChar]` array whose
        // storage was allocated once during `runForever()` before signal
        // handlers were installed.
        pidPathBuffer.withUnsafeBufferPointer { buf in
            if let baseAddress = buf.baseAddress {
                unlink(baseAddress)
            }
        }
        // Exit code convention: graceful termination via SIGTERM/SIGINT
        // should return 0 (success) rather than the raw signal number.
        // launchd interprets non-zero exits as crashes and can trigger
        // recovery escalation. Mapping SIGTERM=15 → exit code 15 was
        // observed to mis-cue launchd's crash recovery logic.
        if sig == SIGTERM || sig == SIGINT {
            _exit(0)
        }
        _exit(sig)
    }

    /// Logs a fatal startup error and aborts. Used by the synchronous setup
    /// path before the runloop starts.
    private static func fatalStart(_ message: String) -> Never {
        BiscuitsLog.assistant.error("BiscuitsDaemon FATAL: \(message, privacy: .public)")
        FileHandle.standardError.write(Data("BiscuitsDaemon FATAL: \(message)\n".utf8))
        removePIDFile()
        exit(1)
    }
}

// MARK: - C signal handler bridge

/// File-scope C function the sigaction handler points at. Forwards to the
/// Swift static method.
@_cdecl("BiscuitsDaemonSignalHandler")
private func BiscuitsDaemonSignalHandler(_ sig: Int32) {
    BiscuitsDaemon.handleTerminationSignal(sig)
}

// MARK: - Helpers

/// Holds strong references to the daemon's main-actor-built singletons
/// (host, server, monitor) so they survive past the setup `Task`'s body
/// for the full process lifetime. The `@MainActor` isolation IS the
/// synchronization — every read and write goes through the main actor,
/// so no `@unchecked Sendable` handoff vehicle is needed. None of the
/// fields are read from outside the @MainActor task; they only need to
/// retain the references against the runloop.
@MainActor
private enum DaemonRuntime {
    static var host: DaemonTaskHost?
    static var server: DaemonServer?
    static var monitor: SleepWakeMonitor?
}

/// Lock-guarded back-channel for setup errors. The setup task runs on the
/// main actor and writes via `set(_:)`; `runForever()` reads via `value`
/// from the surrounding sync scope after the semaphore has signalled. An
/// explicit `NSLock` provides the cross-thread synchronization that the
/// compiler can't see through the dispatch semaphore.
//
// MARK: - Concurrency
// `@unchecked Sendable` because the type holds mutable state
// (`_value: Error?`) and Swift's automatic `Sendable` check rejects any
// class with non-`let` stored properties. Every read and write enters the
// `lock`, and the dispatch semaphore in `runForever()` establishes
// happens-before from the @MainActor writer to the sync reader, so the
// observed value is always consistent.
private final class SetupErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Error?

    var value: Error? {
        lock.lock(); defer { lock.unlock() }
        return _value
    }

    func set(_ error: Error) {
        lock.lock(); defer { lock.unlock() }
        _value = error
    }
}
