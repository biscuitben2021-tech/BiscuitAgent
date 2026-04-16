import Foundation

// MARK: - Goal Stack Tool Provider
//
// Exposes the four hierarchical-planning tools to the LLM:
//
//   goal_push      — open a new sub-goal under the current cursor (or an
//                    explicit parent). The model uses this when it realises
//                    a leaf is too coarse and wants to decompose it.
//   goal_pop       — close the current sub-goal with an outcome and bubble
//                    the cursor back up to the parent.
//   goal_backtrack — abandon the current subtree and pivot to an ancestor.
//                    Triggers a one-line entry in `BacktrackLessonsStore`
//                    so future runs can be primed with the lesson.
//   goal_status    — read-only: return the current tree as indented markdown.
//
// The same `GoalStack` instance is shared with `AutonomousAgentLoop`, which
// drives backtracks directly (in-process) when a leaf blows its error budget.
// That symmetry is intentional: there is exactly one source of truth for
// the goal tree, mutated by either the model or the loop with identical
// semantics.

@MainActor
final class GoalStackProvider: AgentToolProvider {

    let appID = "agent_goal_stack"
    let providedToolNames = ["goal_push", "goal_pop", "goal_backtrack", "goal_status"]
    let toolVersion = "1.0.0"

    private let stack: GoalStack
    /// Wired by `AppCoordinator` after construction (mirrors the existing
    /// post-init weak-assign pattern). Optional so the provider can be built
    /// before the lessons store is.
    weak var lessonsStore: BacktrackLessonsStore?

    init(stack: GoalStack) {
        self.stack = stack
    }

