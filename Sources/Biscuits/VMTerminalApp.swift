import Foundation

/// Terminal — a real Linux shell. No whitelist, no sandbox.
/// GUI: scrolling text output with command input. Agent: full shell access.
/// All commands execute on the Linux VM via LinuxBridge.
@MainActor
final class VMTerminalApp: VMApp, ObservableObject {
    let descriptor = VMAppRegistry.descriptor(for: "terminal") ?? VMAppDescriptor(
        id: "terminal", name: "Terminal", systemImage: "terminal",
        colorHex: "#4ADE80", category: .development,
        isBuiltIn: true, isInstalled: true
    )
    let vmState: VMState
    let bridge: LinuxBridge

    /// VM tool registry — when set, terminal_run triggers a rescan after
    /// commands that look like package installs (apk add, npm i -g, etc.).
    var vmToolRegistry: VMToolRegistry?
    /// Optional edit snapshot capture. Used for git-aware terminal runs so
    /// code changes made via shell commands still appear in Change Control.
    var snapshotCapture: EditSnapshotCapture?

    // MARK: - Terminal Session Model (Phase 6 Tabs)

    /// A single terminal tab/session with its own output, history, and working directory.
    struct TerminalSession: Identifiable {
        let id: UUID
        var name: String
        var outputLines: [TerminalLine] = []
        var workingDirectory: String = "/root"
        var commandHistory: [String] = []
        var historyIndex: Int = -1
    }

    /// All terminal sessions (tabs). The first session is created on init.
    @Published var sessions: [TerminalSession] = []
    /// ID of the currently active session (tab).
    @Published var activeSessionID: UUID
    /// Maximum tabs allowed.
    static let maxSessions = 8

    /// Maximum output lines per session.
    let maxLines: Int = 500
    /// Maximum command history entries per session.
    private let maxHistorySize = 500

    /// Convenience: the active session (or a fallback).
    /// BUG FIX: previous fallback `sessions[0]` would crash if `sessions` was
    /// ever empty. The init always creates one and `closeSession` refuses to
    /// close the last tab, but future call sites or state restoration could
    /// transiently leave the list empty. Synthesize an inert TerminalSession
    /// so callers see consistent state instead of a trap.
    var activeSession: TerminalSession {
        if let found = sessions.first(where: { $0.id == activeSessionID }) {
            return found
        }
        if let first = sessions.first { return first }
        return TerminalSession(id: UUID(), name: "bash")
    }

    /// Index of the active session.
    /// BUG FIX: previously `?? 0` — that's still in-bounds when sessions is
    /// non-empty, but the property is used as `sessions[activeSessionIndex] =`
    /// from setters (e.g. `outputLines.set`), which would trap on an empty
    /// list. Return -1 in the empty case and let setters fall through to a
    /// no-op via the new bounds check below.
    private var activeSessionIndex: Int {
        sessions.firstIndex { $0.id == activeSessionID } ?? (sessions.isEmpty ? -1 : 0)
    }

    // Backward-compatibility accessors that route through the active session.
    // BUG FIX: every setter now guards on `activeSessionIndex >= 0` so a
    // transient empty-sessions state (state restoration, future API drift)
    // can no longer trap on `sessions[-1]`.
    var outputLines: [TerminalLine] {
        get { activeSession.outputLines }
        set {
            let idx = activeSessionIndex
            guard idx >= 0, idx < sessions.count else { return }
            sessions[idx].outputLines = newValue
        }
    }

    var workingDirectory: String {
        get { activeSession.workingDirectory }
        set {
            let idx = activeSessionIndex
            guard idx >= 0, idx < sessions.count else { return }
            sessions[idx].workingDirectory = newValue
        }
    }

    var commandHistory: [String] {
        get { activeSession.commandHistory }
        set {
            let idx = activeSessionIndex
            guard idx >= 0, idx < sessions.count else { return }
            sessions[idx].commandHistory = newValue
        }
    }

    var historyIndex: Int {
        get { activeSession.historyIndex }
        set {
            let idx = activeSessionIndex
            guard idx >= 0, idx < sessions.count else { return }
            sessions[idx].historyIndex = newValue
        }
    }

    struct TerminalLine: Identifiable, Equatable {
        let id: UUID
        let timestamp: Date
        let kind: Kind
        let text: String

        enum Kind: String { case input, output, error, system }

