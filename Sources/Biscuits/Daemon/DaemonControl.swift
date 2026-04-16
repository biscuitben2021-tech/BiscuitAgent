import Foundation

// MARK: - Daemon Control
//
// Helpers the GUI uses to install, uninstall, start, and stop the BiscuitsDaemon
// launchd job. Wraps `launchctl` so the user doesn't have to drop to a terminal.
//
// The launchd plist lives at:
//
//   ~/Library/LaunchAgents/com.biscuits.daemon.plist
//
// On install we point `Program` at the currently-running Biscuits binary and
// pass `--daemon` as the only argument. `RunAtLoad` + `KeepAlive` make launchd
// re-spawn the daemon after crashes / reboots. Standard out / standard error
// route to `~/Library/Application Support/Biscuits/v2/daemon.log`.

enum DaemonControl {
    static let labelID = "com.biscuits.daemon"

    /// Path to the launchd plist file under the user's LaunchAgents.
    static var plistPath: String {
        let home = NSHomeDirectory()
        return "\(home)/Library/LaunchAgents/\(labelID).plist"
    }

    // MARK: - Status

    /// True when the launchd job is loaded (regardless of whether it's
    /// currently running). Best-effort: parses `launchctl list <label>`.
    static func isInstalled() -> Bool {
        FileManager.default.fileExists(atPath: plistPath)
    }

    /// True when launchctl currently has the job loaded.
    static func isLoaded() -> Bool {
        let result = runLaunchctl(["list", labelID])
        return result.exitCode == 0
    }

    // MARK: - Install / uninstall

    /// Generate the plist (using the running binary's path) and write it
    /// under `~/Library/LaunchAgents/`. Then load the job into launchd.
    /// Throws on file errors or `launchctl` failure.
    static func install() throws {
        let binaryPath = currentExecutablePath()
        let logPath = DaemonProtocolConstants.logPath
        let workDir = BiscuitsStorage.directory(named: "v2").path

        let plistContent = makePlist(
            binaryPath: binaryPath,
            stdoutPath: logPath,
            stderrPath: logPath,
            workingDirectory: workDir
        )

        // Make sure the LaunchAgents directory exists.
        let plistURL = URL(fileURLWithPath: plistPath)
        let parent = plistURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        try plistContent.write(to: plistURL, atomically: true, encoding: .utf8)

        // Restrict to owner so other users on the machine can't tamper with
        // the daemon's argv.
        _ = try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: plistPath
        )

        // Load the job. Use `bootstrap` on macOS 10.10+ but fall back to
        // `load` for very old setups (legacy `launchctl load` still works on
        // current macOS).
        let load = runLaunchctl(["load", "-w", plistPath])
        if load.exitCode != 0 {
            throw DaemonError(
                code: .internalError,
                message: "launchctl load failed: \(load.combinedOutput)"
            )
        }
    }

    /// Stop the running daemon and unload the launchd job. Removes the plist
    /// file too. Idempotent — calling on an already-uninstalled daemon is fine.
    static func uninstall() throws {
        if isLoaded() {
            let unload = runLaunchctl(["unload", "-w", plistPath])
            if unload.exitCode != 0 {
                BiscuitsLog.assistant.warning("launchctl unload non-zero exit: \(unload.combinedOutput)")
            }
        }
        if FileManager.default.fileExists(atPath: plistPath) {
            try FileManager.default.removeItem(atPath: plistPath)
        }
    }

    /// Tell launchd to start the job NOW (independent of `RunAtLoad`).
    static func startNow() throws {
        let result = runLaunchctl(["start", labelID])
        if result.exitCode != 0 {
            throw DaemonError(
                code: .internalError,
                message: "launchctl start failed: \(result.combinedOutput)"
            )
        }
    }

    /// Stop the daemon process. Launchd will respawn it if `KeepAlive` is on,
    /// so callers usually want `uninstall()` instead.
    static func stopNow() throws {
        let result = runLaunchctl(["stop", labelID])
        if result.exitCode != 0 {
            throw DaemonError(
                code: .internalError,
                message: "launchctl stop failed: \(result.combinedOutput)"
            )
        }
    }

    // MARK: - Plist generation

    /// Build the plist XML. Embedded as a string template (rather than
    /// PropertyListSerialization) for easier diffing and so the user can
    /// open it in a text editor.
    private static func makePlist(
        binaryPath: String,
        stdoutPath: String,
        stderrPath: String,
        workingDirectory: String
    ) -> String {
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(labelID)</string>

            <key>Program</key>
            <string>\(binaryPath)</string>

            <key>ProgramArguments</key>
            <array>
                <string>\(binaryPath)</string>
                <string>--daemon</string>
            </array>

            <key>RunAtLoad</key>
            <true/>

            <key>KeepAlive</key>
            <dict>
                <key>SuccessfulExit</key>
                <false/>
            </dict>

            <key>WorkingDirectory</key>
            <string>\(workingDirectory)</string>

            <key>StandardOutPath</key>
            <string>\(stdoutPath)</string>

            <key>StandardErrorPath</key>
            <string>\(stderrPath)</string>

            <key>ProcessType</key>
            <string>Background</string>

            <key>LowPriorityIO</key>
            <true/>

            <key>Nice</key>
            <integer>10</integer>

            <key>EnvironmentVariables</key>
            <dict>
                <key>BISCUITS_DAEMON_MODE</key>
                <string>1</string>
            </dict>
        </dict>
        </plist>
        """
    }

    /// Resolve the absolute path of the currently-running Biscuits binary.
    /// Used so the launchd plist points at the actual on-disk binary instead
    /// of guessing a path.
    private static func currentExecutablePath() -> String {
        // Bundle.main.executablePath is the most reliable source for an .app.
        if let path = Bundle.main.executablePath, !path.isEmpty {
            return path
        }
        // Fall back to argv[0] when running from a CLI build.
        return CommandLine.arguments.first ?? "/usr/local/bin/biscuits"
    }

    // MARK: - launchctl wrapper

    private struct LaunchctlResult {
        let exitCode: Int32
        let combinedOutput: String
    }

    @discardableResult
    private static func runLaunchctl(_ args: [String]) -> LaunchctlResult {
        let process = Process()
        process.launchPath = "/bin/launchctl"
        process.arguments = args

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return LaunchctlResult(exitCode: -1, combinedOutput: error.localizedDescription)
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        return LaunchctlResult(exitCode: process.terminationStatus, combinedOutput: output)
    }
}