    // MARK: - Tool definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let pushSchema = MCPToolHelper.schema(
            properties: [
                "description": MCPToolHelper.stringProp(
                    "Short description of the new sub-goal. The model should write this as an imperative — 'Inspect the parser before splitting it', not 'inspecting the parser'."
                ),
                "constraints": [
                    "type": "array",
                    "items": ["type": "string"],
                    "description": "Optional invariants this sub-goal must respect (e.g. 'do not modify shared state'). Surface in the tree view alongside the goal."
                ]
            ],
            required: ["description"]
        )
        let popSchema = MCPToolHelper.schema(
            properties: [
                "outcome": MCPToolHelper.stringProp(
                    "How this sub-goal ended. Must be one of: completed, failed, abandoned."
                ),
                "result": MCPToolHelper.stringProp(
                    "Optional 1-2 sentence summary of what the sub-goal produced. Stored on the goal node and visible in the tree view."
                )
            ],
            required: ["outcome"]
        )
        let backtrackSchema = MCPToolHelper.schema(
            properties: [
                "to_id": MCPToolHelper.stringProp(
                    "8-character or full UUID prefix of an ancestor goal (read from `goal_status`). The current subtree up to this ancestor is marked abandoned."
                ),
                "reason": MCPToolHelper.stringProp(
                    "Why this approach didn't work. Recorded as a lesson in lessons.md so future runs can avoid the same dead end."
                )
            ],
            required: ["to_id", "reason"]
        )
        let statusSchema = MCPToolHelper.schema(properties: [:], required: [])

        return [
            MCPToolHelper.tool(
                name: "goal_push",
                description: "Open a new sub-goal under the current cursor. Use when a leaf goal is too coarse and you want to decompose it before attempting any work. The cursor automatically moves onto the new sub-goal.",
                schema: pushSchema,
                format: format
            ),
            MCPToolHelper.tool(
                name: "goal_pop",
                description: "Close the current sub-goal with an outcome (completed/failed/abandoned). The cursor returns to the parent. The parent auto-promotes to completed only when every sibling is terminal.",
                schema: popSchema,
                format: format
            ),
            MCPToolHelper.tool(
                name: "goal_backtrack",
                description: "Abandon the current subtree and pivot to an ancestor goal. Records a lesson so future runs can avoid the same dead end. Use when the approach you've been pursuing has hit a wall and you want to try a different branch.",
                schema: backtrackSchema,
                format: format
            ),
            MCPToolHelper.tool(
                name: "goal_status",
                description: "Read-only: return the current goal tree as indented markdown, with status icons, error counts, and a `>` cursor marker. Use this whenever you've lost your bearings or before deciding to push/pop/backtrack.",
                schema: statusSchema,
                format: format
            )
        ]
    }

    // MARK: - Execution

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        switch input.toolName {
        case "goal_push":
            return executePush(input, start: start)
        case "goal_pop":
            return executePop(input, start: start)
        case "goal_backtrack":
            return executeBacktrack(input, start: start)
        case "goal_status":
            let md = stack.renderMarkdown()
            return .success(.text(md), metadata: .measured(start: start, toolVersion: toolVersion))
        default:
            return .failure(
                .permanent("Unknown tool: \(input.toolName)"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
    }

    private func executePush(_ input: AgentToolInput, start: Date) -> AgentToolOutput {
        guard let desc = input.parameters["description"]?.stringValue, !desc.isEmpty else {
            return .failure(
                .permanent("goal_push requires non-empty 'description'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        let constraints = input.parameters["constraints"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard let goal = stack.push(parentID: nil, description: desc, constraints: constraints) else {
            return .failure(
                .permanent("No active plan — bootstrap the goal stack before calling goal_push"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        let path = stack.pathToRoot(from: goal.id).reversed().map(\.description).joined(separator: " > ")
        let body = "goal_id=\(goal.id.uuidString)\npath=\(path)"
        return .success(.text(body), metadata: .measured(start: start, toolVersion: toolVersion))
    }

    private func executePop(_ input: AgentToolInput, start: Date) -> AgentToolOutput {
        let outcomeRaw = input.parameters["outcome"]?.stringValue?.lowercased() ?? ""
        let outcome: GoalStack.Goal.Status
        switch outcomeRaw {
        case "completed", "done", "complete", "success", "succeeded":
            outcome = .completed
        case "failed", "fail", "error":
            outcome = .failed
        case "abandoned", "abandon", "skipped", "skip":
            outcome = .abandoned
        default:
            return .failure(
                .permanent("goal_pop 'outcome' must be one of: completed, failed, abandoned"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        let result = input.parameters["result"]?.stringValue
        guard let parent = stack.pop(outcome: outcome, result: result) else {
            return .failure(
                .permanent("No active goal — nothing to pop"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        let body = "popped, cursor now on: \(parent.description) [\(parent.id.uuidString.prefix(8))]"
        return .success(.text(body), metadata: .measured(start: start, toolVersion: toolVersion))
    }

    private func executeBacktrack(_ input: AgentToolInput, start: Date) -> AgentToolOutput {
        guard let toIDRaw = input.parameters["to_id"]?.stringValue, !toIDRaw.isEmpty else {
            return .failure(
                .permanent("goal_backtrack requires 'to_id'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        guard let reason = input.parameters["reason"]?.stringValue, !reason.isEmpty else {
            return .failure(
                .permanent("goal_backtrack requires non-empty 'reason'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        // Resolve to_id — accept either a full UUID or an 8-char prefix the
        // model probably copied off `goal_status`.
        guard let cursorID = stack.cursorID else {
            return .failure(
                .permanent("No active cursor — backtrack requires a live goal"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        let path = stack.pathToRoot(from: cursorID)
        let normalized = toIDRaw.lowercased()
        guard let target = path.first(where: {
            let s = $0.id.uuidString.lowercased()
            return s == normalized || s.hasPrefix(normalized)
        }) else {
            return .failure(
                .permanent("to_id '\(toIDRaw)' is not an ancestor of the current cursor — call goal_status to see valid ancestor ids"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        guard target.id != cursorID else {
            return .failure(
                .permanent("to_id is the current cursor — backtrack requires an ancestor, not self"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        guard let newCursor = stack.backtrack(to: target.id, reason: reason) else {
            return .failure(
                .permanent("Backtrack failed"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        // Best-effort lesson append. We deliberately swallow errors here —
        // the backtrack itself succeeded, and the lessons store is a
        // future-prompts hint, not a hard dependency of the loop.
        lessonsStore?.appendLesson(category: "backtrack", body: reason)
        let body = "backtracked, cursor now on: \(newCursor.description) [\(newCursor.id.uuidString.prefix(8))]"
        return .success(.text(body), metadata: .measured(start: start, toolVersion: toolVersion))
    }

    // MARK: - Protocol bookkeeping

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "goal_push":
            let d = call.arguments["description"]?.stringValue ?? "?"
            return "Push sub-goal: \(d)"
        case "goal_pop":
            let o = call.arguments["outcome"]?.stringValue ?? "?"
            return "Pop sub-goal (\(o))"
        case "goal_backtrack":
            return "Backtrack to ancestor goal"
        case "goal_status":
            return "Read goal tree"
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "goal_status"
    }
}