        init(id: UUID = UUID(), timestamp: Date = Date(), kind: Kind, text: String) {
            self.id = id; self.timestamp = timestamp; self.kind = kind; self.text = text
        }
    }

    init(vmState: VMState, bridge: LinuxBridge) {
        self.vmState = vmState
        self.bridge = bridge
        // Create the initial session
        let initial = TerminalSession(id: UUID(), name: "bash")
        self.sessions = [initial]
        self.activeSessionID = initial.id
    }

    // MARK: - Tab Management

    /// Create a new terminal tab. Returns the new session ID.
    @discardableResult
    func createSession(name: String = "bash") -> UUID? {
        guard sessions.count < Self.maxSessions else { return nil }
        let session = TerminalSession(id: UUID(), name: name)
        sessions.append(session)
        activeSessionID = session.id
        return session.id
    }

    /// Close a terminal tab by ID. Cannot close the last tab.
    func closeSession(id: UUID) {
        guard sessions.count > 1 else { return }
        if let idx = sessions.firstIndex(where: { $0.id == id }) {
            sessions.remove(at: idx)
            // If we closed the active tab, switch to the nearest one
            if activeSessionID == id {
                let newIdx = min(idx, sessions.count - 1)
                activeSessionID = sessions[newIdx].id
            }
        }
    }

    /// Switch to a session by ID.
    func switchSession(to id: UUID) {
        if sessions.contains(where: { $0.id == id }) {
            activeSessionID = id
        }
    }

    /// Switch to a session by index (0-based).
    func switchSession(toIndex index: Int) {
        guard index >= 0, index < sessions.count else { return }
        activeSessionID = sessions[index].id
    }

    /// Switch to the Claude Code terminal tab, creating it if needed.
    @discardableResult
    func focusClaudeCodeSession() -> UUID {
        if let existing = sessions.first(where: { $0.name == "Claude Code" }) {
            activeSessionID = existing.id
            return existing.id
        }
        return createSession(name: "Claude Code") ?? activeSessionID
    }

    /// Rename a session.
    func renameSession(id: UUID, name: String) {
        if let idx = sessions.firstIndex(where: { $0.id == id }) {
            sessions[idx].name = name
        }
    }

    func readableState() -> String {
        let recent = outputLines.suffix(20).map { "[\($0.kind.rawValue)] \($0.text)" }.joined(separator: "\n")
        return "Terminal:\n\(recent)"
    }

    /// Append a line to the terminal output (called by MCP server and LinuxApp for tool traffic).
    func appendOutput(_ text: String, kind: TerminalLine.Kind = .output) {
        outputLines.append(TerminalLine(kind: kind, text: text))
        if outputLines.count > maxLines { outputLines.removeFirst(outputLines.count - maxLines) }
    }

    func appendToolCall(name: String, args: String) {
        appendOutput("> \(name) \(args)", kind: .input)
    }

    func appendToolResult(name: String, result: String, isError: Bool) {
        appendOutput(result, kind: isError ? .error : .output)
    }

    func clear() { outputLines.removeAll() }

    /// Add a command to the history ring buffer.
    func addToHistory(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Avoid consecutive duplicates
        if commandHistory.last != trimmed {
            commandHistory.append(trimmed)
            if commandHistory.count > maxHistorySize {
                commandHistory.removeFirst(commandHistory.count - maxHistorySize)
            }
        }
        historyIndex = -1
    }

