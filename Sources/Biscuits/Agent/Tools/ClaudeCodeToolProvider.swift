import Foundation

/// First-class Claude Code worker adapter.
///
/// This is intentionally separate from the generic `vm_cli_claude` escape
/// hatch. The generic CLI tool accepts raw shell args; this provider exposes a
/// structured, reviewable delegation surface that:
///   - scopes Claude auth to the one Claude subprocess,
///   - mirrors the run into the Terminal app,
///   - optionally creates a git branch before edits,
///   - returns status + diff output for the user to review.
@MainActor
final class ClaudeCodeToolProvider: AgentToolProvider {
    let appID = "claude_code"
    let toolVersion = "1.0.0"

    private weak var terminalApp: VMTerminalApp?

    init(terminalApp: VMTerminalApp) {
        self.terminalApp = terminalApp
    }

    var providedToolNames: [String] { ["claude_code_delegate"] }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(
                name: "claude_code_delegate",
                description: "Delegate a coding task to Claude Code inside the AgentOS sandbox. Runs in the Terminal's Claude Code tab, scopes auth to the Claude subprocess, optionally creates a git branch, and returns the final output plus git status/diff for review. Does not push, deploy, or merge.",
                schema: h.schema(properties: [
                    "prompt": h.stringProp("Detailed coding task for Claude Code. Include constraints, files, and verification commands."),
                    "project_path": h.stringProp("AgentOS path to run in, usually /workspace/<project> or /home. Defaults to the Terminal working directory."),
                    "timeout": h.intProp("Timeout in seconds (default 300, max 1800)."),
                    "use_git_branch": h.boolProp("Create/switch to a biscuits/claude-code-* git branch before running when inside a git repo. Default true.")
                ], required: ["prompt"]),
                format: format
            )
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        guard let terminalApp else {
            return .failure(
                AgentToolError(
                    code: "CLAUDE_CODE_UNAVAILABLE",
                    message: "Terminal app is not available.",
                    retryable: false,
                    suggestedFix: nil
                ),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        guard let prompt = input.parameters["prompt"]?.stringValue,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(
                AgentToolError(
                    code: "CLAUDE_CODE_MISSING_PROMPT",
                    message: "Missing prompt.",
                    retryable: false,
                    suggestedFix: "Pass a detailed coding task in the prompt field."
                ),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        // BUG FIX: clamp timeout to [1, 1800] as documented in the tool
        // description. Without this an LLM-supplied value of e.g. 99999999
        // (or 0/negative) would either schedule a Claude subprocess that
        // runs effectively forever, or be reinterpreted as "no timeout"
        // by the underlying runner depending on the platform.
        let rawTimeout = input.parameters["timeout"]?.intValue ?? 300
        let timeout = max(1, min(rawTimeout, 1800))
        let projectPath = input.parameters["project_path"]?.stringValue
        let useBranch = input.parameters["use_git_branch"]?.boolValue ?? true
        let result = await terminalApp.runClaudeCode(
            prompt: prompt,
            projectPath: projectPath,
            timeout: timeout,
            useGitBranch: useBranch
        )
        let metadata = AgentToolMetadata.measured(start: start, toolVersion: toolVersion)
        if result.isError {
            return .failure(
                AgentToolError(
                    code: "CLAUDE_CODE_FAILED",
                    message: result.content,
                    retryable: true,
                    suggestedFix: "Check Claude Code installation/auth in the AgentOS health panel, then retry."
                ),
                metadata: metadata
            )
        }
        return .success(.text(result.content), metadata: metadata)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let prompt = call.arguments["prompt"]?.stringValue ?? ""
        return "Claude Code: \(prompt.prefix(80))"
    }

    func isReadOnly(_ toolName: String) -> Bool { false }

    func reportsAuthoritativeMutationStatus(for toolName: String) -> Bool { true }
}

