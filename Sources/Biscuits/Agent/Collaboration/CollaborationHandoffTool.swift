import Foundation

// MARK: - Collaboration Handoff Tool
// Registers collaboration tools with the AssistantToolRouter so the LLM can:
// 1. Hand off tasks to specialist agents (collaboration_handoff)
// 2. List available agents (collaboration_list_agents)
// 3. Check session status (collaboration_status)

final class CollaborationHandoffTool: AgentToolProvider {
    let appID = "agent_collaboration"
    let providedToolNames = ["collaboration_handoff", "collaboration_list_agents", "collaboration_status"]
    let toolVersion = "1.0.0"

    private let manager: CollaborationManager

    init(manager: CollaborationManager) {
        self.manager = manager
    }

    // MARK: - Tool Definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let handoffSchema = MCPToolHelper.schema(
            properties: [
                "to_agent": MCPToolHelper.stringProp("ID of the agent to hand off to. Use collaboration_list_agents to see available IDs."),
                "reason": MCPToolHelper.stringProp("Why this handoff is needed — what expertise does the target agent bring?"),
                "context": MCPToolHelper.stringProp("Key context the receiving agent needs to continue the work effectively."),
                "completed_work": MCPToolHelper.stringProp("Summary of what you have accomplished so far (optional)."),
            ],
            required: ["to_agent", "reason", "context"]
        )

        let listSchema = MCPToolHelper.schema(
            properties: [
                "division": MCPToolHelper.stringProp("Filter by division (e.g., 'engineering', 'design', 'testing'). Omit to list all."),
            ]
        )

        let statusSchema = MCPToolHelper.schema(properties: [:])

        return [
            MCPToolHelper.tool(
                name: "collaboration_handoff",
                description: "Hand off the current task to a different specialist agent. Use when the task requires expertise outside your specialty. The receiving agent will continue with the context you provide.",
                schema: handoffSchema,
                format: format
            ),
            MCPToolHelper.tool(
                name: "collaboration_list_agents",
                description: "List available specialist agents you can hand off to. Shows agent IDs, names, divisions, and specialties.",
                schema: listSchema,
                format: format
            ),
            MCPToolHelper.tool(
                name: "collaboration_status",
                description: "Check the current collaboration session status, including active agent and handoff history.",
                schema: statusSchema,
                format: format
            ),
        ]
    }

    // MARK: - Execution

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()

        switch input.toolName {
        case "collaboration_handoff":
            return await executeHandoff(input, start: start)
        case "collaboration_list_agents":
            return await executeListAgents(input, start: start)
        case "collaboration_status":
            return await executeStatus(start: start)
        default:
            return .failure(
                .notFound("Unknown tool: \(input.toolName)"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "collaboration_handoff":
            let target = call.arguments["to_agent"]?.stringValue ?? "unknown"
            return "Handing off to \(target)"
        case "collaboration_list_agents":
            return "Listing available agents"
        case "collaboration_status":
            return "Checking collaboration status"
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName != "collaboration_handoff"
    }

    // MARK: - Tool Implementations

    private func executeHandoff(_ input: AgentToolInput, start: Date) async -> AgentToolOutput {
        guard let toAgent = input.parameters["to_agent"]?.stringValue, !toAgent.isEmpty else {
            return .failure(
                .permanent("Missing required parameter: 'to_agent'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        guard let reason = input.parameters["reason"]?.stringValue, !reason.isEmpty else {
            return .failure(
                .permanent("Missing required parameter: 'reason'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        guard let context = input.parameters["context"]?.stringValue, !context.isEmpty else {
            return .failure(
                .permanent("Missing required parameter: 'context'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        let completedWork = input.parameters["completed_work"]?.stringValue

        // Resolve the agent
        guard let targetAgent = manager.catalog.agent(byID: toAgent) else {
            // Try fuzzy match by name
            let matches = manager.catalog.search(query: toAgent)
            if matches.isEmpty {
                return .failure(
                    .notFound("Agent '\(toAgent)' not found. Use collaboration_list_agents to see available agents."),
                    metadata: .measured(start: start, toolVersion: toolVersion)
                )
            }
            // Suggest closest matches
            let suggestions = matches.prefix(5).map { "\($0.emoji) \($0.id) — \($0.name)" }.joined(separator: "\n")
            return .failure(
                .notFound("Agent '\(toAgent)' not found. Did you mean one of these?\n\(suggestions)"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        // Execute the handoff
        let messageIndex = 0 // Will be set properly by the conversation system
        guard let record = manager.handoff(
            toAgentID: targetAgent.id,
            reason: reason,
            contextSummary: context,
            completedWork: completedWork,
            messageIndex: messageIndex
        ) else {
            return .failure(
                .permanent("Handoff failed unexpectedly"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        let fromName = record.fromAgentID ?? "User"
        let response = """
        Handoff successful.
        From: \(fromName)
        To: \(targetAgent.emoji) \(targetAgent.name) (\(targetAgent.division))
        Reason: \(reason)

        The next response will come from \(targetAgent.name). \
        They specialize in: \(targetAgent.vibe)
        """

        return .success(
            .text(response),
            metadata: .measured(start: start, toolVersion: toolVersion)
        )
    }

    private func executeListAgents(_ input: AgentToolInput, start: Date) async -> AgentToolOutput {
        let division = input.parameters["division"]?.stringValue
        let summary = manager.availableAgentSummaries(division: division)
        return .success(.text(summary), metadata: .measured(start: start, toolVersion: toolVersion))
    }

    private func executeStatus(start: Date) async -> AgentToolOutput {
        let status = manager.sessionStatus()
        return .success(.text(status), metadata: .measured(start: start, toolVersion: toolVersion))
    }
}
