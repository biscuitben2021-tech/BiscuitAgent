// ProjectHandoffTool.swift — app-owned checkpoint API for project chats.
// Location: Sources/Biscuits/Projects/

import Foundation

@MainActor
final class ProjectHandoffTool: AgentToolProvider {
    let appID = "project_handoff"
    let providedToolNames = ["handoff_append"]
    let toolVersion = "1.0.0"

    private weak var brainStore: ProjectBrainStore?
    private let currentProjectID: () -> UUID?

    init(brainStore: ProjectBrainStore, currentProjectID: @escaping () -> UUID?) {
        self.brainStore = brainStore
        self.currentProjectID = currentProjectID
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(
                name: "handoff_append",
                description: "Append a concise checkpoint entry to the active project's handoff.md under a named section. Use this in project chats and routines after meaningful changes, decisions, tests, blockers, or next-step notes. It updates the Last updated marker and preserves the handoff.md section structure. Never include secrets, API keys, passwords, tokens, credentials, or raw sensitive data.",
                schema: h.schema(properties: [
                    "section": h.stringProp("Target handoff section, e.g. Current state, Session log, Changes made, What to do next, Potential adds, or Blockers / questions."),
                    "entry": h.stringProp("Concise factual Markdown entry to append. Plain text is converted to a bullet automatically.")
                ], required: ["section", "entry"]),
                format: format
            )
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        false
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let section = call.arguments["section"]?.stringValue ?? "handoff"
        return "Update handoff: \(section)"
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        guard input.toolName == "handoff_append" else {
            return .failure(.permanent("Unknown project handoff tool: \(input.toolName)"), metadata: metadata())
        }
        guard let brainStore else {
            return .failure(.permanent("Project handoff store is unavailable."), metadata: metadata())
        }
        guard let projectID = currentProjectID() else {
            return .failure(
                .permanent("handoff_append is only available while running inside a project chat or project routine."),
                metadata: metadata()
            )
        }
        guard let section = input.parameters["section"]?.stringValue,
              let entry = input.parameters["entry"]?.stringValue else {
            return .failure(.permanent("Missing required arguments: section and entry."), metadata: metadata())
        }

        do {
            let result = try brainStore.appendHandoff(
                section: section,
                entry: entry,
                for: projectID
            )
            let updatedAt = ISO8601DateFormatter().string(from: result.updatedAt)
            return .success(
                .json(.object([
                    "project_id": .string(result.projectID.uuidString),
                    "section": .string(result.section),
                    "entry": .string(result.entry),
                    "updated_at": .string(updatedAt)
                ])),
                metadata: metadata()
            )
        } catch {
            return .failure(.permanent(error.localizedDescription), metadata: metadata())
        }
    }
}
