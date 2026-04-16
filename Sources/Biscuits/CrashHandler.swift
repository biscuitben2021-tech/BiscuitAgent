import Foundation

// MARK: - Global Crash Handler

/// Installs signal and uncaught-exception handlers that write a crash log
/// to ~/Library/Application Support/Biscuits/crash_logs/ before the
/// process terminates.
final class CrashHandler {

    // MARK: - Public API

    /// Call once, early in the app lifecycle (e.g. in `@main init` or
    /// `applicationDidFinishLaunching`).
    static func install() {
        // Objective-C uncaught exception handler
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

        // POSIX signal handlers
        let signals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGFPE, SIGILL, SIGTRAP]
        for sig in signals {
            signal(sig) { caughtSignal in
                let name = CrashHandler.signalName(caughtSignal)
                let info = """
                Fatal Signal: \(name) (\(caughtSignal))
                Thread: \(Thread.current)
                Stack:
                \(Thread.callStackSymbols.joined(separator: "\n"))
                """
                CrashHandler.writeCrashLog(info)

                // Re-raise with default handler so the OS can generate its own
                // crash report and the process exits with the correct status.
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
        try? content.write(to: file, atomically: true, encoding: .utf8)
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
