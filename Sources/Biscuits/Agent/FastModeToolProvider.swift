import Foundation

// MARK: - FastModeToolProvider

/// Exposes the `fast_mode` tool to the parent agent. Calling it decomposes
/// the task into parallel subtasks, spawns a coordinated team of sub-agents,
/// and returns the merged result.
///
/// This is a high-level orchestration tool — the agent decides when a task
/// benefits from parallelism (e.g. "build a full-stack feature with tests")
/// and delegates to fast mode. The sub-agents share the VM workspace and a
/// scratchpad file for lightweight coordination.
@MainActor
final class FastModeToolProvider: AgentToolProvider {
    let appID = "agent_fast_mode"
    let providedToolNames = ["fast_mode"]
    let toolVersion = "1.0.0"

    private let runner: FastModeRunner
    /// The chat view-model holds the active conversation; we read its current
    /// conversation/message IDs at execution time so events can be back-linked.
    weak var chatViewModel: ChatViewModel?

    init(runner: FastModeRunner) {
        self.runner = runner
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let schema = MCPToolHelper.schema(
            properties: [
                "task": MCPToolHelper.stringProp(
                    "The full task description to execute in parallel. Be detailed — each sub-agent starts with no memory of the current conversation."
                ),
                "team_size": MCPToolHelper.intProp(
                    "Number of parallel sub-agents (1-5). Default 3 for standard tasks, up to 5 for complex multi-part tasks. Each agent costs tokens/money."
                ),
                "max_turns_per_agent": MCPToolHelper.intProp(
                    "Maximum inner model-tool-model iterations each sub-agent may run. Default 6, max 8."
                )
            ],
            required: ["task"]
        )
        return [
            MCPToolHelper.tool(
                name: "fast_mode",
                description: """
                    Run a task in Fast Mode — decompose it into parallel subtasks and \
                    execute them simultaneously with a team of sub-agents. Each agent works \
                    on a different aspect (e.g. backend, frontend, tests) and they share the \
                    workspace via files and a coordination scratchpad. Results are merged \
                    into a single coherent response. Use this for complex, multi-part tasks \
                    that benefit from parallelism. Not useful for simple single-step tasks.
                    """,
                schema: schema,
                format: format
            )
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        guard let task = input.parameters["task"]?.stringValue,
              !task.trimmedBiscuitsValue.isEmpty else {
            return .failure(
                .permanent("Missing required parameter: 'task'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        let teamSize = input.parameters["team_size"]?.intValue
        let maxTurns = input.parameters["max_turns_per_agent"]?.intValue

        // Resolve parent IDs at call time for event back-linking.
        let parentToolCallID = input.parameters["__parent_tool_call_id__"]?.stringValue
            ?? UUID().uuidString
        let parentConvID = chatViewModel?.activeConversation?.id.uuidString
        let parentMsgID = chatViewModel?.activeConversation?.messages
            .reversed()
            .first(where: { msg in
                msg.role == .assistant && (msg.toolCalls?.contains(where: { $0.id == parentToolCallID }) ?? false)
            })?
            .id.uuidString

        do {
            let result = try await runner.runTeam(
                task: task,
                teamSize: teamSize,
                maxTurnsPerAgent: maxTurns,
                parentToolCallID: parentToolCallID,
                parentConversationID: parentConvID,
                parentMessageID: parentMsgID
            )

            // Build a structured response
            let successCount = result.agents.filter(\.didSucceed).count
            let failCount = result.agents.count - successCount
            var responseText = result.merged

            // Append team summary footer
            responseText += "\n\n---\n"
            responseText += "**Fast Mode Summary:** \(successCount)/\(result.agents.count) agents succeeded"
            if failCount > 0 {
                responseText += " (\(failCount) failed)"
            }
            if result.estimatedCostUSD > 0 {
                responseText += String(format: " | Est. cost: $%.4f", result.estimatedCostUSD)
            }

            return .success(
                .text(responseText),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        } catch let err as FastModeError {
            return .failure(
                .permanent(err.errorDescription ?? "Fast Mode failed"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        } catch {
            return .failure(
                .permanent("Fast Mode failed: \(error.localizedDescription)"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        var params = call.arguments
        // Tag the call ID into params so executeStandard can read it back.
        params["__parent_tool_call_id__"] = .string(call.id)
        let input = AgentToolInput(toolName: call.name, parameters: params, context: .empty)
        let output = await executeStandard(input)
        if output.success {
            return ToolResultPayload(toolCallID: call.id, content: output.data.asText, isError: false)
        }
        return ToolResultPayload(
            toolCallID: call.id,
            content: output.error?.message ?? "Fast Mode failed",
            isError: true
        )
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let teamSize = call.arguments["team_size"]?.intValue ?? FastModeRunner.defaultTeamSize
        return "Fast Mode: \(teamSize)-agent parallel team"
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // The orchestrator itself doesn't mutate state — the inner tools do,
        // and they go through the matrix individually.
        true
    }
}
