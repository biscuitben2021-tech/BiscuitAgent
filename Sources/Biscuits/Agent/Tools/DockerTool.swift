// DockerTool.swift — Docker/Podman container tool (Tier 2 §2.12).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 10 MCP tools that shell out to `docker` or `podman` via argv
// Process calls. User must have Docker Desktop / Podman installed.
//
// Security — plan §2.12:
//   - Image names validated as `^[a-z0-9._/-]+(:[\w.-]+)?(@sha256:[a-f0-9]{64})?$`.
//   - `--privileged`, `--cap-add`, `--device` flags are FORBIDDEN.
//   - Volume mounts MUST be contained within the workspace.
//   - All invocations via argv Process; never /bin/sh -c.

import Foundation

@MainActor
final class DockerTool: AgentToolProvider {
    let appID = "agent_docker"
    let providedToolNames = [
        "container_list",
        "container_logs",
        "container_inspect",
        "container_run",
        "container_exec",
        "container_stop",
        "container_rm",
        "image_pull",
        "image_list",
        "image_inspect"
    ]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?

    static let runTimeoutSeconds: TimeInterval = 300
    static let maxOutputBytes = 512 * 1024

    init(workspace: WorkspaceHandle? = nil) {
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "container_list",
                   description: "List running containers (and all containers with `all=true`).",
                   schema: h.schema(properties: [
                       "all": h.boolProp("Include stopped containers. Default false.")
                   ], required: []), format: format),
            h.tool(name: "container_logs",
                   description: "Fetch logs from a container. Returns up to 512 KB.",
                   schema: h.schema(properties: [
                       "container": h.stringProp("Container name or ID."),
                       "tail": h.intProp("Number of trailing lines. Default 200.")
                   ], required: ["container"]), format: format),
            h.tool(name: "container_inspect",
                   description: "Inspect a container (returns its JSON metadata).",
                   schema: h.schema(properties: [
                       "container": h.stringProp("Container name or ID.")
                   ], required: ["container"]), format: format),
            h.tool(name: "container_run",
                   description: "Run a new container from an image. Volume mounts must be inside the workspace. --privileged / --cap-add / --device are FORBIDDEN.",
                   schema: h.schema(properties: [
                       "image": h.stringProp("Image reference (name:tag or name@sha256:...)."),
                       "command": h.stringProp("Optional command to run inside the container."),
                       "name": h.stringProp("Optional container name."),
                       "env": [
                           "type": "object",
                           "description": "Map of env vars."
                       ],
                       "volumes": [
                           "type": "array",
                           "items": ["type": "string"],
                           "description": "Volume mounts as '<workspace-relative>:/path/in/container'."
                       ],
                       "ports": [
                           "type": "array",
                           "items": ["type": "string"],
                           "description": "Port mappings as 'host:container' (numeric only)."
                       ],
                       "detach": h.boolProp("Run detached. Default false.")
                   ], required: ["image"]), format: format),
            h.tool(name: "container_exec",
                   description: "Execute a command inside a running container (argv-style).",
                   schema: h.schema(properties: [
                       "container": h.stringProp("Container name or ID."),
                       "command": h.stringProp("Command to run (passed as the final argv element).")
                   ], required: ["container", "command"]), format: format),
            h.tool(name: "container_stop",
                   description: "Stop a running container.",
                   schema: h.schema(properties: [
                       "container": h.stringProp("Container name or ID.")
                   ], required: ["container"]), format: format),
            h.tool(name: "container_rm",
                   description: "Remove a container.",
                   schema: h.schema(properties: [
                       "container": h.stringProp("Container name or ID."),
                       "force": h.boolProp("Force-remove a running container. Default false.")
                   ], required: ["container"]), format: format),
            h.tool(name: "image_pull",
                   description: "Pull an image from a registry.",
                   schema: h.schema(properties: [
                       "image": h.stringProp("Image reference.")
                   ], required: ["image"]), format: format),
            h.tool(name: "image_list",
                   description: "List local container images.",
                   schema: h.schema(properties: [:], required: []), format: format),
            h.tool(name: "image_inspect",
                   description: "Inspect an image (returns JSON metadata).",
                   schema: h.schema(properties: [
                       "image": h.stringProp("Image reference.")
                   ], required: ["image"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["container_list", "container_logs", "container_inspect",
         "image_list", "image_inspect"].contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "container_run":
            return "Run container: \(call.arguments["image"]?.stringValue ?? "")"
        case "container_exec":
            return "Exec in \(call.arguments["container"]?.stringValue ?? "")"
        case "container_stop", "container_rm":
            return "\(call.name): \(call.arguments["container"]?.stringValue ?? "")"
        case "image_pull":
            return "Pull: \(call.arguments["image"]?.stringValue ?? "")"
        default:
            return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        guard let cli = Self.detectCLI() else {
            return .failure(.permanent(
                "Neither `docker` nor `podman` was found on PATH. Install one first."
            ), metadata: metadata())
        }

        switch input.toolName {
        case "container_list":      return await executeList(cli: cli, input: input, metadata: metadata)
        case "container_logs":      return await executeLogs(cli: cli, input: input, metadata: metadata)
        case "container_inspect":   return await executeInspect(cli: cli, input: input, metadata: metadata)
        case "container_run":       return await executeRun(cli: cli, input: input, metadata: metadata)
        case "container_exec":      return await executeExec(cli: cli, input: input, metadata: metadata)
        case "container_stop":      return await executeStop(cli: cli, input: input, metadata: metadata)
        case "container_rm":        return await executeRm(cli: cli, input: input, metadata: metadata)
        case "image_pull":          return await executeImagePull(cli: cli, input: input, metadata: metadata)
        case "image_list":          return await runEnv(cli, ["image", "ls"], metadata)
        case "image_inspect":
            guard let img = input.parameters["image"]?.stringValue,
                  Self.isValidImageRef(img) else {
                return .failure(.permanent("Invalid image reference"), metadata: metadata())
            }
            return await runEnv(cli, ["image", "inspect", img], metadata)
        default:
            return .failure(.permanent("Unknown docker tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Tool impls

    private func executeList(cli: String, input: AgentToolInput,
                             metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        let all = input.parameters["all"]?.boolValue ?? false
        var args = ["container", "ls"]
        if all { args.append("-a") }
        return await runEnv(cli, args, metadata)
    }

    private func executeLogs(cli: String, input: AgentToolInput,
                             metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let c = input.parameters["container"]?.stringValue,
              Self.isValidContainerID(c) else {
            return .failure(.permanent("Invalid container id/name"), metadata: metadata())
        }
        let tail = input.parameters["tail"]?.intValue ?? 200
        guard (1...10_000).contains(tail) else {
            return .failure(.permanent("tail must be between 1 and 10000"), metadata: metadata())
        }
        return await runEnv(cli, ["logs", "--tail", String(tail), c], metadata)
    }

    private func executeInspect(cli: String, input: AgentToolInput,
                                metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let c = input.parameters["container"]?.stringValue,
              Self.isValidContainerID(c) else {
            return .failure(.permanent("Invalid container id/name"), metadata: metadata())
        }
        return await runEnv(cli, ["container", "inspect", c], metadata)
    }

    private func executeStop(cli: String, input: AgentToolInput,
                             metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let c = input.parameters["container"]?.stringValue,
              Self.isValidContainerID(c) else {
            return .failure(.permanent("Invalid container id/name"), metadata: metadata())
        }
        return await runEnv(cli, ["stop", c], metadata)
    }

    private func executeRm(cli: String, input: AgentToolInput,
                           metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let c = input.parameters["container"]?.stringValue,
              Self.isValidContainerID(c) else {
            return .failure(.permanent("Invalid container id/name"), metadata: metadata())
        }
        let force = input.parameters["force"]?.boolValue ?? false
        var args = ["rm"]
        if force { args.append("-f") }
        args.append(c)
        return await runEnv(cli, args, metadata)
    }

    private func executeImagePull(cli: String, input: AgentToolInput,
                                  metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let img = input.parameters["image"]?.stringValue,
              Self.isValidImageRef(img) else {
            return .failure(.permanent("Invalid image reference"), metadata: metadata())
        }
        return await runEnv(cli, ["pull", img], metadata)
    }

    private func executeExec(cli: String, input: AgentToolInput,
                             metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let c = input.parameters["container"]?.stringValue,
              Self.isValidContainerID(c) else {
            return .failure(.permanent("Invalid container id/name"), metadata: metadata())
        }
        guard let cmd = input.parameters["command"]?.stringValue, !cmd.isEmpty,
              cmd.count <= 8192 else {
            return .failure(.permanent("Missing or oversized 'command'"), metadata: metadata())
        }
        // exec -- sh -c "<cmd>": we pass argv to the container's sh, but
        // the LOCAL invocation is still argv-only.
        return await runEnv(cli, ["exec", c, "sh", "-c", cmd], metadata)
    }

    private func executeRun(cli: String, input: AgentToolInput,
                            metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let img = input.parameters["image"]?.stringValue,
              Self.isValidImageRef(img) else {
            return .failure(.permanent("Invalid or missing 'image'"), metadata: metadata())
        }
        var args = ["run"]
        let detach = input.parameters["detach"]?.boolValue ?? false
        if detach { args.append("-d") }
        if let name = input.parameters["name"]?.stringValue, !name.isEmpty {
            guard Self.isValidContainerName(name) else {
                return .failure(.permanent("Invalid container 'name'"), metadata: metadata())
            }
            args.append(contentsOf: ["--name", name])
        }
        // env vars.
        if let env = input.parameters["env"]?.objectValue {
            for (key, value) in env {
                guard Self.isValidEnvName(key) else {
                    return .failure(.permanent("Invalid env var name: \(key)"), metadata: metadata())
                }
                let v = value.stringValue ?? ""
                if v.contains("\n") || v.contains("\r") {
                    return .failure(.permanent("env value contains control chars"), metadata: metadata())
                }
                args.append(contentsOf: ["-e", "\(key)=\(v)"])
            }
        }
        // volumes.
        if let vols = input.parameters["volumes"]?.arrayValue {
            for v in vols {
                guard let spec = v.stringValue else { continue }
                let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2 else {
                    return .failure(.permanent("Invalid volume spec: \(spec)"), metadata: metadata())
                }
                // Source must resolve inside the workspace.
                guard let ws = workspace else {
                    return .failure(.permanent("Workspace not available"), metadata: metadata())
                }
                let sourceURL: URL
                do {
                    sourceURL = try ws.resolveSubpath(parts[0], containment: .workspaceExcludingCreds)
                } catch {
                    return .failure(.permanent("Volume source rejected: \(error.localizedDescription)"),
                                    metadata: metadata())
                }
                guard Self.isValidContainerPath(parts[1]) else {
                    return .failure(.permanent("Invalid volume target: \(parts[1])"), metadata: metadata())
                }
                // BUG FIX: use `--mount` instead of `-v`. The legacy
                // `host:container[:options]` form splits on `:`, so a host
                // path containing `:` (legal on macOS) corrupts the parse.
                // `--mount type=bind,source=...,target=...` uses key=value
                // pairs and is robust against `:` in either side.
                args.append(contentsOf: [
                    "--mount", "type=bind,source=\(sourceURL.path),target=\(parts[1])"
                ])
            }
        }
        // ports.
        if let ports = input.parameters["ports"]?.arrayValue {
            for p in ports {
                guard let spec = p.stringValue else { continue }
                let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2,
                      Self.isNumericPort(parts[0]), Self.isNumericPort(parts[1]) else {
                    return .failure(.permanent("Invalid port spec: \(spec)"), metadata: metadata())
                }
                args.append(contentsOf: ["-p", "\(parts[0]):\(parts[1])"])
            }
        }

        args.append(img)
        if let cmd = input.parameters["command"]?.stringValue, !cmd.isEmpty {
            if cmd.count > 8192 {
                return .failure(.permanent("Oversized 'command'"), metadata: metadata())
            }
            // Pass as argv-style via sh -c inside the container.
            args.append(contentsOf: ["sh", "-c", cmd])
        }
        return await runEnv(cli, args, metadata)
    }

    // MARK: - Helpers

    private static func detectCLI() -> String? {
        if hasOnPath("docker") { return "docker" }
        if hasOnPath("podman") { return "podman" }
        return nil
    }

    /// BUG FIX: synchronous `waitUntilExit()` on MainActor froze the UI.
    /// Replace subprocess-based PATH probe with an in-process filesystem
    /// check against the PATH env var. Equivalent semantics, no blocking.
    private static func hasOnPath(_ name: String) -> Bool {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin"
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return true
            }
        }
        return false
    }

    static func isValidImageRef(_ s: String) -> Bool {
        let trimmed = s.trimmedBiscuitsValue
        guard (1...256).contains(trimmed.count) else { return false }
        // BUG FIX: reject leading '-' so values like "--privileged" can't
        // be smuggled into docker's arg parser as a flag before the image.
        if trimmed.hasPrefix("-") { return false }
        let pattern = #"^[a-z0-9._/-]+(:[\w.-]+)?(@sha256:[a-f0-9]{64})?$"#
        return trimmed.range(of: pattern, options: .regularExpression) != nil
    }

    static func isValidContainerID(_ s: String) -> Bool {
        let trimmed = s.trimmedBiscuitsValue
        guard (1...128).contains(trimmed.count) else { return false }
        // BUG FIX: reject leading '-' so container names can't be
        // interpreted as flags by docker when positioned before an option.
        if trimmed.hasPrefix("-") || trimmed.hasPrefix(".") { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func isValidContainerName(_ s: String) -> Bool { isValidContainerID(s) }

    static func isValidEnvName(_ s: String) -> Bool {
        let t = s.trimmedBiscuitsValue
        guard (1...64).contains(t.count) else { return false }
        let pattern = #"^[A-Za-z_][A-Za-z0-9_]*$"#
        return t.range(of: pattern, options: .regularExpression) != nil
    }

    static func isValidContainerPath(_ s: String) -> Bool {
        let t = s.trimmedBiscuitsValue
        guard t.hasPrefix("/"), (1...1024).contains(t.count) else { return false }
        // BUG FIX: ':' rejected to block mount-option smuggling like
        // "/app:ro,z" which becomes "-v host:/app:ro,z" (docker reads the
        // extra field as mount options — read-only / SELinux label / etc).
        let bad = CharacterSet(charactersIn: ";&|`$()<>\n\r*?\\\"':")
        return t.unicodeScalars.allSatisfy { !bad.contains($0) }
    }

    static func isNumericPort(_ s: String) -> Bool {
        let t = s.trimmedBiscuitsValue
        guard let n = Int(t), (1...65535).contains(n) else { return false }
        return true
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private func runEnv(_ cli: String, _ arguments: [String],
                        _ metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        do {
            let result = try await runProcess(
                executable: "/usr/bin/env",
                arguments: [cli] + arguments
            )
            var text = result.stdout.isEmpty ? result.stderr : result.stdout
            // BUG FIX: truncate by UTF-8 byte count, not character count.
            if text.utf8.count > Self.maxOutputBytes {
                let idx = text.utf8.index(text.utf8.startIndex, offsetBy: Self.maxOutputBytes, limitedBy: text.utf8.endIndex) ?? text.utf8.endIndex
                text = (String(text.utf8[text.utf8.startIndex..<idx]) ?? String(text.prefix(Self.maxOutputBytes / 4))) + "\n[truncated]"
            }
            if result.exitCode == 0 {
                return .success(.text(text), metadata: metadata())
            }
            return .failure(.transient("\(cli) failed (exit \(result.exitCode)): \(text)"),
                            metadata: metadata())
        } catch {
            return .failure(.transient("\(cli) invocation failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    /// Routes through `ProcessRunner.runCapturing` — the canonical
    /// concurrent-drain implementation shared with every other one-shot
    /// subprocess in the codebase. Replaces the hand-rolled `_ProcessIOBox`
    /// + `_OnceFlag` pattern that lived here. Same contract: timeout-bounded,
    /// drained before `waitUntilExit`, exactly-once continuation resume.
    private func runProcess(executable: String, arguments: [String]) async throws -> ProcessResult {
        let result = try await ProcessRunner.runCapturing(
            executable: executable,
            arguments: arguments,
            timeout: Self.runTimeoutSeconds
        )
        return ProcessResult(
            exitCode: result.exitCode,
            stdout: result.stdoutString,
            stderr: result.stderrString
        )
    }
}