    /// Run Claude Code as a supervised workspace worker and mirror the run
    /// into the Terminal UI. The API key, when used, is scoped to this one
    /// subprocess; subscription auth relies on `$HOME/.claude`.
    func runClaudeCode(
        prompt: String,
        projectPath: String?,
        timeout: Int = 300,
        useGitBranch: Bool = true
    ) async -> ToolResultPayload {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            return ToolResultPayload(toolCallID: "claude_code_delegate", content: "Missing prompt", isError: true)
        }
        let sessionID = focusClaudeCodeSession()
        let workdir = (projectPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? projectPath!.trimmingCharacters(in: .whitespacesAndNewlines)
            : workingDirectory
        let claudePath = AgentOSClaudeCodeController.claudeBinaryURL.path
        let timeoutSeconds = max(30, min(timeout, 1_800))
        let noRepoMessage = "No git repo detected in \(workdir); review changed files in the AgentOS workspace."

        let env: [String: String]
        do {
            env = try AgentOSClaudeCodeController.claudeInvocationEnvironment()
        } catch {
            appendOutput(error.localizedDescription, kind: .error)
            return ToolResultPayload(
                toolCallID: "claude_code_delegate",
                content: error.localizedDescription,
                isError: true
            )
        }

        let branchName = "biscuits/claude-code-\(Self.branchTimestamp())"
        let branchBlock = useGitBranch
            ? """
            if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then \
            git checkout -B \(Self.shellQuote(branchName)) >/dev/null 2>&1 || true; \
            echo "[Biscuits] Claude Code branch: \(branchName)"; \
            fi
            """
            : ""
        let command = """
        cd \(Self.shellQuote(workdir)) && \
        if [ ! -x \(Self.shellQuote(claudePath)) ]; then echo "Claude Code is not installed. Install it from the AgentOS health panel."; exit 127; fi; \
        \(branchBlock) \
        \(Self.shellQuote(claudePath)) --print --output-format text \(Self.shellQuote(trimmedPrompt)); \
        __biscuits_ec=$?; \
        echo; echo "===== BISCUITS CLAUDE CODE REVIEW ====="; \
        if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then \
          echo "--- git status --short ---"; git status --short; \
          echo "--- git diff --stat ---"; git diff --stat; \
          echo "--- git diff ---"; git diff --; \
        else \
          echo \(Self.shellQuote(noRepoMessage)); \
        fi; \
        exit $__biscuits_ec
        """

        appendOutput("$ claude-code delegate \(trimmedPrompt.prefix(80))", kind: .input)
        addToHistory("claude-code delegate \(trimmedPrompt)")
        vmState.updateAgentStatus(.working, task: "Claude Code: \(trimmedPrompt.prefix(40))", appID: "terminal")

        let gitCapture = await beginGitChangeCapture(workingDirectory: workdir)
        let result = await bridge.exec(
            command,
            timeout: timeoutSeconds,
            extraEnvironment: env
        )
        await finishGitChangeCapture(gitCapture, command: "claude-code delegate")
        if activeSessionID != sessionID {
            activeSessionID = sessionID
        }
        appendOutput(result.stdout, kind: result.exitCode == 0 ? .output : .error)
        workingDirectory = workdir
        vmState.logActivity(
            .toolCalled,
            appID: "terminal",
            title: "Claude Code delegate",
            detail: String(result.stdout.prefix(200))
        )
        return ToolResultPayload(
            toolCallID: "claude_code_delegate",
            content: result.stdout,
            isError: result.exitCode != 0
        )
    }

    /// Navigate history backwards (up arrow). Returns the command or nil.
    func historyUp() -> String? {
        guard !commandHistory.isEmpty else { return nil }
        if historyIndex == -1 {
            historyIndex = commandHistory.count - 1
        } else if historyIndex > 0 {
            historyIndex -= 1
        }
        return commandHistory[historyIndex]
    }

