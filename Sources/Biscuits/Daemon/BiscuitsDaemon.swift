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
    /// Main entry point. Never returns under normal operation — call `exit(_:)`
    /// or send SIGTERM to stop. Returns to the caller only on a startup error
    /// so `main.swift` can print a useful diagnostic and exit non-zero.
    static func runForever() -> Never {
        // Set the daemon-mode environment marker so any subsystem that asks
        // can short-circuit GUI-only initialization paths.
        setenv("BISCUITS_DAEMON_MODE", "1", 1)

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
        // taking over the main thread before the runloop starts.
        let hostBox = MainActorBox<DaemonTaskHost>()
        let serverBox = MainActorBox<DaemonServer>()
        let monitorBox = MainActorBox<SleepWakeMonitor>()

        let setupSemaphore = DispatchSemaphore(value: 0)
        var setupError: Error?

        Task { @MainActor in
            do {
                let governor = ResourceGovernor()
                governor.install()

                let host = DaemonTaskHost(resourceGovernor: governor)
                hostBox.value = host

                // When the resource governor crosses its CPU cap, pause every
                // running task to give the rest of the system breathing room.
                // The host's `pauseAll` is reversible — wake/CPU-recovery
                // can call `resumeAll` to bring tasks back.
                governor.pauseHandler = { [weak host] in
                    host?.pauseAll()
                }

                let server = DaemonServer(host: host, token: token)
                try server.start()
                serverBox.value = server

                let monitor = SleepWakeMonitor()
                monitor.onWillSleep = { [weak host] in
                    host?.pauseAll()
                }
                monitor.onDidWake = { [weak host] in
                    host?.resumeAll()
                }
                monitor.start()
                monitorBox.value = monitor
            } catch {
                setupError = error
            }
            setupSemaphore.signal()
        }
        setupSemaphore.wait()

        if let error = setupError {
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
        var action = sigaction()
        action.__sigaction_u.__sa_handler = BiscuitsDaemonSignalHandler
        sigemptyset(&action.sa_mask)
        action.sa_flags = 0
        sigaction(SIGTERM, &action, nil)
        sigaction(SIGINT, &action, nil)
    }

    /// Called from the C signal handler. Removes the PID file and exits.
    fileprivate static func handleTerminationSignal(_ sig: Int32) {
        // Best-effort cleanup. We can't take locks here (signal context),
        // so we just unlink the PID and let the OS reclaim the rest.
        removePIDFile()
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

/// Tiny mutable box used to ferry @MainActor-built objects out of the setup
/// task into the surrounding sync scope. Without it the synchronous main
/// thread couldn't keep references alive past the await boundary.
private final class MainActorBox<T: AnyObject>: @unchecked Sendable {
    var value: T?
}
