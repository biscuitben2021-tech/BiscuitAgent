import Foundation

// MARK: - User Profile Tool
// Lets the agent explicitly remember/forget facts about the user via tool calls.
// Complements the automatic MemoryExtractor (which runs after every turn). The
// agent should call `user_profile_remember` whenever the user says something
// memorable like "I prefer X" or "I work at Y" — even outside the LLM extractor
// pass — and `user_profile_forget` to drop stale/incorrect facts.
//
// Backed by `UserProfileStore` (soul.md + memories.md).

final class UserProfileTool: AgentToolProvider {
    let appID = "user_profile"
    let providedToolNames = ["user_profile_remember", "user_profile_forget", "user_profile_read"]
    let toolVersion = "1.0.0"

    private let profileStore: UserProfileStore

    init(profileStore: UserProfileStore) {
        self.profileStore = profileStore
    }

    // MARK: - Tool Definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let rememberSchema = MCPToolHelper.schema(
            properties: [
                "fact": MCPToolHelper.stringProp("A short third-person sentence to remember about the user. e.g., 'Uses Gmail.', 'Lives in Tokyo.', 'Working on Biscuits Swift app.'"),
                "section": [
                    "type": "string",
                    "description": "Which memory section to file the fact under.",
                    "enum": ["identity", "projects", "preferences", "people", "facts"]
                ]
            ],
            required: ["fact", "section"]
        )

        let forgetSchema = MCPToolHelper.schema(
            properties: [
                "contains": MCPToolHelper.stringProp("A substring to match against existing memory bullets. Any bullet whose text contains this substring (case-insensitive) will be removed.")
            ],
            required: ["contains"]
        )

        let readSchema = MCPToolHelper.schema(properties: [:], required: [])

        return [
            MCPToolHelper.tool(
                name: "user_profile_remember",
                description: "Remember a new fact about the user long-term. Use this whenever the user reveals something stable (preferences, projects, identity, people in their life) so future conversations across all platforms have the context.",
                schema: rememberSchema,
                format: format
            ),
            MCPToolHelper.tool(
                name: "user_profile_forget",
                description: "Remove a remembered fact from the user profile. Pass a substring that uniquely identifies the bullet(s) to drop. Use sparingly — only when the user explicitly asks you to forget something or you discover a stored fact is wrong.",
                schema: forgetSchema,
                format: format
            ),
            MCPToolHelper.tool(
                name: "user_profile_read",
                description: "Read the full user profile (memories.md). Usually unnecessary because it's already in the system prompt — call this only if the user asks 'what do you know about me?' and you want to recite the file verbatim.",
                schema: readSchema,
                format: format
            )
        ]
    }

    // MARK: - Execution

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        switch input.toolName {
        case "user_profile_remember":
            return await executeRemember(input, start: start)
        case "user_profile_forget":
            return await executeForget(input, start: start)
        case "user_profile_read":
            return await executeRead(start: start)
        default:
            return .failure(.permanent("Unknown tool: \(input.toolName)"),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    private func executeRemember(_ input: AgentToolInput, start: Date) async -> AgentToolOutput {
        guard let fact = input.parameters["fact"]?.stringValue, !fact.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'fact'"),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        }
        guard let sectionRaw = input.parameters["section"]?.stringValue,
              let section = parseSection(sectionRaw) else {
            return .failure(.permanent("Missing or invalid 'section'. Must be one of: identity, projects, preferences, people, facts."),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        }
        do {
            try await profileStore.appendMemory(fact, section: section)
            return .success(.text("Remembered under \(section.rawValue): \(fact)"),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        } catch {
            return .failure(.transient("Failed to write memory: \(error.localizedDescription)"),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    private func executeForget(_ input: AgentToolInput, start: Date) async -> AgentToolOutput {
        guard let needle = input.parameters["contains"]?.stringValue, !needle.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'contains'"),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        }
        do {
            try await profileStore.forget(matching: needle)
            return .success(.text("Forgot any memories matching: \(needle)"),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        } catch {
            return .failure(.transient("Failed to forget: \(error.localizedDescription)"),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    private func executeRead(start: Date) async -> AgentToolOutput {
        let memories = await profileStore.loadMemories()
        return .success(.text(memories),
                      metadata: .measured(start: start, toolVersion: toolVersion))
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "user_profile_remember":
            let fact = call.arguments["fact"]?.stringValue ?? ""
            let short = fact.count > 60 ? String(fact.prefix(60)) + "…" : fact
            return "Remember: \(short)"
        case "user_profile_forget":
            let needle = call.arguments["contains"]?.stringValue ?? ""
            return "Forget anything containing: \(needle)"
        case "user_profile_read":
            return "Read user profile"
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "user_profile_read"
    }

    // MARK: - Helpers

    private func parseSection(_ raw: String) -> UserProfileSection? {
        switch raw.lowercased() {
        case "identity": return .identity
        case "projects": return .projects
        case "preferences": return .preferences
        case "people": return .people
        case "facts": return .facts
        default: return nil
        }
    }
}
