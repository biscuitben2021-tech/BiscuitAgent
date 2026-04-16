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
    var activeSession: TerminalSession {
        sessions.first { $0.id == activeSessionID } ?? sessions[0]
    }

    /// Index of the active session.
    private var activeSessionIndex: Int {
        sessions.firstIndex { $0.id == activeSessionID } ?? 0
    }

    // Backward-compatibility accessors that route through the active session.
    var outputLines: [TerminalLine] {
        get { activeSession.outputLines }
        set { sessions[activeSessionIndex].outputLines = newValue }
    }

    var workingDirectory: String {
        get { activeSession.workingDirectory }
        set { sessions[activeSessionIndex].workingDirectory = newValue }
    }

    var commandHistory: [String] {
        get { activeSession.commandHistory }
        set { sessions[activeSessionIndex].commandHistory = newValue }
    }

    var historyIndex: Int {
        get { activeSession.historyIndex }
        set { sessions[activeSessionIndex].historyIndex = newValue }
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
            h.tool(name: "terminal_run", description: "Run any shell command in the Linux environment. Full access to bash, all system commands, package managers, etc.",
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

    // MARK: - Command Safety (defense-in-depth)

    /// Patterns blocked even inside the VM sandbox. The VM IS the security
    /// boundary — this is defense-in-depth to catch obviously destructive
    /// patterns before they execute.
    ///
    /// SECURITY: Patterns are NOT end-anchored (`$`) so they match anywhere
    /// in the command string (e.g., `rm -rf / && echo done` is caught).
    /// The patterns are checked case-insensitively, and wrapper shells like
    /// `bash -c`, `sh -c`, and `eval` are also inspected.
    private static let blockedPatterns: [(pattern: String, reason: String)] = [
        (#"rm\s+-[^\s]*r[^\s]*f[^\s]*\s+/\s*(?:$|[;&|])"#, "Recursive force-delete of root filesystem"),
        (#"rm\s+-[^\s]*f[^\s]*r[^\s]*\s+/\s*(?:$|[;&|])"#, "Recursive force-delete of root filesystem"),
        (#"rm\s+-[^\s]*r[^\s]*f[^\s]*\s+/\*"#, "Recursive force-delete of root filesystem"),
        (#"rm\s+-[^\s]*f[^\s]*r[^\s]*\s+/\*"#, "Recursive force-delete of root filesystem"),
        (#"mkfs\."#, "Filesystem format command"),
        (#"dd\s+.*if=/dev/zero.*of=/dev/[sv]d"#, "Raw disk overwrite"),
        (#"dd\s+.*of=/dev/[sv]d.*if=/dev/zero"#, "Raw disk overwrite"),
        (#":\(\)\{\s*:\|:\s*&\s*\}\s*;?\s*:"#, "Fork bomb"),
        (#">\s*/dev/[sv]da"#, "Direct write to block device"),
        (#"chmod\s+-R\s+777\s+/"#, "Recursive permission change on root"),
        (#"chown\s+-R\s+.*\s+/"#, "Recursive ownership change on root"),
        // Block iptables manipulation so the agent can't flush firewall rules
        (#"iptables\s+-F"#, "Flushing iptables firewall rules"),
        (#"iptables\s+--flush"#, "Flushing iptables firewall rules"),
        (#"iptables\s+-P\s+\w+\s+ACCEPT"#, "Changing iptables default policy"),
    ]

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
            let result = await bridge.interactiveExec(cmd, timeout: timeout)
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
            return ToolResultPayload(toolCallID: id, content: result.stdout)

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
                // Fallback: just verify the directory exists
                let result = await bridge.exec("cd '\(path)' && pwd", timeout: 5)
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
                if let session = bridge.shellSession {
                    await session.setEnvironment(key: key, value: value)
                }
                appendOutput("export \(key)=\(value)", kind: .system)
                return ok(id, "Set \(key)=\(value)")
            case "unset":
                guard let key = call.arguments["key"]?.stringValue else {
                    return err(id, "Missing key for 'unset' action")
                }
                if let session = bridge.shellSession {
                    await session.unsetEnvironment(key: key)
                }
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
        ["terminal_read", "terminal_env", "terminal_list_sessions"].contains(toolName)
    }

    private func ok(_ id: String, _ c: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: c) }
    private func err(_ id: String, _ m: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: "Error: \(m)", isError: true) }
}
