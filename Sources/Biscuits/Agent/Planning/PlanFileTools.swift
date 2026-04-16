import Foundation

// MARK: - Plan File Tool Provider
//
// Exposes three structured tools the LLM can call to read and mutate the live
// `plan.md`. Schemas are JSON-only — `plan_update_subtask` cannot rewrite a
// subtask's label or id, and `plan_log_decision` is append-only — so the model
// can mark progress without accidentally rewriting the plan into uselessness.

@MainActor
final class PlanFileToolProvider: AgentToolProvider {
    let appID = "agent_planning"
    let providedToolNames = ["plan_read", "plan_update_subtask", "plan_log_decision"]
    let toolVersion = "1.0.0"

    private let manager: PlanFileManager

    init(manager: PlanFileManager) {
        self.manager = manager
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let readSchema = MCPToolHelper.schema(properties: [:])
        let updateSchema = MCPToolHelper.schema(
            properties: [
                "id": MCPToolHelper.intProp(
                    "Numeric subtask id from the plan (the (N) in `- [ ] (N) ...`). Required."
                ),
                "status": [
                    "type": "string",
                    "enum": ["pending", "in_progress", "completed", "failed", "skipped"],
                    "description": "New status for this subtask."
                ],
                "note": MCPToolHelper.stringProp(
                    "Optional one-line note appended to the subtask (e.g. why it failed, what was found)."
                )
            ],
            required: ["id", "status"]
        )
        let decisionSchema = MCPToolHelper.schema(
            properties: [
                "decision": MCPToolHelper.stringProp(
                    "What was decided. One sentence."
                ),
                "rationale": MCPToolHelper.stringProp(
                    "Why this decision was made. One sentence."
                )
            ],
            required: ["decision", "rationale"]
        )

        return [
            MCPToolHelper.tool(
                name: "plan_read",
                description: "Read the live plan.md for the current multi-step task. Returns the verbatim user goal, all subtasks with their status, the constraints/open-questions/decisions log. Use this whenever you need to remember what you're supposed to be doing.",
                schema: readSchema,
                format: format
            ),
            MCPToolHelper.tool(
                name: "plan_update_subtask",
                description: "Mark a subtask in plan.md with a new status. Use after each step you complete (or fail). Cannot rename the subtask or add new ones — only the loop / autonomous mode bootstraps subtasks. Pass a `note` to record what happened (one line).",
                schema: updateSchema,
                format: format
            ),
            MCPToolHelper.tool(
                name: "plan_log_decision",
                description: "Append a decision + rationale to the plan.md decisions log. Use whenever you choose between two reasonable approaches, or when you skip something on purpose. Append-only — you cannot rewrite past decisions.",
                schema: decisionSchema,
                format: format
            )
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "plan_read":
            if let md = manager.currentMarkdown() {
                return .success(.text(md), metadata: metadata())
            }
            return .success(.text("(no active plan — call plan_update_subtask after the autonomous loop bootstraps one, or run a multi-step request to create one)"), metadata: metadata())

        case "plan_update_subtask":
            guard let id = input.parameters["id"]?.intValue else {
                return .failure(.permanent("Missing required parameter: 'id' (int)"), metadata: metadata())
            }
            guard let statusRaw = input.parameters["status"]?.stringValue else {
                return .failure(.permanent("Missing required parameter: 'status' (string)"), metadata: metadata())
            }
            let status = PlanFileManager.SubtaskStatus(loose: statusRaw)
            let note = input.parameters["note"]?.stringValue
            let ok = await manager.updateSubtask(id: id, status: status, note: note)
            if !ok {
                return .failure(
                    .notFound("No subtask with id \(id) in the active plan, or no plan is active."),
                    metadata: metadata()
                )
            }
            return .success(.text("Updated subtask \(id) to \(status.rawValue)."), metadata: metadata())

        case "plan_log_decision":
            guard let decision = input.parameters["decision"]?.stringValue, !decision.isEmpty else {
                return .failure(.permanent("Missing required parameter: 'decision' (string)"), metadata: metadata())
            }
            guard let rationale = input.parameters["rationale"]?.stringValue, !rationale.isEmpty else {
                return .failure(.permanent("Missing required parameter: 'rationale' (string)"), metadata: metadata())
            }
            await manager.logDecision(decision: decision, rationale: rationale)
            return .success(.text("Decision logged."), metadata: metadata())

        default:
            return .failure(.permanent("Unknown plan tool: \(input.toolName)"), metadata: metadata())
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "plan_read": return "Reading plan.md"
        case "plan_update_subtask":
            if let id = call.arguments["id"]?.intValue,
               let status = call.arguments["status"]?.stringValue {
                return "Plan: subtask \(id) → \(status)"
            }
            return "Updating plan subtask"
        case "plan_log_decision":
            if let decision = call.arguments["decision"]?.stringValue {
                return "Plan: log decision (\(decision.prefix(40)))"
            }
            return "Logging plan decision"
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // plan_read is purely read; the mutators only touch the dedicated plan
        // file under /root/Workspace/.biscuits/, which is not user content.
        // We mark them all as read-only so they auto-execute without surfacing
        // a confirmation prompt — they're metadata about agent state, not user
        // data.
        true
    }
}
