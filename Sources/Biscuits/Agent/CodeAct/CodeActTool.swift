import Foundation

// MARK: - CodeAct Tool

/// Top-level `python_act` tool. The model passes a Python source string; we
/// route it through `CodeActExecutor` so it runs inside the Linux VM with
/// every other AgentToolProvider exposed as a Python function via the
/// auto-generated `biscuits_tools.py`.
///
/// This is the action-language entry point — when a task involves more than
/// two chained operations, the model is instructed (in the system prompt) to
/// reach for `python_act` instead of emitting one ToolCall per step.
@MainActor
final class CodeActTool: AgentToolProvider {
    let appID = "code_act"
    let providedToolNames = ["python_act"]
    let toolVersion = "1.0.0"

    private let executor: CodeActExecutor
    /// Pulled at execution time so we can resolve the active conversation ID
    /// without threading it through every tool call.
    weak var vmState: VMState?
    /// Used purely to back-link the parent message ID for child-event grouping
    /// in the activity panel — same pattern as `SubAgentTaskTool`.
    weak var chatViewModel: ChatViewModel?

    init(executor: CodeActExecutor) {
        self.executor = executor
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let schema = MCPToolHelper.schema(
            properties: [
                "code": MCPToolHelper.stringProp(
                    "Python source to execute. Every other tool is exposed as a callable function (e.g. `files_list('/root/Workspace/Documents')`, `terminal_run('git status')`). Globals from previous python_act calls in this conversation are restored automatically — assign results to variables and reference them in follow-up turns. Use list comprehensions, control flow, and try/except instead of emitting many individual tool calls."
                )
            ],
            required: ["code"]
        )
        return [
            MCPToolHelper.tool(
                name: "python_act",
                description: "Run a block of Python inside the workspace VM. Every Biscuits tool is available as a Python function so you can chain N tool calls in a single round-trip with native control flow. Use this whenever a task needs more than ~2 chained operations (filtering, mapping, reading multiple files, conditional logic). Globals persist across turns within this conversation.",
                schema: schema,
                format: format
            )
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        guard let code = input.parameters["code"]?.stringValue, !code.isEmpty else {
            return .failure(
                .permanent("Missing required parameter: 'code'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        guard let conversationID = vmState?.currentConversationID else {
            return .failure(
                .permanent("python_act called with no active conversation context"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        // Resolve the parent tool call ID + message ID at execution time so the
        // RPC watcher's child events back-link to this exact call (mirrors the
        // SubAgentTaskTool pattern).
        let parentToolCallID = input.parameters["__parent_tool_call_id__"]?.stringValue
            ?? UUID().uuidString
        let parentMsgID = chatViewModel?.activeConversation?.messages
            .reversed()
            .first(where: { msg in
                msg.role == .assistant && (msg.toolCalls?.contains(where: { $0.id == parentToolCallID }) ?? false)
            })?
            .id.uuidString

        let result = await executor.run(
            conversationID: conversationID,
            toolCallID: parentToolCallID,
            parentMessageID: parentMsgID,
            code: code
        )

        let body = formatResult(result)
        let metadata = AgentToolMetadata.measured(start: start, toolVersion: toolVersion)
        if result.isError {
            return .failure(
                AgentToolError(
                    code: result.timedOut ? "TIMEOUT" : "PYTHON_ERROR",
                    message: body,
                    retryable: !result.timedOut,
                    suggestedFix: result.timedOut ? "Reduce the work per call or split into multiple python_act blocks" : "Inspect the traceback in stderr and emit a corrected python_act block"
                ),
                metadata: metadata
            )
        }
        return .success(.text(body), metadata: metadata)
    }

    /// Override the default protocol bridge so we can stash the parent ToolCall
    /// ID into params (same trick `SubAgentTaskTool` uses) — there's no other
    /// way to get the call ID into `executeStandard`.
    func execute(_ call: ToolCall) async -> ToolResultPayload {
        var params = call.arguments
        params["__parent_tool_call_id__"] = .string(call.id)
        let input = AgentToolInput(toolName: call.name, parameters: params, context: .empty)
        let output = await executeStandard(input)
        if output.success {
            return ToolResultPayload(toolCallID: call.id, content: output.data.asText, isError: false)
        }
        return ToolResultPayload(
            toolCallID: call.id,
            content: output.error?.message ?? "python_act failed",
            isError: true
        )
    }

    func describeToolCall(_ call: ToolCall) -> String {
        if let code = call.arguments["code"]?.stringValue {
            let firstLine = code.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? code
            let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
            if trimmed.count > 60 {
                return "python_act: \(trimmed.prefix(57))…"
            }
            return "python_act: \(trimmed)"
        }
        return "python_act"
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // The Python block can call any tool, including mutating ones. The
        // matrix gate on `python_act` itself is what guards this.
        false
    }

    // MARK: - Result formatting

    /// Render `CodeActResult` as the text the model will see in the next turn.
    /// Sections are skipped when empty so trivial calls don't burn tokens on
    /// blank "stderr:" / "dropped:" headers.
    private func formatResult(_ result: CodeActResult) -> String {
        var parts: [String] = []
        if !result.stdout.isEmpty {
            parts.append("stdout:\n\(result.stdout.trimmingCharacters(in: .newlines))")
        }
        if !result.stderr.isEmpty {
            parts.append("stderr:\n\(result.stderr.trimmingCharacters(in: .newlines))")
        }
        if result.timedOut {
            parts.append("[TIMED OUT after \(CodeActExecutor.perCallTimeoutSeconds)s]")
        }
        if result.exitCode != 0 {
            parts.append("exit: \(result.exitCode)")
        }
        if !result.droppedGlobals.isEmpty {
            parts.append("note: the following globals were not picklable and will not survive to the next turn: \(result.droppedGlobals.joined(separator: ", "))")
        }
        if parts.isEmpty {
            return "(no output, exit 0)"
        }
        return parts.joined(separator: "\n\n")
    }
}
