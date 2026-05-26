import Foundation

// MARK: - FastModeToolProvider

/// Exposes the `fast_mode` tool to the parent agent. Calling it dispatches
/// the task to the fixed roster of specialist subagents defined in
/// `FastModeRunner.defaultRoster` (Coder + Bug Hunter by default), running
/// in parallel, and returns the merged result.
///
/// This is a high-level orchestration tool — the agent calls it when a task
/// benefits from a code+audit split (e.g. "build a small web app and look
/// for bugs in it"). The sub-agents share the workspace and a scratchpad
/// file for lightweight coordination. To hand-pick a single specialist
/// instead, the chat layer also exposes `/agent <name> <task>` — both code
/// paths share the same `SubagentRegistry`.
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
                    "The full task description to dispatch to the Fast Mode roster (Coder + Bug Hunter by default). Be detailed — each subagent starts with no memory of the current conversation."
                ),
                "team_size": MCPToolHelper.intProp(
                    "Optional cap on the number of subagents to dispatch (1-5). Defaults to the full roster length. Use 1 to force a Coder-only run."
                ),
                "max_turns_per_agent": MCPToolHelper.intProp(
                    "Maximum inner model-tool-model iterations each subagent may run. Default 6, max 8."
                )
            ],
            required: ["task"]
        )
        return [
            MCPToolHelper.tool(
                name: "fast_mode",
                description: """
                    Run a task in Fast Mode — dispatch it to a fixed roster of specialist \
                    subagents (Coder + Bug Hunter by default), all running in parallel and \
                    sharing the workspace via files and a coordination scratchpad. Results \
                    are merged into a single coherent response. Use this when the task \
                    benefits from a code-and-audit split (e.g. "code out a website"). For \
                    a single hand-picked specialist instead, the chat slash command \
                    `/agent <name> <task>` runs one subagent on its own.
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

        // Guard against out-of-range values: ToolValue.intValue calls Int(n)
        // on the underlying Double, which traps on NaN/Inf/values outside
        // Int's representable range. Use safe conversion instead.
        let teamSize = input.parameters["team_size"].flatMap { v -> Int? in
            guard case .number(let n) = v, n.isFinite,
                  n >= Double(Int.min), n <= Double(Int.max) else { return nil }
            return Int(n)
        }
        let maxTurns = input.parameters["max_turns_per_agent"].flatMap { v -> Int? in
            guard case .number(let n) = v, n.isFinite,
                  n >= Double(Int.min), n <= Double(Int.max) else { return nil }
            return Int(n)
        }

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

        // Pass the active conversation ID through so the runner's `activeRun`
        // state is back-linked to the right chat. The model-initiated path
        // doesn't have a placeholder assistant message — the merged result
        // is returned via the normal tool-result mechanism — so we leave
        // placeholderMessageID nil. The progress view treats nil as "tool-
        // initiated" and renders the same per-agent rows.
        let convUUID = parentConvID.flatMap { UUID(uuidString: $0) }

        do {
            let result = try await runner.runTeam(
                task: task,
                teamSize: teamSize,
                maxTurnsPerAgent: maxTurns,
                parentToolCallID: parentToolCallID,
                parentConversationID: parentConvID,
                parentMessageID: parentMsgID,
                placeholderMessageID: nil,
                conversationID: convUUID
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
        let rawSize = call.arguments["team_size"]?.intValue ?? FastModeRunner.defaultTeamSize
        let teamSize = max(0, min(rawSize, FastModeRunner.maxTeamSize))
        let rosterNames = FastModeRunner.defaultRoster
            .prefix(teamSize)
            .compactMap { SubagentRegistry.find($0)?.name }
            .joined(separator: " + ")
        if rosterNames.isEmpty {
            return "Fast Mode: \(teamSize)-agent parallel run"
        }
        return "Fast Mode: \(rosterNames) running in parallel"
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // The orchestrator itself doesn't mutate state — the inner tools do,
        // and they go through the matrix individually.
        true
    }
}
