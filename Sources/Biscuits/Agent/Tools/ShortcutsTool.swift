// ShortcutsTool.swift — macOS Shortcuts.app integration (Tier 2 §2.5).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 2 MCP tools backed by `/usr/bin/shortcuts` (macOS 12+ system CLI):
//   shortcuts_list: enumerate the user's shortcuts
//   shortcuts_run:  run a shortcut by name, optionally with stdin input
//
// Security:
//   - `name` passed as a single argv argument — never interpolated into a
//     shell command. `/bin/sh -c` is not used anywhere.
//   - Input text is either written to stdin or to a workspace-contained
//     temp file (+ `--input-path`). Never shell-interpolated.
//   - Output is captured and treated as UNTRUSTED for prompt-injection
//     purposes: control characters stripped, length capped at 32 KB.

import Foundation

@MainActor
final class ShortcutsTool: AgentToolProvider {
    let appID = "agent_shortcuts"
    let providedToolNames = ["shortcuts_list", "shortcuts_run"]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?

    /// Cap on shortcut output we return to the agent.
    static let maxOutputBytes = 32 * 1024
    /// Cap on input text we pass to a shortcut.
    static let maxInputBytes = 256 * 1024
    /// Wall-clock timeout.
    static let runTimeoutSeconds: TimeInterval = 60

    init(workspace: WorkspaceHandle? = nil) {
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "shortcuts_list",
                   description: "List the user's Shortcuts (names only).",
                   schema: h.schema(properties: [:], required: []), format: format),
            h.tool(name: "shortcuts_run",
                   description: "Run a Shortcut by name. Optional 'input' is piped as stdin to the shortcut. Output is captured and returned (max 32 KB, control chars stripped).",
                   schema: h.schema(properties: [
                       "name": h.stringProp("Exact shortcut name as it appears in Shortcuts.app."),
                       "input": h.stringProp("Optional text input (piped to stdin). Max 256 KB.")
                   ], required: ["name"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool { toolName == "shortcuts_list" }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "shortcuts_list": return "List Shortcuts"
        case "shortcuts_run":
            return "Run Shortcut: \(call.arguments["name"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "shortcuts_list":  return await executeList(metadata: metadata)
        case "shortcuts_run":   return await executeRun(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown shortcuts tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Tool impls

    private func executeList(metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        do {
            let result = try await runProcess(
                executable: "/usr/bin/shortcuts",
                arguments: ["list"],
                stdin: nil
            )
            if result.exitCode != 0 {
                return .failure(.transient("shortcuts list failed (exit \(result.exitCode)): \(result.stderr)"),
                                metadata: metadata())
            }
            let cleaned = Self.sanitizeOutput(result.stdout)
            if cleaned.isEmpty {
                return .success(.text("No shortcuts found. Create one in Shortcuts.app first."),
                                metadata: metadata())
            }
            return .success(.text(cleaned), metadata: metadata())
        } catch {
            return .failure(.transient("shortcuts list failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeRun(_ input: AgentToolInput,
                            metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        let rawName = (input.parameters["name"]?.stringValue ?? "").trimmedBiscuitsValue
        guard !rawName.isEmpty, rawName.count <= 256 else {
            return .failure(.permanent("Missing or oversized 'name' (max 256 chars)."),
                            metadata: metadata())
        }
        // Defensively reject control characters in the name — `shortcuts`
        // itself doesn't allow shortcuts with these names, but we bail
        // early rather than pass through.
        if rawName.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return .failure(.permanent("Shortcut name contains control characters."),
                            metadata: metadata())
        }
        // BUG FIX: reject leading '-' so a crafted shortcut name like '-h'
        // or '--help' can't be re-interpreted as a CLI flag by /usr/bin/shortcuts
        // when positioned as the second argv element. Same class as the
        // DockerTool / PackageManagerTool / SSHTool leading-dash guards.
        if rawName.hasPrefix("-") {
            return .failure(.permanent("Shortcut name cannot start with '-' (would be parsed as a flag)."),
                            metadata: metadata())
        }

        let inputText = input.parameters["input"]?.stringValue ?? ""
        if inputText.utf8.count > Self.maxInputBytes {
            return .failure(.permanent("Input too large (max \(Self.maxInputBytes) bytes)."),
                            metadata: metadata())
        }

        let stdinData = inputText.isEmpty ? nil : Data(inputText.utf8)

        // Build argv: `shortcuts run "<name>"`.
        // BUG FIX: `--input-type` is not a valid `shortcuts(1)` flag.
        // Use `--input-path -` to read input from stdin and
        // `--output-path -` to write shortcut output to stdout.
        var args = ["run", rawName, "--output-path", "-"]
        if !inputText.isEmpty {
            args.append(contentsOf: ["--input-path", "-"])
        }

        do {
            let result = try await runProcess(
                executable: "/usr/bin/shortcuts",
                arguments: args,
                stdin: stdinData
            )
            if result.exitCode != 0 {
                return .failure(.transient("shortcuts run failed (exit \(result.exitCode)): \(result.stderr)"),
                                metadata: metadata())
            }
            let cleaned = Self.sanitizeOutput(result.stdout)
            return .success(.text(cleaned), metadata: metadata())
        } catch {
            return .failure(.transient("shortcuts run failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    // MARK: - Helpers

    /// Strip ASCII control characters (except newline + tab) and cap at
    /// `maxOutputBytes`. Shortcuts output is otherwise arbitrary — treat
    /// it as an untrusted string that may contain prompt-injection
    /// payloads.
    static func sanitizeOutput(_ s: String) -> String {
        let scalars = s.unicodeScalars.filter { scalar in
            if scalar == "\n" || scalar == "\t" { return true }
            // Strip ASCII control chars (< 0x20) and DEL (0x7F).
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
            return true
        }
        var out = String(String.UnicodeScalarView(scalars))
        // BUG FIX: cap by UTF-8 byte count — not `prefix(N)` which counts
        // characters and can leave the result over the byte cap for
        // multi-byte text.
        if out.utf8.count > maxOutputBytes {
            let idx = out.utf8.index(out.utf8.startIndex, offsetBy: maxOutputBytes, limitedBy: out.utf8.endIndex) ?? out.utf8.endIndex
            out = (String(out.utf8[out.utf8.startIndex..<idx]) ?? String(out.prefix(maxOutputBytes / 4)))
                + "\n[truncated — output exceeded 32 KB]"
        }
        return out
    }

    // MARK: - Process runner

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    /// Routes through `ProcessRunner.runCapturing` — the canonical
    /// concurrent-drain implementation shared across every one-shot
    /// subprocess in the codebase. The runner writes stdin off the calling
    /// actor (matching the prior off-MainActor stdin write here) so the
    /// 256KB shortcut input payload doesn't block on the pipe's 64KB buffer
    /// when the call originates from MainActor.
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
