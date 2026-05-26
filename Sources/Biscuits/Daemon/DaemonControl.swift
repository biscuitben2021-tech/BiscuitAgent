import Foundation
#if canImport(Darwin)
import Darwin
#endif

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
    /// Async because `runLaunchctl` calls `ProcessRunner.runCapturingSync`
    /// which must not run on the main thread.
    static func isLoaded() async -> Bool {
        await Task.detached {
            let result = runLaunchctl(["list", labelID])
            return result.exitCode == 0
        }.value
    }

    // MARK: - Install / uninstall

    /// Generate the plist (using the running binary's path) and write it
    /// under `~/Library/LaunchAgents/`. Then load the job into launchd.
    /// Throws on file errors or `launchctl` failure.
    static func install() async throws {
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

        // TOCTOU: narrow umask so the atomic-write temp file is born 0600
        // from the start. The explicit tampering-resistance comment below
        // is violated if we ship the 0644-then-chmod pattern — a racing
        // local process could overwrite the plist between rename(2) and
        // setAttributes with argv pointing at attacker-controlled binary.
        //
        // Process-global umask serialisation via UmaskGuard so concurrent
        // atomic-write callers cannot overlap masks — see UnixSocketTransport.
        try UmaskGuard.withTight {
            try plistContent.write(to: plistURL, atomically: true, encoding: .utf8)

            // Restrict to owner so other users on the machine can't tamper with
            // the daemon's argv. Belt-and-suspenders for any pre-existing file
            // being overwritten.
            _ = try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: plistPath
            )
        }

        // Unload first if already loaded, so re-install is idempotent.
        // `launchctl load` fails with "service already loaded" if the job
        // is currently loaded — this ensures a clean reload when the user
        // toggles the setting off-then-on or the .app moved between calls.
        let isCurrentlyLoaded = await isLoaded()
        if isCurrentlyLoaded {
            _ = await Task.detached { runLaunchctl(["unload", "-w", plistPath]) }.value
        }
        let load = await Task.detached { runLaunchctl(["load", "-w", plistPath]) }.value
        if load.exitCode != 0 {
            throw DaemonError(
                code: .internalError,
                message: "launchctl load failed: \(load.combinedOutput)"
            )
        }
    }

    /// Stop the running daemon and unload the launchd job. Removes the plist
    /// file too. Idempotent — calling on an already-uninstalled daemon is fine.
    static func uninstall() async throws {
        if await isLoaded() {
            let unload = await Task.detached { runLaunchctl(["unload", "-w", plistPath]) }.value
            if unload.exitCode != 0 {
                BiscuitsLog.assistant.warning("launchctl unload non-zero exit: \(unload.combinedOutput)")
            }
        }
        if FileManager.default.fileExists(atPath: plistPath) {
            try FileManager.default.removeItem(atPath: plistPath)
        }
    }

    /// Tell launchd to start the job NOW (independent of `RunAtLoad`).
    static func startNow() async throws {
        let result = await Task.detached { runLaunchctl(["start", labelID]) }.value
        if result.exitCode != 0 {
            throw DaemonError(
                code: .internalError,
                message: "launchctl start failed: \(result.combinedOutput)"
            )
        }
    }

    /// Stop the daemon process. Launchd respawns only on non-zero exit codes
    /// (because `KeepAlive = { SuccessfulExit = false }`). A daemon that
    /// catches SIGTERM and exits cleanly will stay stopped.
    static func stopNow() async throws {
        let result = await Task.detached { runLaunchctl(["stop", labelID]) }.value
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
    /// XML-escape a string for safe interpolation into a plist template.
    /// Covers all five XML special characters.
    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
         .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func makePlist(
        binaryPath: String,
        stdoutPath: String,
        stderrPath: String,
        workingDirectory: String
    ) -> String {
        let eBin = xmlEscape(binaryPath)
        let eStdout = xmlEscape(stdoutPath)
        let eStderr = xmlEscape(stderrPath)
        let eWork = xmlEscape(workingDirectory)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(labelID)</string>

            <key>Program</key>
            <string>\(eBin)</string>

            <key>ProgramArguments</key>
            <array>
                <string>\(eBin)</string>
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
            <string>\(eWork)</string>

            <key>StandardOutPath</key>
            <string>\(eStdout)</string>

            <key>StandardErrorPath</key>
            <string>\(eStderr)</string>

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
        // The previous implementation hand-rolled a concurrent drain loop
        // (fix #141) to dodge the launchctl pipe-buffer deadlock. That fix
        // is now centralised in `ProcessRunner.runCapturingSync`, which
        // implements the same canonical pattern (drains started before
        // `process.run()`, joined after `terminationHandler` fires) — so
        // every one-shot subprocess in the codebase shares one tested
        // implementation instead of each caller getting it right (or
        // wrong) independently. Output is intentionally combined: launchctl
        // routes diagnostics across stdout and stderr depending on the
        // subcommand, and the caller's existing display strings expect a
        // single concatenated blob.
        let result = ProcessRunner.runCapturingSync(
            executable: "/bin/launchctl",
            arguments: args
        )
        let combined: String
        if result.stderr.isEmpty {
            combined = result.stdoutString
        } else if result.stdout.isEmpty {
            combined = result.stderrString
        } else {
            combined = result.stdoutString + "\n" + result.stderrString
        }
        return LaunchctlResult(exitCode: result.exitCode, combinedOutput: combined)
    }
}