    /// Navigate history forwards (down arrow). Returns the command or nil (cleared).
    func historyDown() -> String? {
        guard historyIndex >= 0 else { return nil }
        if historyIndex < commandHistory.count - 1 {
            historyIndex += 1
            return commandHistory[historyIndex]
        } else {
            historyIndex = -1
            return ""
        }
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] {
        ["terminal_run", "terminal_read", "terminal_clear", "terminal_echo",
         "terminal_cd", "terminal_env",
         "terminal_list_sessions", "terminal_switch_session", "terminal_new_session"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "terminal_run", description: "Run a zsh command inside the macOS-sandboxed AgentOS workspace. Working directory persists across calls. Writable paths: /home, /Downloads, /Documents, /code, /notes, /workspace, /documents, /uploads. NOT writable: /root, /etc, /var, /opt — those paths fail with permission errors. Returns combined output with an `[exit: N]` footer; redirect stderr explicitly (`2>&1` or `2>/tmp/err`) if you need to inspect it separately. Use terminal_run for: shell commands, version checks (`python3 --version`, `node --version`), reading file content via `cat`, package management, running scripts, any CLI tool invocation. NOT for: opening URLs in a browser (use `browser_fetch`) or searching the web for information (use `web_search`).",
                schema: h.schema(properties: [
                    "command": h.stringProp("Shell command to execute (e.g., 'uname -a', 'python3 script.py', 'apt install curl')"),
                    "timeout": h.intProp("Timeout in seconds (default: 30, max: 300)")
                ], required: ["command"]), format: format),
            h.tool(name: "terminal_read", description: "Read recent terminal output",
                schema: h.schema(properties: ["lines": h.intProp("Number of recent lines, default 20")]), format: format),
            h.tool(name: "terminal_clear", description: "Clear the terminal screen",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "terminal_echo", description: "Print a message to the terminal",
                schema: h.schema(properties: ["text": h.stringProp("Text to print")], required: ["text"]), format: format),
            h.tool(name: "terminal_cd", description: "Change the terminal's working directory. The directory persists across commands.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Directory path to change to (absolute or relative)")
                ], required: ["path"]), format: format),
            h.tool(name: "terminal_env", description: "Get or set environment variables in the terminal session.",
                schema: h.schema(properties: [
                    "action": h.stringProp("Action: 'get' (read one or all), 'set', or 'unset'"),
                    "key": h.stringProp("Environment variable name"),
                    "value": h.stringProp("Value to set (only for 'set' action)")
                ], required: ["action"]), format: format),
            // Phase 6: Terminal tab management
            h.tool(name: "terminal_list_sessions", description: "List all terminal tabs with their names, working directories, and index.",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "terminal_switch_session", description: "Switch the active terminal tab by index (0-based) or name.",
                schema: h.schema(properties: [
                    "index": h.intProp("Tab index (0-based)"),
                    "name": h.stringProp("Tab name to switch to")
                ]), format: format),
            h.tool(name: "terminal_new_session", description: "Create a new terminal tab. Max \(Self.maxSessions) tabs.",
                schema: h.schema(properties: [
                    "name": h.stringProp("Session name (default: 'bash')")
                ]), format: format),
        ]
    }

    // MARK: - Shell Quoting

    /// Wrap a string in single quotes for safe use as a POSIX shell argument.
    /// Single quotes inside the value are handled by closing the quote,
    /// emitting an escaped quote (`'\''`), and reopening — the standard
    /// POSIX-portable idiom. Kills the C1 shell-injection class in tools
    /// that build `bridge.exec` command strings via interpolation.
    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func branchTimestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }

    /// Env var name must match the POSIX identifier grammar so we can safely
    /// interpolate it into `echo $KEY`. Rejects anything that would let the
    /// value terminate the echo and start a new command (C2).
    private static let envVarNameRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: #"^[A-Za-z_][A-Za-z0-9_]*$"#)
    }()

    private static func isValidEnvVarName(_ s: String) -> Bool {
        let range = NSRange(s.startIndex..., in: s)
        return envVarNameRegex.firstMatch(in: s, range: range) != nil
    }

    // MARK: - Command Safety (defense-in-depth)

    /// Terminal block-list — intentionally empty. The user has opted to
    /// give the agent unrestricted shell access; the VM sandbox is the
    /// only security boundary. Do not re-add patterns here without an
    /// explicit user request.
    private static let blockedPatterns: [(pattern: String, reason: String)] = []

    /// Wrapper shell patterns that execute an inner command string. When
    /// detected, the inner command is also checked against `blockedPatterns`.
    private static let wrapperShellPatterns: [NSRegularExpression] = {
        let patterns = [
            #"(?:bash|sh|zsh|dash|ksh)\s+-c\s+['\"](.+)['\"]"#,
            #"(?:bash|sh|zsh|dash|ksh)\s+-c\s+(\S+)"#,
            #"\beval\s+['\"](.+)['\"]"#,
            #"\beval\s+(\S+)"#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    }()

    /// Extract the inner command from wrapper shells like `bash -c 'inner cmd'`.
    private static func extractInnerCommands(_ cmd: String) -> [String] {
        var inners: [String] = []
        for regex in wrapperShellPatterns {
            let range = NSRange(cmd.startIndex..., in: cmd)
            regex.enumerateMatches(in: cmd, range: range) { match, _, _ in
                guard let match, match.numberOfRanges >= 2,
                      let innerRange = Range(match.range(at: 1), in: cmd) else { return }
                inners.append(String(cmd[innerRange]))
            }
        }
        return inners
    }

    /// Returns a reason string if the command matches a blocked pattern, nil if OK.
    static func validateCommand(_ cmd: String) -> String? {
        let trimmed = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
        // Check the command itself and any inner commands from wrapper shells.
        let commandsToCheck = [trimmed] + extractInnerCommands(trimmed)
        for command in commandsToCheck {
            for (pattern, reason) in blockedPatterns {
                if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                   regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) != nil {
                    return reason
                }
            }
        }
        return nil
    }

    private struct TerminalGitCapture {
        let repoRoot: String
        let beforeContents: [String: String?]
    }

    private func beginGitChangeCapture(workingDirectory: String) async -> TerminalGitCapture? {
        guard snapshotCapture != nil else { return nil }
        let rootResult = await bridge.exec(
            "cd \(Self.shellQuote(workingDirectory)) && git rev-parse --show-toplevel 2>/dev/null",
            timeout: 5
        )
        guard rootResult.exitCode == 0 else { return nil }
        let repoRoot = rootResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !repoRoot.isEmpty else { return nil }

        let paths = await gitChangedPaths(repoRoot: repoRoot)
        var before: [String: String?] = [:]
        for path in paths.prefix(120) {
            before.updateValue(try? await bridge.readFile(joinAgentPath(repoRoot, path)), forKey: path)
        }
        return TerminalGitCapture(repoRoot: repoRoot, beforeContents: before)
    }

    private func finishGitChangeCapture(_ capture: TerminalGitCapture?, command: String) async {
        guard let capture, let snapshotCapture else { return }
        let paths = await gitChangedPaths(repoRoot: capture.repoRoot)
        guard !paths.isEmpty else { return }

        for path in paths.prefix(120) {
            let fullPath = joinAgentPath(capture.repoRoot, path)
            let existsAfter = await bridge.exists(fullPath)
            let after = existsAfter ? (try? await bridge.readFile(fullPath)) : nil
            if existsAfter && after == nil {
                continue
            }
            let before: String?
            if capture.beforeContents.keys.contains(path) {
                before = capture.beforeContents[path].flatMap { $0 }
            } else {
                before = await gitHeadContent(repoRoot: capture.repoRoot, path: path)
            }

            if before == after { continue }

            let operation: String
            if before == nil, after != nil {
                operation = "create"
            } else if before != nil, after == nil {
                operation = "delete"
            } else {
                operation = "write"
            }

            snapshotCapture.record(
                filePath: fullPath,
                operation: operation,
                toolName: "terminal_run",
                appID: "terminal",
                contentBefore: before,
                contentAfter: after,
                metadata: ["command": String(command.prefix(240))]
            )
        }
    }

    private func gitChangedPaths(repoRoot: String) async -> [String] {
        let command = "git -C \(Self.shellQuote(repoRoot)) ls-files -m -o -d --exclude-standard"
        let result = await bridge.exec(command, timeout: 10)
        guard result.exitCode == 0 else { return [] }
        return result.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func gitHeadContent(repoRoot: String, path: String) async -> String? {
        let spec = "HEAD:\(path)"
        let result = await bridge.exec(
            "git -C \(Self.shellQuote(repoRoot)) show \(Self.shellQuote(spec)) 2>/dev/null",
            timeout: 10
        )
        guard result.exitCode == 0 else { return nil }
        return result.stdout
    }

    private func joinAgentPath(_ root: String, _ relativePath: String) -> String {
        let trimmedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
        let trimmedRelative = relativePath.hasPrefix("/") ? String(relativePath.dropFirst()) : relativePath
        return "\(trimmedRoot)/\(trimmedRelative)"
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        switch call.name {
        case "terminal_run":
            guard let cmd = call.arguments["command"]?.stringValue else { return err(id, "Missing command") }
            let timeout = min(call.arguments["timeout"]?.intValue ?? 30, 300)

            // Defense-in-depth blocklist
            if let blockedReason = Self.validateCommand(cmd) {
                BiscuitsLog.vm.warning("Blocked command in terminal: \(cmd) — reason: \(blockedReason)")
                appendOutput("Command blocked: \(blockedReason)", kind: .error)
                return err(id, "Command blocked: \(blockedReason). The VM protects against obviously destructive operations.")
            }

            appendOutput("$ \(cmd)", kind: .input)
            addToHistory(cmd)
            vmState.updateAgentStatus(.working, task: "Running: \(cmd)", appID: "terminal")

            // Use interactive exec (persistent session) when available,
            // otherwise fall back to one-shot exec.
            BiscuitsLog.vm.info("Terminal exec: \(cmd)")
            let gitCapture = await beginGitChangeCapture(workingDirectory: workingDirectory)
            let result = await bridge.interactiveExec(cmd, timeout: timeout)
            await finishGitChangeCapture(gitCapture, command: cmd)
            appendOutput(result.stdout, kind: result.exitCode == 0 ? .output : .error)

            // Update tracked working directory from session
            if !result.workingDirectory.isEmpty {
                workingDirectory = result.workingDirectory
            }

            vmState.logActivity(.toolCalled, appID: "terminal", title: "exec: \(cmd)", detail: String(result.stdout.prefix(200)))

            // After install commands, trigger a VM tool registry rescan so
            // newly installed binaries become available as agent tools.
            if result.exitCode == 0, VMToolRegistry.isInstallCommand(cmd) {
                Task { await vmToolRegistry?.detectNewInstalls(afterCommand: cmd) }
            }

            if result.exitCode != 0 {
                return ToolResultPayload(toolCallID: id, content: "Exit \(result.exitCode):\n\(result.stdout)", isError: true)
            }
            // Always surface the exit code in the result. The wishlist asks
            // for stdout/stderr/exit; bridge.exec currently merges stdout and
            // stderr (the AgentOSShell pipes only have one drain), so we
            // expose what we DO have authoritatively: the merged output plus
            // the exit code as a trailing footer. Callers that need true
            // stderr separation can redirect (`2> /tmp/err`).
            let body = result.stdout
            let footer = body.hasSuffix("\n") ? "[exit: 0]" : "\n[exit: 0]"
            return ToolResultPayload(toolCallID: id, content: body + footer)

        case "terminal_cd":
            guard let path = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
            appendOutput("cd \(path)", kind: .input)

            if let session = bridge.shellSession {
                let result = await session.changeDirectory(to: path)
                workingDirectory = result.workingDirectory
                if result.exitCode == 0 {
                    appendOutput(result.workingDirectory, kind: .system)
                    return ok(id, "Changed directory to: \(result.workingDirectory)")
                } else {
                    appendOutput("cd: \(path): No such file or directory", kind: .error)
                    return err(id, "Failed to change directory to: \(path)")
                }
            } else {
                // Fallback: just verify the directory exists. Path is quoted
                // via shellQuote to prevent shell-metachar breakouts (C1).
                let result = await bridge.exec("cd \(Self.shellQuote(path)) && pwd", timeout: 5)
                if result.exitCode == 0 {
                    let newDir = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    workingDirectory = newDir
                    appendOutput(newDir, kind: .system)
                    return ok(id, "Changed directory to: \(newDir)")
                } else {
                    appendOutput("cd: \(path): No such file or directory", kind: .error)
                    return err(id, "Failed to change directory to: \(path)")
                }
            }

        case "terminal_env":
            guard let action = call.arguments["action"]?.stringValue else { return err(id, "Missing action") }

            switch action {
            case "get":
                if let key = call.arguments["key"]?.stringValue {
                    // Validate env var name against the POSIX identifier grammar
                    // so the value can't escape the `echo $KEY` invocation and
                    // run arbitrary commands (C2).
                    guard Self.isValidEnvVarName(key) else {
                        return err(id, "Invalid environment variable name: \(key). Must match [A-Za-z_][A-Za-z0-9_]*.")
                    }
                    let result = await bridge.exec("echo $\(key)", timeout: 5)
                    let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    return ok(id, "\(key)=\(value)")
                } else {
                    let result = await bridge.exec("env", timeout: 5)
                    return ok(id, result.stdout)
                }
            case "set":
                guard let key = call.arguments["key"]?.stringValue,
                      let value = call.arguments["value"]?.stringValue else {
                    return err(id, "Missing key or value for 'set' action")
                }
                guard Self.isValidEnvVarName(key) else {
                    return err(id, "Invalid environment variable name: \(key). Must match [A-Za-z_][A-Za-z0-9_]*.")
                }
                // Ensure the shell session is up before mutating env. Without this,
                // the very first tool call after launch can be `terminal_env set`
                // before any prior `terminal_run` triggered `ensureRunning`, which
                // leaves `shellSession` nil. The previous code silently no-op'd
                // and returned "Set X=Y" success — the agent then ran subsequent
                // commands assuming the env had taken effect (HTTP_PROXY,
                // PYTHONPATH, LD_PRELOAD, etc.), which it had not.
                try? await bridge.ensureRunning()
                guard let session = bridge.shellSession else {
                    return err(id, "Shell session is not available. Run a `terminal_run` command first to initialize the session.")
                }
                session.setEnvironment(key: key, value: value)
                appendOutput("export \(key)=\(value)", kind: .system)
                return ok(id, "Set \(key)=\(value)")
            case "unset":
                guard let key = call.arguments["key"]?.stringValue else {
                    return err(id, "Missing key for 'unset' action")
                }
                guard Self.isValidEnvVarName(key) else {
                    return err(id, "Invalid environment variable name: \(key). Must match [A-Za-z_][A-Za-z0-9_]*.")
                }
                // See `set` above — same silent-no-op trap if shellSession is nil.
                try? await bridge.ensureRunning()
                guard let session = bridge.shellSession else {
                    return err(id, "Shell session is not available. Run a `terminal_run` command first to initialize the session.")
                }
                session.unsetEnvironment(key: key)
                appendOutput("unset \(key)", kind: .system)
                return ok(id, "Unset \(key)")
            default:
                return err(id, "Unknown env action: \(action). Use 'get', 'set', or 'unset'.")
            }

        case "terminal_read":
            let count = call.arguments["lines"]?.intValue ?? 20
            let recent = outputLines.suffix(count).map(\.text).joined(separator: "\n")
            return ok(id, recent.isEmpty ? "(terminal empty)" : recent)

        case "terminal_clear":
            clear()
            return ok(id, "Terminal cleared.")

        case "terminal_echo":
            guard let text = call.arguments["text"]?.stringValue else { return err(id, "Missing text") }
            appendOutput(text, kind: .output)
            return ok(id, text)

        // Phase 6: Terminal tab management tools
        case "terminal_list_sessions":
            let lines = sessions.enumerated().map { (i, s) in
                let active = s.id == activeSessionID ? " (active)" : ""
                return "[\(i)] \(s.name)\(active) — \(s.workingDirectory)"
            }
            return ok(id, lines.joined(separator: "\n"))

        case "terminal_switch_session":
            if let index = call.arguments["index"]?.intValue {
                guard index >= 0, index < sessions.count else {
                    return err(id, "Invalid tab index \(index). Valid range: 0-\(sessions.count - 1)")
                }
                switchSession(toIndex: index)
                return ok(id, "Switched to tab [\(index)] \(activeSession.name)")
            } else if let name = call.arguments["name"]?.stringValue {
                guard let session = sessions.first(where: { $0.name == name }) else {
                    return err(id, "No tab named '\(name)'. Use terminal_list_sessions to see available tabs.")
                }
                switchSession(to: session.id)
                return ok(id, "Switched to tab '\(name)'")
            } else {
                return err(id, "Provide either 'index' or 'name' to switch sessions.")
            }

        case "terminal_new_session":
            let name = call.arguments["name"]?.stringValue ?? "bash"
            guard let newID = createSession(name: name) else {
                return err(id, "Cannot create more tabs. Maximum is \(Self.maxSessions).")
            }
            let index = sessions.firstIndex(where: { $0.id == newID }) ?? (sessions.count - 1)
            return ok(id, "Created new tab [\(index)] '\(name)'")

        default:
            return err(id, "Unknown terminal tool")
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "terminal_run":
            return "Run: \(call.arguments["command"]?.stringValue ?? "")"
        case "terminal_cd":
            return "cd \(call.arguments["path"]?.stringValue ?? "")"
        case "terminal_env":
            let action = call.arguments["action"]?.stringValue ?? ""
            let key = call.arguments["key"]?.stringValue ?? ""
            return "env \(action) \(key)"
        case "terminal_list_sessions":
            return "List terminal tabs"
        case "terminal_switch_session":
            return "Switch terminal tab"
        case "terminal_new_session":
            return "New terminal tab"
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // NOTE: `terminal_env` is NOT listed here. Although `action=get` is a
        // read, `action=set`/`action=unset` mutate shell state (e.g.,
        // LD_PRELOAD, HTTP_PROXY, PYTHONPATH) in ways that affect subsequent
        // `terminal_run` calls. The router can't see `action` from this
        // signature, so we conservatively treat the entire tool as a mutating
        // action so the permission matrix/approval UX can catch the dangerous
        // variants. (Fix for H1 — misclassified as read-only.)
        ["terminal_read", "terminal_list_sessions"].contains(toolName)
    }

    private func ok(_ id: String, _ c: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: c) }
    private func err(_ id: String, _ m: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: "Error: \(m)", isError: true) }
}
