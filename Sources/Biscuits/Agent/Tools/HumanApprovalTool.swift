// HumanApprovalTool.swift — Active human approval channel for the agent.
//
// The `.confirm` permission tier in `PermissionMatrix` is a PASSIVE gate: it
// only fires when the agent calls a tool that the matrix already classifies as
// mutating (writes, sends, etc.). There was no way for the agent to
// proactively pause and ask the user before a piece of irreversible reasoning
// — e.g. "I'm about to spend $X on infra; confirm?" or "I'm about to commit
// to a one-way schema migration; OK?"
//
// This tool fills that gap. The agent calls `agent_request_human_approval`
// with a `reason` and `action_description`; the tool is registered at the
// `.confirm` permission level so the existing confirmation UX (the same
// dialog `terminal_run` and `email_send` already use) surfaces the agent's
// own message to the user. On approve, the tool returns "approved" and the
// agent proceeds. On deny, the router returns an isError result and the
// agent gets a clear signal to stop.
//
// SECURITY: the tool itself is a pure compute over its arguments. The
// load-bearing piece is the PermissionMatrix `.confirm` rule registered in
// `PermissionMatrix.defaultRules` for the tool name, which guarantees the
// user-confirmation dialog fires before the tool dispatches.

import Foundation

@MainActor
final class HumanApprovalTool: AgentToolProvider {
    let appID = "agent_human_approval"
    let providedToolNames = ["agent_request_human_approval"]
    let toolVersion = "1.0.0"

    init() {}

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let schema = MCPToolHelper.schema(
            properties: [
                "reason": MCPToolHelper.stringProp(
                    "Why you are pausing for approval. One or two sentences explaining what's at stake. Shown verbatim to the user."
                ),
                "action_description": MCPToolHelper.stringProp(
                    "What you are about to do that needs sign-off. Use a clear, concrete verb phrase, e.g. 'delete the /Documents/old-clients/ folder (147 files)' or 'submit a $42 charge to the user's PayPal account'."
                )
            ],
            required: ["reason", "action_description"]
        )
        return [
            MCPToolHelper.tool(
                name: "agent_request_human_approval",
                description: "Pause and ask the user for explicit approval before taking an irreversible or high-stakes action. Use this when you would otherwise be about to commit money, delete data, send something to a third party, or do anything you cannot undo. The user sees `reason` and `action_description` in a confirmation dialog; approval returns the string 'approved' and you may proceed. Denial returns an error and you must abort the planned action.",
                schema: schema,
                format: format
            )
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        guard let reason = input.parameters["reason"]?.stringValue, !reason.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'reason'"), metadata: metadata())
        }
        guard let action = input.parameters["action_description"]?.stringValue, !action.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'action_description'"), metadata: metadata())
        }

        // The `.confirm` permission tier in PermissionMatrix means the router
        // has ALREADY shown the user a confirmation prompt and they approved
        // before we got here. Returning "approved" is the contract: the
        // agent's next turn sees the explicit affirmative and proceeds.
        // Denial never reaches this code path — the router short-circuits
        // with an isError result on deny.
        let body = "approved\nReason: \(reason)\nAction: \(action)"
        return .success(.text(body), metadata: metadata())
    }

    func describeToolCall(_ call: ToolCall) -> String {
        // This string is what the user actually sees in the confirmation
        // dialog. Lead with the action so they understand what they're
        // approving, then include the agent's reasoning so they can sanity-
        // check it.
        let action = call.arguments["action_description"]?.stringValue ?? "an unspecified action"
        let reason = call.arguments["reason"]?.stringValue ?? "(no reason given)"
        return "Agent requests approval to: \(action)\n\nReason: \(reason)"
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // NOT read-only — the tool's whole purpose is to force the
        // `.confirm` confirmation path. Marking it read-only would let
        // an agent-autonomy setting demote it back to auto-execute.
        false
    }

    func reportsAuthoritativeMutationStatus(for toolName: String) -> Bool {
        // Authoritative: when `isReadOnly` returns false here, the router
        // escalates any matrix `.auto` to `.confirm` defense-in-depth.
        // This guards against future glob-rule drift accidentally
        // demoting `agent_request_human_approval` to auto.
        true
    }
}
