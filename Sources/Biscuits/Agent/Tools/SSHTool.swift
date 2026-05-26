// SSHTool.swift — SSH / SCP via pre-registered host aliases (Tier 2 §2.4).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 4 MCP tools:
//   ssh_run:         run a command on a remote host via SSH
//   ssh_copy_to:     upload a workspace file to a remote path (SCP-style)
//   ssh_copy_from:   download a remote file into the workspace
//   ssh_list_hosts:  enumerate pre-registered host aliases
//
// Design constraints (all critical, per plan §2.4):
//   1. HOST ALIAS only — the agent never provides a raw hostname. All
//      hosts are pre-registered in Settings > SSH Hosts, stored encrypted
//      via `SettingsEncryption`.
//   2. `/usr/bin/ssh` (and `/usr/bin/scp`) invoked via argv `Process`, NEVER
//      `/bin/sh -c`. This eliminates shell-injection on the remote command.
//   3. `-F /dev/null` passed so the user's `~/.ssh/config` is ignored; all
//      options come via inline `-o` from the encrypted settings. Prevents
//      ProxyCommand / LocalCommand abuse.
//   4. Per-workspace `known_hosts` at `<workspace>/.biscuits/ssh/known_hosts`.
//      First-connect requires an operator-visible error (no silent
//      `StrictHostKeyChecking=accept-new`).
//   5. Workspace-contained identity files only. The containment check is
//      performed with `.workspaceExcludingCreds` unless the user opts the
//      key into `<workspace>/Credentials/ssh/` (which requires an unlocked
//      vault to resolve).
//   6. ControlMaster reuses a long-lived connection under the `.biscuits/ssh/`
//      socket directory to avoid re-authenticating on every tool call.

import Foundation

@MainActor
final class SSHTool: AgentToolProvider {
    let appID = "agent_ssh"
    let providedToolNames = [
        "ssh_run",
        "ssh_copy_to",
        "ssh_copy_from",
        "ssh_list_hosts"
    ]
    let toolVersion = "1.0.0"

    private let settingsStore: BiscuitsSettingsStore
    weak var workspace: WorkspaceHandle?

    /// Cap on remote command length.
    static let maxCommandChars = 8_192
    /// Cap on combined stdout+stderr captured per `ssh_run`.
    static let maxOutputBytes = 1_048_576  // 1 MB
    /// Wall-clock timeout for each ssh/scp invocation.
    static let runTimeoutSeconds: TimeInterval = 120

