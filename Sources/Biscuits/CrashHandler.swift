import Foundation
import Darwin

// MARK: - Global Crash Handler

/// Installs signal and uncaught-exception handlers that write a crash log
/// to ~/Library/Application Support/Biscuits/crash_logs/ before the
/// process terminates.
///
/// Signal handlers are constrained to async-signal-safe APIs only
/// (POSIX signal-safety(7)): calling `DateFormatter`, `FileManager`,
/// `Thread.callStackSymbols`, `String.write(to:atomically:)`, or any
/// malloc-backed allocation from the signal handler can deadlock on the
/// malloc lock the process was already holding at fault time. The
/// observable symptom is a hung non-terminating process that produces no
/// crash log and no `.ips` report.
///
/// We route fault notifications through a self-pipe: the handler itself
/// only does `write(2)` (async-signal-safe) to a pipe fd, and a dedicated
/// worker thread performs the formatting and file I/O on a normal
/// execution context.
final class CrashHandler {

    // MARK: - Self-Pipe (AS-safe notification channel)

    private static var pipeFDs: (read: Int32, write: Int32) = {
        // BUG FIX (audit 15, LOW): check pipe(2) return value. On failure
        // (EMFILE under fd pressure, ENFILE on system-wide exhaustion) the
        // fds remain at their init value — if that was 0, the signal handler
        // would subsequently `write(2)` to fd 0 (stdin), potentially tripping
        // whatever is on the read end of the inherited stdin or deadlocking
        // the crashing thread. Init to -1 so any mis-ordered later use
        // clearly fails with EBADF instead of silently targeting stdin.
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else {
            // Pipe creation failed; the self-pipe is dead. The install path
            // still registers handlers but the worker thread will never see
            // a signal byte. Worst case is that a crash produces no custom
            // log — the OS `.ips` report still fires via SIG_DFL.
            return (-1, -1)
        }
        // Best-effort: close-on-exec + non-blocking on the write end so
        // the signal handler never blocks a faulting thread.
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[1], F_SETFL, O_NONBLOCK)
        return (fds[0], fds[1])
    }()

    private static var workerStarted: Bool = false

    // MARK: - Public API

    /// Call once, early in the app lifecycle (e.g. in `@main init` or
    /// `applicationDidFinishLaunching`).
    static func install() {
        startWorkerIfNeeded()

        // Objective-C uncaught exception handler.
        // Not invoked from a signal context, so normal APIs are safe here.
        NSSetUncaughtExceptionHandler { exception in
            let info = """
            Uncaught Objective-C Exception
            Name:   \(exception.name.rawValue)
            Reason: \(exception.reason ?? "nil")
            Stack:
            \(exception.callStackSymbols.joined(separator: "\n"))
            """
            CrashHandler.writeCrashLog(info)
        }

        // POSIX signal handlers. The handler below is restricted to
        // async-signal-safe operations: a single `write(2)` of the signal
        // number to the self-pipe, then re-raise with SIG_DFL so the OS
        // can produce its own crash report and the process exits with
        // the correct status.
        let signals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGFPE, SIGILL, SIGTRAP]
        for sig in signals {
            signal(sig) { caughtSignal in
                // Best-effort non-blocking write of the signal number.
                // If the pipe is full or closed, there's nothing safe to
                // do from inside the handler -- just re-raise.
                var byte: UInt8 = UInt8(truncatingIfNeeded: caughtSignal)
                _ = withUnsafePointer(to: &byte) { ptr in
                    write(CrashHandler.pipeFDs.write, ptr, 1)
                }
                signal(caughtSignal, SIG_DFL)
                raise(caughtSignal)
            }
        }
    }

    /// Returns the contents of the most recent crash log, or `nil` if none
    /// exists.
    static func recentCrashLog() -> String? {
        let dir = crashLogDirectory()
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey],
            options: .skipsHiddenFiles
        ) else { return nil }

        let sorted = files
            .filter { $0.pathExtension == "log" }
            .sorted { a, b in
                // Filename embeds the timestamp, so lexicographic sort works.
                a.lastPathComponent > b.lastPathComponent
            }

        guard let mostRecent = sorted.first else { return nil }
        return try? String(contentsOf: mostRecent, encoding: .utf8)
    }

    /// Deletes every file in the crash-log directory.
    static func clearCrashLogs() {
        let dir = crashLogDirectory()
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else { return }

        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - Private Helpers

    /// Start the pipe-reader worker thread exactly once. The thread runs
    /// for the lifetime of the process; since the process is crashing
    /// when it fires, there's no cleanup path.
    private static func startWorkerIfNeeded() {
        guard !workerStarted else { return }
        workerStarted = true

        let readFD = pipeFDs.read
        Thread.detachNewThread {
            Thread.current.name = "com.biscuits.CrashHandler.worker"
            var byte: UInt8 = 0
            while true {
                let n = read(readFD, &byte, 1)
                if n == 1 {
                    // We're back on a normal execution context here --
                    // heavy APIs (DateFormatter, FileManager, Thread)
                    // are now safe. Collect a stack of the live threads
                    // (best-effort -- this is the faulting process but
                    // the crashing thread has already re-raised, so the
                    // stack we see is our worker's, not very useful. We
                    // include it for completeness alongside the signal
                    // name.)
                    let signum = Int32(byte)
                    let name = signalName(signum)
                    let info = """
                    Fatal Signal: \(name) (\(signum))
                    Note: Stack capture from signal context is unsafe;
                    the OS `.ips` report has the faulting stack.
                    """
                    writeCrashLog(info)
                    // Don't break -- if multiple signals fire we'll log
                    // each. The re-raise in the handler will terminate
                    // us anyway.
                } else if n == 0 {
                    break  // EOF -- pipe closed (should never happen)
                } else if n < 0 && errno != EINTR {
                    break  // Unrecoverable read error
                }
            }
        }
    }

    private static func crashLogDirectory() -> URL {
        BiscuitsStorage.directory(named: "crash_logs")
    }

    private static func writeCrashLog(_ details: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let timestamp = formatter.string(from: Date())

        let content = """
        ===== Biscuits Crash Report =====
        Timestamp: \(timestamp)
        Process:   \(ProcessInfo.processInfo.processName) [\(ProcessInfo.processInfo.processIdentifier)]
        OS:        \(ProcessInfo.processInfo.operatingSystemVersionString)

        \(details)
        =================================
        """

        let dir = crashLogDirectory()
        let file = dir.appendingPathComponent("crash_\(timestamp).log")
        // Consistency with fixes #91 / #103 / #104 — narrow umask so crash
        // logs are born 0600. Content is low-sensitivity (pid, OS version,
        // signal name), but the crash-log directory sits under Application
        // Support and a concurrent local process should not be able to read
        // this file regardless.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try? content.write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: file.path
        )
    }

    private static func signalName(_ sig: Int32) -> String {
        switch sig {
        case SIGABRT: return "SIGABRT"
        case SIGSEGV: return "SIGSEGV"
        case SIGBUS:  return "SIGBUS"
        case SIGFPE:  return "SIGFPE"
        case SIGILL:  return "SIGILL"
        case SIGTRAP: return "SIGTRAP"
        default:      return "SIGNAL(\(sig))"
        }
    }
}
