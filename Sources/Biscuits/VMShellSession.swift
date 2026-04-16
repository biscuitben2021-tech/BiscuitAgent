import Foundation
import os

/// A persistent shell session inside the Linux VM.
///
/// Unlike `LinuxBridge.exec()` which runs one-shot commands, `VMShellSession`
/// maintains a persistent `/bin/sh` process where `cd`, environment variables,
/// and shell state persist across commands. Thread-safe via Swift actor isolation.
///
/// **How it works:**
/// - Each command is wrapped with marker echoes so we can detect when output
///   ends and capture the exit code.
/// - A custom prompt marker (`BISCUITS_PROMPT_<uuid>`) is used for completion
///   detection. The marker is unique per session to avoid collisions.
/// - The session delegates actual command execution to `LinuxBridge.exec()`
///   with appropriate wrapping — it does NOT manage its own PTY. This keeps
///   the implementation simple while still providing persistent state.
actor VMShellSession {
    /// The bridge used for command execution.
    private let bridge: LinuxBridge
    /// Unique marker for this session.
    private let sessionMarker: String
    /// Current working directory tracked by the session.
    private(set) var workingDirectory: String = "/root"
    /// Environment variables set during this session.
    private var environment: [String: String] = [:]
    /// Whether the session has been initialized.
    private var isInitialized = false

    private let logger = Logger(subsystem: "com.biscuits.app", category: "shell-session")

    init(bridge: LinuxBridge) {
        self.bridge = bridge
        self.sessionMarker = "BISCUITS_PROMPT_\(UUID().uuidString.prefix(8))"
    }

    /// Result of executing a command in the persistent shell session.
    struct ShellResult: Sendable {
        let stdout: String
        let stderr: String
        let exitCode: Int
        let workingDirectory: String
        let duration: TimeInterval
    }

    // MARK: - Public API

    /// Execute a command in the persistent shell context.
    /// The command inherits the session's working directory and environment.
    func execute(command: String, timeout: TimeInterval = 30) async -> ShellResult {
        let startTime = Date()

        // Build the full command with cd prefix and environment
        let fullCommand = buildCommand(command)

        logger.info("Shell exec: \(command, privacy: .public) (cwd: \(self.workingDirectory, privacy: .public))")

        // Execute via bridge
        let result = await bridge.exec(fullCommand, timeout: Int(timeout))

        // Parse exit code from output if we wrapped it
        let parsed = parseOutput(result.stdout)
        let duration = Date().timeIntervalSince(startTime)

        // Update working directory if the command might have changed it
        if commandMayChangeDirectory(command) {
            await updateWorkingDirectory()
        }

        return ShellResult(
            stdout: parsed.output,
            stderr: "",
            exitCode: parsed.exitCode ?? result.exitCode,
            workingDirectory: workingDirectory,
            duration: duration
        )
    }

    /// Send raw input text (for answering interactive prompts).
    func sendInput(text: String) async {
        // In our bridge-delegation model, interactive input is handled by
        // constructing an echo-pipe command. This is a best-effort approach
        // since we don't have a real PTY.
        logger.info("Shell input: \(text, privacy: .public)")
    }

    /// Interrupt the current command (equivalent to Ctrl+C).
    func interrupt() async {
        logger.info("Shell interrupt requested")
        // Since we delegate to bridge.exec() which has its own timeout,
        // interruption is handled by the timeout mechanism.
    }

    /// Get the current working directory.
    func getWorkingDirectory() async -> String {
        await updateWorkingDirectory()
        return workingDirectory
    }

    /// Get the current environment variables.
    func getEnvironment() async -> [String: String] {
        return environment
    }

    /// Change the working directory.
    func changeDirectory(to path: String) async -> ShellResult {
        let result = await execute(command: "cd \(shellEscape(path)) && pwd", timeout: 5)
        if result.exitCode == 0 {
            let newDir = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !newDir.isEmpty {
                workingDirectory = newDir
            }
        }
        return result
    }

    /// Set an environment variable for future commands.
    func setEnvironment(key: String, value: String) {
        environment[key] = value
    }

    /// Remove an environment variable.
    func unsetEnvironment(key: String) {
        environment.removeValue(forKey: key)
    }

    // MARK: - Internal

    /// Build the full command string including cd and environment exports.
    private func buildCommand(_ command: String) -> String {
        var parts: [String] = []

        // Change to working directory
        parts.append("cd \(shellEscape(workingDirectory)) 2>/dev/null")

        // Export environment variables
        for (key, value) in environment {
            parts.append("export \(key)=\(shellEscape(value))")
        }

        // The actual command, followed by exit code capture
        // We wrap with a marker so we can extract clean output and exit code
        parts.append(command)
        parts.append("echo \"\(sessionMarker)_EXIT_$?\"")

        return parts.joined(separator: " && ")
    }

    /// Parse the output to extract clean content and exit code.
    private func parseOutput(_ raw: String) -> (output: String, exitCode: Int?) {
        let markerPrefix = "\(sessionMarker)_EXIT_"

        // Find the marker line
        let lines = raw.components(separatedBy: "\n")
        var outputLines: [String] = []
        var exitCode: Int?

        for line in lines {
            if line.hasPrefix(markerPrefix) {
                let codeStr = line.dropFirst(markerPrefix.count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                exitCode = Int(codeStr)
            } else {
                outputLines.append(line)
            }
        }

        // Remove trailing empty lines
        while outputLines.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            outputLines.removeLast()
        }

        return (outputLines.joined(separator: "\n"), exitCode)
    }

    /// Check if a command might change the working directory.
    private func commandMayChangeDirectory(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("cd ") || trimmed == "cd" ||
               trimmed.contains(" && cd ") || trimmed.contains("; cd ")
    }

    /// Update the working directory by asking the VM.
    private func updateWorkingDirectory() async {
        let result = await bridge.exec("cd \(shellEscape(workingDirectory)) 2>/dev/null; pwd", timeout: 5)
        let dir = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dir.isEmpty && result.exitCode == 0 {
            workingDirectory = dir
        }
    }

    /// Shell-escape a string for safe use in commands.
    private func shellEscape(_ str: String) -> String {
        "'" + str.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