    init(settingsStore: BiscuitsSettingsStore, workspace: WorkspaceHandle? = nil) {
        self.settingsStore = settingsStore
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "ssh_run",
                   description: "Run a shell command on a pre-registered remote host via SSH. The host_alias must already exist in Settings > SSH Hosts — raw hostnames are never accepted. Returns exit code, stdout, stderr.",
                   schema: h.schema(properties: [
                       "host_alias": h.stringProp("Alias of a pre-registered SSH host (^[a-z0-9_-]{1,32}$)."),
                       "command": h.stringProp("Shell command to run remotely. Quoted at argv level so the local shell never interprets it.")
                   ], required: ["host_alias", "command"]), format: format),
            h.tool(name: "ssh_copy_to",
                   description: "Upload a workspace file to a remote host via SCP. The host_alias must be pre-registered.",
                   schema: h.schema(properties: [
                       "host_alias": h.stringProp("Alias of a pre-registered SSH host."),
                       "local_path": h.stringProp("Workspace-relative source path."),
                       "remote_path": h.stringProp("Absolute remote destination path.")
                   ], required: ["host_alias", "local_path", "remote_path"]), format: format),
            h.tool(name: "ssh_copy_from",
                   description: "Download a file from a remote host to a workspace path via SCP.",
                   schema: h.schema(properties: [
                       "host_alias": h.stringProp("Alias of a pre-registered SSH host."),
                       "remote_path": h.stringProp("Absolute remote source path."),
                       "local_path": h.stringProp("Workspace-relative destination path.")
                   ], required: ["host_alias", "remote_path", "local_path"]), format: format),
            h.tool(name: "ssh_list_hosts",
                   description: "Enumerate the user's registered SSH host aliases. Returns aliases and connection metadata (host/port/user) but never the identity-file contents.",
                   schema: h.schema(properties: [:], required: []), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool { toolName == "ssh_list_hosts" }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "ssh_run":
            return "SSH \(call.arguments["host_alias"]?.stringValue ?? "?") run"
        case "ssh_copy_to":
            return "SCP to \(call.arguments["host_alias"]?.stringValue ?? "?")"
        case "ssh_copy_from":
            return "SCP from \(call.arguments["host_alias"]?.stringValue ?? "?")"
        case "ssh_list_hosts":
            return "List SSH host aliases"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "ssh_list_hosts":
            return executeListHosts(metadata: metadata)
        case "ssh_run":
            return await executeRun(input, metadata: metadata)
        case "ssh_copy_to":
            return await executeCopyTo(input, metadata: metadata)
        case "ssh_copy_from":
            return await executeCopyFrom(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown ssh tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Tool impls

    private func executeListHosts(metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        let hosts = settingsStore.settings.sshHosts
        if hosts.isEmpty {
            return .success(.text("No SSH host aliases configured. Add them in Settings > SSH Hosts."),
                            metadata: metadata())
        }
        let lines = hosts.sorted(by: { $0.key < $1.key }).map { alias, cfg -> String in
            "- \(alias): \(cfg.user)@\(cfg.host):\(cfg.port) (key: \(cfg.identityFile))"
        }
        return .success(.text(lines.joined(separator: "\n")), metadata: metadata())
    }

    private func executeRun(_ input: AgentToolInput,
                            metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let alias = input.parameters["host_alias"]?.stringValue,
              Self.isValidHostAlias(alias) else {
            return .failure(.permanent("Missing or invalid 'host_alias'"), metadata: metadata())
        }
        guard let command = input.parameters["command"]?.stringValue,
              !command.isEmpty, command.count <= Self.maxCommandChars else {
            return .failure(.permanent("Missing or oversized 'command' (max \(Self.maxCommandChars) chars)."),
                            metadata: metadata())
        }
        guard let cfg = settingsStore.settings.sshHosts[alias] else {
            return .failure(.notFound("No SSH host aliased '\(alias)'"), metadata: metadata())
        }
        guard let ws = workspace else {
            return .failure(.permanent("Workspace is not available."), metadata: metadata())
        }

        do {
            let sshArgs = try buildSSHArgs(alias: alias, cfg: cfg, workspace: ws)
                + ["--", command]  // `--` stops ssh option parsing; command runs on the remote
            // `ssh alias cmd` passes `cmd` as argv[1] to the remote's login
            // shell, which the server re-splits. That's the standard SSH
            // semantics and it matches what operators expect. We never go
            // through the LOCAL shell.
            let result = try await runProcess(
                executable: "/usr/bin/ssh",
                arguments: sshArgs,
                stdin: nil
            )
            var body = "exit: \(result.exitCode)\n--- stdout ---\n\(result.stdout)\n--- stderr ---\n\(result.stderr)"
            // BUG FIX: cap by UTF-8 byte count, not character count. The
            // prior code compared `utf8.count` but truncated by Swift
            // characters, so a multi-byte-rich stream could still blow past
            // maxOutputBytes after "truncation".
            if body.utf8.count > Self.maxOutputBytes {
                let idx = body.utf8.index(body.utf8.startIndex, offsetBy: Self.maxOutputBytes, limitedBy: body.utf8.endIndex) ?? body.utf8.endIndex
                body = String(body.utf8[body.utf8.startIndex..<idx]) ?? String(body.prefix(Self.maxOutputBytes / 4))
                body += "\n[truncated]"
            }
            return .success(.text(body), metadata: metadata())
        } catch {
            return .failure(.transient("SSH run failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeCopyTo(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let alias = input.parameters["host_alias"]?.stringValue,
              Self.isValidHostAlias(alias) else {
            return .failure(.permanent("Missing or invalid 'host_alias'"), metadata: metadata())
        }
        guard let localPath = input.parameters["local_path"]?.stringValue,
              let remotePath = input.parameters["remote_path"]?.stringValue,
              !remotePath.isEmpty else {
            return .failure(.permanent("Missing local_path or remote_path"), metadata: metadata())
        }
        if !Self.isSafeRemotePath(remotePath) {
            return .failure(.permanent("Invalid remote_path — absolute path expected, no shell metacharacters."),
                            metadata: metadata())
        }
        guard let cfg = settingsStore.settings.sshHosts[alias] else {
            return .failure(.notFound("No SSH host aliased '\(alias)'"), metadata: metadata())
        }
        guard let ws = workspace else {
            return .failure(.permanent("Workspace is not available."), metadata: metadata())
        }
        let localURL: URL
        do {
            localURL = try ws.resolveSubpath(localPath, containment: .workspaceExcludingCreds)
        } catch {
            return .failure(.permanent("local_path rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        do {
            let sshArgs = try buildSSHArgs(alias: alias, cfg: cfg, workspace: ws, forSCP: true)
            // scp -P<port> -o ... <local> <user>@<host>:<remote>
            let target = "\(cfg.user)@\(cfg.host):\(remotePath)"
            let result = try await runProcess(
                executable: "/usr/bin/scp",
                arguments: sshArgs + [localURL.path, target],
                stdin: nil
            )
            if result.exitCode != 0 {
                return .failure(.transient("scp failed (exit \(result.exitCode)): \(result.stderr)"),
                                metadata: metadata())
            }
            return .success(.text("Uploaded \(localPath) → \(alias):\(remotePath)"), metadata: metadata())
        } catch {
            return .failure(.transient("SSH copy_to failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeCopyFrom(_ input: AgentToolInput,
                                 metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let alias = input.parameters["host_alias"]?.stringValue,
              Self.isValidHostAlias(alias) else {
            return .failure(.permanent("Missing or invalid 'host_alias'"), metadata: metadata())
        }
        guard let remotePath = input.parameters["remote_path"]?.stringValue,
              let localPath = input.parameters["local_path"]?.stringValue,
              !remotePath.isEmpty else {
            return .failure(.permanent("Missing remote_path or local_path"), metadata: metadata())
        }
        if !Self.isSafeRemotePath(remotePath) {
            return .failure(.permanent("Invalid remote_path — absolute path expected, no shell metacharacters."),
                            metadata: metadata())
        }
        guard let cfg = settingsStore.settings.sshHosts[alias] else {
            return .failure(.notFound("No SSH host aliased '\(alias)'"), metadata: metadata())
        }
        guard let ws = workspace else {
            return .failure(.permanent("Workspace is not available."), metadata: metadata())
        }
        let localURL: URL
        do {
            localURL = try ws.resolveSubpath(localPath, containment: .workspaceExcludingCreds)
        } catch {
            return .failure(.permanent("local_path rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        do {
            let sshArgs = try buildSSHArgs(alias: alias, cfg: cfg, workspace: ws, forSCP: true)
            let source = "\(cfg.user)@\(cfg.host):\(remotePath)"
            // Ensure parent directory exists for the local target.
            try FileManager.default.createDirectory(
                at: localURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let result = try await runProcess(
                executable: "/usr/bin/scp",
                arguments: sshArgs + [source, localURL.path],
                stdin: nil
            )
            if result.exitCode != 0 {
                return .failure(.transient("scp failed (exit \(result.exitCode)): \(result.stderr)"),
                                metadata: metadata())
            }
            return .success(.text("Downloaded \(alias):\(remotePath) → \(localPath)"), metadata: metadata())
        } catch {
            return .failure(.transient("SSH copy_from failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    // MARK: - Argv builders

    /// Build the argv common to ssh and scp. `forSCP` flips the port flag
    /// from `-p` (ssh) to `-P` (scp) and uses `scp`'s `-o` style.
    private func buildSSHArgs(alias: String,
                              cfg: SSHHostConfig,
                              workspace: WorkspaceHandle,
                              forSCP: Bool = false) throws -> [String] {
        // Per-workspace known_hosts path under .biscuits/ssh/.
        let sshDir = workspace.metadataURL.appendingPathComponent("ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try setMode(directory: sshDir, mode: 0o700)
        let knownHosts = sshDir.appendingPathComponent("known_hosts")
        let controlPath = sshDir.appendingPathComponent("ctl-%C")

        // Identity file — resolve through workspace and enforce 0600.
        // BUG FIX: detect Credentials/ paths and use .credentialsOnly containment
        // so the documented "store key in Credentials/ssh/" workflow actually works.
        let identityContainment: ContainmentMode
        if cfg.identityFile.lowercased().hasPrefix("credentials/") {
            identityContainment = .credentialsOnly
        } else {
            identityContainment = .workspaceExcludingCreds
        }
        let identityURL = try workspace.resolveSubpath(
            cfg.identityFile,
            containment: identityContainment
        )
        try setMode(file: identityURL, mode: 0o600)

        var args: [String] = []
        if forSCP {
            args.append(contentsOf: ["-P", String(cfg.port)])
        } else {
            args.append(contentsOf: ["-p", String(cfg.port)])
        }
        // Ignore the user's ssh_config; every option we need is inline.
        args.append(contentsOf: ["-F", "/dev/null"])
        args.append(contentsOf: ["-i", identityURL.path])
        args.append(contentsOf: ["-o", "IdentitiesOnly=yes"])
        args.append(contentsOf: ["-o", "UserKnownHostsFile=\(knownHosts.path)"])
        // Reject unknown host keys — require operator intervention on
        // first connect rather than silent TOFU.
        args.append(contentsOf: ["-o", "StrictHostKeyChecking=yes"])
        args.append(contentsOf: ["-o", "BatchMode=yes"])             // no password prompts
        args.append(contentsOf: ["-o", "ConnectTimeout=15"])
        args.append(contentsOf: ["-o", "ServerAliveInterval=20"])
        args.append(contentsOf: ["-o", "ControlMaster=auto"])
        args.append(contentsOf: ["-o", "ControlPath=\(controlPath.path)"])
        args.append(contentsOf: ["-o", "ControlPersist=60"])
        if !forSCP {
            args.append("\(cfg.user)@\(cfg.host)")
        }
        return args
    }

    // MARK: - Process runner

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    /// Routes through `ProcessRunner.runCapturing` — the canonical
    /// concurrent-drain implementation shared with every other one-shot
    /// subprocess in the codebase. Replaces the hand-rolled `_ProcessIOBox`
    /// + `_OnceFlag` pattern that previously lived here (and was copied
    /// verbatim across DockerTool, PackageManagerTool, FFMpegTool,
    /// GitForgeAPITool, ShortcutsTool). Same contract: timeout-bounded
    /// terminate, drained before exit, exactly-once continuation resume,
    /// no MainActor blocking.
    private func runProcess(executable: String,
                            arguments: [String],
                            stdin: Data?) async throws -> ProcessResult {
        let result = try await ProcessRunner.runCapturing(
            executable: executable,
            arguments: arguments,
            stdin: stdin,
            timeout: Self.runTimeoutSeconds
        )
        return ProcessResult(
            exitCode: result.exitCode,
            stdout: result.stdoutString,
            stderr: result.stderrString
        )
    }
}

// MARK: - SSHTool validation / filesystem helpers

extension SSHTool {
    /// Valid alias grammar per the plan: `^[a-z0-9_-]{1,32}$`.
    static func isValidHostAlias(_ alias: String) -> Bool {
        let trimmed = alias.trimmedBiscuitsValue
        guard (1...32).contains(trimmed.count) else { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyz0123456789_-")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Reject remote paths containing shell metacharacters. scp normally
    /// runs the path through the remote shell, so `$()`, backticks, `;`,
    /// pipes, newlines etc. are all dangerous. This check is belt-and-braces
    /// on top of the argv-only local invocation.
    static func isSafeRemotePath(_ path: String) -> Bool {
        let trimmed = path.trimmedBiscuitsValue
        guard !trimmed.isEmpty, trimmed.count <= 4096 else { return false }
        // BUG FIX: reject leading '-' so remote paths can't be smuggled
        // into scp's arg parser as flags (e.g. "-oProxyCommand=...").
        if trimmed.hasPrefix("-") { return false }
        let bad = CharacterSet(charactersIn: ";&|`$()<>\n\r\t*?\\\"'")
        return trimmed.unicodeScalars.allSatisfy { !bad.contains($0) }
    }

    fileprivate func setMode(file url: URL, mode: mode_t) throws {
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: NSNumber(value: mode)]
        try FileManager.default.setAttributes(attrs, ofItemAtPath: url.path)
    }
    fileprivate func setMode(directory url: URL, mode: mode_t) throws {
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: NSNumber(value: mode)]
        try FileManager.default.setAttributes(attrs, ofItemAtPath: url.path)
    }
}
