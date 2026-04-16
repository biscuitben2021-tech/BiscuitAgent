import Foundation

// MARK: - Fast Mode Errors

enum FastModeError: LocalizedError {
    case notEnabled
    case decompositionFailed(String)
    case noSubtasksGenerated
    case allAgentsFailed(String)
    case teamSizeLimitExceeded(Int)
    case mergeFailed(String)

    var errorDescription: String? {
        switch self {
        case .notEnabled:
            return "Fast Mode is not enabled. Enable it in Settings > Agent."
        case .decompositionFailed(let why):
            return "Fast Mode could not decompose the task: \(why)"
        case .noSubtasksGenerated:
            return "Fast Mode decomposition produced no parallelizable subtasks."
        case .allAgentsFailed(let summary):
            return "Every sub-agent in the fast-mode team failed: \(summary)"
        case .teamSizeLimitExceeded(let cap):
            return "Fast Mode team size \(cap) exceeds the maximum allowed."
        case .mergeFailed(let why):
            return "Fast Mode merge step failed: \(why)"
        }
    }
}

// MARK: - Fast Mode Subtask

/// A single parallelizable subtask produced by the decomposition step.
struct FastModeSubtask: Identifiable {
    let id = UUID()
    /// Zero-based index within the team. Stable across the result array.
    let index: Int
    /// Short role label for the sub-agent (e.g. "Backend Engineer", "Test Writer").
    let role: String
    /// Full prompt the sub-agent receives, including role context and shared
    /// scratchpad instructions.
    let prompt: String
    /// Tool names the sub-agent is allowed to call. Must be a subset of the
    /// parent router's tools.
    let toolAllowlist: [String]?
}

/// One sub-agent's result within a fast-mode team execution.
struct FastModeAgentResult: Identifiable {
    let id = UUID()
    /// The subtask this agent was assigned.
    let subtask: FastModeSubtask
    /// The sub-agent's final assistant text. Empty when the agent failed.
    let answer: String
    /// Wall-clock duration in seconds.
    let durationSeconds: Double
    /// Set when the sub-agent threw before producing a useful answer.
    let error: String?

    var didSucceed: Bool { error == nil && !answer.isEmpty }
}

/// Aggregate output of one fast-mode run.
struct FastModeResult {
    let agents: [FastModeAgentResult]
    /// Synthesized answer from the merge step. Empty when merge returned nothing.
    let merged: String
    /// Lines written to the shared scratchpad by sub-agents.
    let scratchpadLines: [String]
    /// Estimated USD cost of this fast-mode run.
    let estimatedCostUSD: Double
}

// MARK: - FastModeRunner

/// Takes a user's task, decomposes it into parallel subtasks via `TaskPlanner`,
/// spawns N sub-agents (using `SubAgentRunner`) that work as a coordinated team
/// sharing a scratchpad file, and merges their results into a coherent response.
///
/// Design:
///   - Sub-agents share the same VM workspace (read/write files via LinuxBridge).
///   - A shared scratchpad at `/root/.fast_mode/scratchpad.md` enables lightweight
///     cross-agent communication (each agent can read and append).
///   - After all agents finish, a merge step synthesizes individual outputs.
///   - Team size adapts to complexity: 3 agents for standard, 5 for complex tasks.
///
/// Inherits the parent's settings, OAuth, API gateway, event store, permission
/// matrix, and cost governor so budget enforcement applies uniformly.
@MainActor
final class FastModeRunner {

    // MARK: - Caps

    /// Hard upper bound on team size. Prevents runaway spawning.
    static let maxTeamSize = 5
    /// Default team size for standard-complexity tasks.
    static let defaultTeamSize = 3
    /// Inner-loop turn budget per sub-agent.
    static let maxTurnsPerAgent = 8
    /// Default inner-loop turns.
    static let defaultTurnsPerAgent = 6
    /// Token wall per sub-agent (half the main loop's budget).
    static let perAgentTokenCap = 60_000
    /// Scratchpad path inside the VM.
    static let scratchpadPath = "/root/.fast_mode/scratchpad.md"

    /// Default write-capable allowlist for fast-mode sub-agents. These agents
    /// are doing real work (writing code, files, tests), so they need write
    /// tools — unlike the research-only defaults in SubAgentRunner.
    static let defaultWriteAllowlist: Set<String> = [
        // Read
        "files_list", "files_read", "files_search", "files_info",
        "browser_navigate", "browser_read_page", "browser_search",
        "browser_extract_links", "browser_history", "browser_back", "browser_fetch",
        "web_search",
        "code_view",
        "notes_read", "notes_list",
        "terminal_run", "terminal_read",
        // Write
        "files_write", "files_append", "files_mkdir", "files_move", "files_delete",
        "code_create", "code_open", "code_write", "code_edit", "code_insert", "code_save",
        "notes_create", "notes_edit", "notes_append", "notes_save",
        // DB
        "db_open", "db_query", "db_exec", "db_schema", "db_list",
    ]

    // MARK: - Dependencies

    private let settingsStore: BiscuitsSettingsStore
    private let parentRouter: AssistantToolRouter
    private let permissionMatrix: PermissionMatrix
    private let eventStore: AgentEventStore?
    private let oauthManager: OAuthManager?
    private let apiGateway: APIGateway?
    private let costGovernor: CostGovernor?
    private let session: URLSession

    /// Reference to LinuxBridge for scratchpad file operations.
    /// Optional because the bridge may not be available if VM boot failed.
    weak var linuxBridge: LinuxBridge?

    /// Reference to TaskPlanner for decomposition.
    var taskPlanner: TaskPlanner?

    init(
        settingsStore: BiscuitsSettingsStore,
        parentRouter: AssistantToolRouter,
        permissionMatrix: PermissionMatrix,
        eventStore: AgentEventStore?,
        oauthManager: OAuthManager?,
        apiGateway: APIGateway?,
        costGovernor: CostGovernor?,
        session: URLSession = .shared
    ) {
        self.settingsStore = settingsStore
        self.parentRouter = parentRouter
        self.permissionMatrix = permissionMatrix
        self.eventStore = eventStore
        self.oauthManager = oauthManager
        self.apiGateway = apiGateway
        self.costGovernor = costGovernor
        self.session = session
    }

    // MARK: - Public Entry Point

    /// Run a fast-mode team execution. Decomposes the task, spawns parallel
    /// sub-agents, and returns the merged result.
    ///
    /// - Parameters:
    ///   - task: The user's full task description.
    ///   - teamSize: Requested team size. Clamped to `1...maxTeamSize`.
    ///   - maxTurnsPerAgent: Inner loop cap per agent. Defaults to 6.
    ///   - parentToolCallID: ID of the parent's tool call (for event tagging).
    ///   - parentConversationID: ID of the parent conversation (for back-linking).
    ///   - parentMessageID: ID of the parent assistant message (for back-linking).
    func runTeam(
        task: String,
        teamSize: Int?,
        maxTurnsPerAgent: Int?,
        parentToolCallID: String,
        parentConversationID: String?,
        parentMessageID: String?
    ) async throws -> FastModeResult {
        let settings = settingsStore.settings
        guard settings.fastModeEnabled else {
            throw FastModeError.notEnabled
        }

        let resolvedTeamSize = max(1, min(teamSize ?? Self.defaultTeamSize, Self.maxTeamSize))
        let resolvedTurns = max(1, min(maxTurnsPerAgent ?? Self.defaultTurnsPerAgent, Self.maxTurnsPerAgent))

        // ── Step 1: Decompose the task into subtasks ─────────────────────
        let subtasks = try await decomposeTask(task, teamSize: resolvedTeamSize)
        if subtasks.isEmpty {
            throw FastModeError.noSubtasksGenerated
        }

        // ── Step 2: Initialize shared scratchpad ─────────────────────────
        await initializeScratchpad(task: task, subtasks: subtasks)

        // ── Step 3: Spawn sub-agents in parallel ─────────────────────────
        let costBefore = costGovernor?.costThisConversation ?? 0
        let agentResults = await runSubAgentsInParallel(
            subtasks: subtasks,
            maxTurns: resolvedTurns,
            parentToolCallID: parentToolCallID,
            parentConversationID: parentConversationID,
            parentMessageID: parentMessageID
        )

        // Check that at least one agent succeeded
        let successes = agentResults.filter(\.didSucceed)
        if successes.isEmpty {
            let errors = agentResults.compactMap(\.error).joined(separator: "; ")
            throw FastModeError.allAgentsFailed(errors.isEmpty ? "No output" : errors)
        }

        // ── Step 4: Read scratchpad contents ─────────────────────────────
        let scratchpadLines = await readScratchpad()

        // ── Step 5: Merge results ────────────────────────────────────────
        let merged = await mergeResults(
            task: task,
            results: agentResults,
            scratchpadLines: scratchpadLines
        )

        let costAfter = costGovernor?.costThisConversation ?? 0
        let estimatedCost = max(0, costAfter - costBefore)

        // ── Step 6: Clean up scratchpad ──────────────────────────────────
        await cleanupScratchpad()

        return FastModeResult(
            agents: agentResults,
            merged: merged,
            scratchpadLines: scratchpadLines,
            estimatedCostUSD: estimatedCost
        )
    }

    // MARK: - Decomposition

    /// Decomposes the user's task into parallelizable subtasks using an LLM call.
    /// Falls back to a role-based split when the TaskPlanner is unavailable.
    private func decomposeTask(_ task: String, teamSize: Int) async throws -> [FastModeSubtask] {
        let settings = settingsStore.settings
        guard settings.isModelConfigured else {
            throw FastModeError.decompositionFailed("No model configured.")
        }

        let credential = settings.apiKey.trimmedBiscuitsValue
        guard !credential.isEmpty || settings.modelProvider.isLocal else {
            throw FastModeError.decompositionFailed("No API key configured.")
        }

        // Build a decomposition prompt that asks the LLM to split the task
        // into N parallel roles with specific assignments.
        let systemPrompt = """
        You are a task decomposition engine for a team of \(teamSize) AI agents. \
        Given a user task, split it into \(teamSize) parallel subtasks that can be \
        worked on simultaneously by different agents.

        Each agent has access to a shared Linux workspace with files, terminal, \
        browser, code editor, notes, and database tools. They share a scratchpad \
        file for lightweight coordination.

        Return ONLY valid JSON with this schema:
        {
          "subtasks": [
            {
              "role": "short role name (e.g. 'Backend Engineer', 'Test Writer')",
              "assignment": "detailed description of what this agent should do",
              "tools_needed": ["tool_name_1", "tool_name_2"]
            }
          ]
        }

        Rules:
        - Each subtask must be independently executable in parallel
        - Subtasks should complement each other (no duplicate work)
        - If the task is too small to split, return a single subtask
        - Roles should map to natural divisions (backend/frontend, code/tests, research/implementation)
        - tools_needed should list only the tools each agent actually needs
        """

        let messages: [[String: Any]] = [
            ["role": "user", "content": task]
        ]

        var request: URLRequest
        let body: [String: Any]

        if settings.modelProvider.usesAnthropicAPI {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty, let url = URL(string: "\(base)/v1/messages") else {
                throw FastModeError.decompositionFailed("No API endpoint configured.")
            }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(credential, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = [
                "model": settings.resolvedModelName,
                "max_tokens": 2048,
                "system": systemPrompt,
                "messages": messages
            ]
        } else {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty, let url = URL(string: "\(base)/v1/chat/completions") else {
                throw FastModeError.decompositionFailed("No API endpoint configured.")
            }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            body = [
                "model": settings.resolvedModelName,
                settings.openAIChatTokenParameterName: 2048,
                "messages": [["role": "system", "content": systemPrompt]] + messages
            ]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw FastModeError.decompositionFailed("LLM returned HTTP \(status)")
        }

        let responseText = try extractLLMText(data, settings: settings)
        return parseSubtasks(responseText, teamSize: teamSize, originalTask: task)
    }

    /// Parse the LLM's JSON response into subtasks.
    private func parseSubtasks(_ text: String, teamSize: Int, originalTask: String) -> [FastModeSubtask] {
        // Extract JSON from the response
        var jsonString = text
        if let start = text.range(of: "{"), let end = text.range(of: "}", options: .backwards) {
            jsonString = String(text[start.lowerBound...end.upperBound])
        }

        guard let data = jsonString.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawSubtasks = json["subtasks"] as? [[String: Any]] else {
            // Fallback: create a simple role-based split
            BiscuitsLog.assistant.warning("FastMode: Failed to parse decomposition JSON, using fallback roles")
            return fallbackSubtasks(originalTask: originalTask, teamSize: teamSize)
        }

        let parentToolNames = Set(parentRouter.allToolNames())

        return rawSubtasks.enumerated().map { index, raw in
            let role = raw["role"] as? String ?? "Agent \(index + 1)"
            let assignment = raw["assignment"] as? String ?? originalTask
            let toolsNeeded = raw["tools_needed"] as? [String]

            // Validate tools against parent's available tools
            let validatedTools: [String]?
            if let tools = toolsNeeded {
                let valid = tools.filter { parentToolNames.contains($0) }
                validatedTools = valid.isEmpty ? nil : valid
            } else {
                validatedTools = nil
            }

            let agentPrompt = buildAgentPrompt(
                role: role,
                assignment: assignment,
                agentIndex: index,
                totalAgents: rawSubtasks.count,
                originalTask: originalTask
            )

            return FastModeSubtask(
                index: index,
                role: role,
                prompt: agentPrompt,
                toolAllowlist: validatedTools
            )
        }
    }

    /// Fallback when LLM decomposition fails: create generic role-based subtasks.
    private func fallbackSubtasks(originalTask: String, teamSize: Int) -> [FastModeSubtask] {
        let roles: [(String, String)] = [
            ("Lead Implementer", "You are the lead implementer. Focus on the core logic and main implementation of the task."),
            ("Support Engineer", "You are the support engineer. Handle secondary files, configuration, and integration work."),
            ("Quality Assurance", "You are QA. Write tests, verify correctness, and check edge cases."),
            ("Documentation", "You handle documentation. Write README updates, code comments, and usage examples."),
            ("Code Reviewer", "You are the code reviewer. Review the shared workspace for bugs, style issues, and improvements.")
        ]

        return (0..<min(teamSize, roles.count)).map { index in
            let (role, roleDesc) = roles[index]
            let prompt = buildAgentPrompt(
                role: role,
                assignment: "\(roleDesc)\n\nOriginal task:\n\(originalTask)",
                agentIndex: index,
                totalAgents: teamSize,
                originalTask: originalTask
            )
            return FastModeSubtask(
                index: index,
                role: role,
                prompt: prompt,
                toolAllowlist: nil // Use full write allowlist
            )
        }
    }

    /// Build the full prompt a sub-agent receives, including role context,
    /// scratchpad instructions, and coordination guidance.
    private func buildAgentPrompt(
        role: String,
        assignment: String,
        agentIndex: Int,
        totalAgents: Int,
        originalTask: String
    ) -> String {
        """
        You are Agent \(agentIndex + 1) of \(totalAgents) in a fast-mode parallel team.
        Your role: \(role)

        ## Your Assignment
        \(assignment)

        ## Team Context
        Original task: \(originalTask)

        ## Coordination
        A shared scratchpad file exists at \(Self.scratchpadPath).
        - READ it at the start to see what other agents are working on.
        - APPEND your progress and key decisions to it so other agents can coordinate.
        - Format your entries as: "[Agent \(agentIndex + 1) - \(role)] <your note>"
        - Do NOT overwrite the file — only append.

        ## Guidelines
        - Focus on YOUR assigned subtask. Do not duplicate other agents' work.
        - If you need something from another agent's work, check the scratchpad or shared files.
        - Be efficient — you have a limited turn budget.
        - Write clean, production-quality code.
        - When done, append a summary of what you completed to the scratchpad.
        """
    }

    // MARK: - Sub-Agent Execution

    /// Spawn all sub-agents in parallel using TaskGroup.
    private func runSubAgentsInParallel(
        subtasks: [FastModeSubtask],
        maxTurns: Int,
        parentToolCallID: String,
        parentConversationID: String?,
        parentMessageID: String?
    ) async -> [FastModeAgentResult] {
        var results: [FastModeAgentResult] = []

        await withTaskGroup(of: FastModeAgentResult.self) { group in
            for subtask in subtasks {
                group.addTask { [self] in
                    let start = Date()
                    do {
                        let answer = try await self.runSingleAgent(
                            subtask: subtask,
                            maxTurns: maxTurns,
                            parentToolCallID: parentToolCallID,
                            parentConversationID: parentConversationID,
                            parentMessageID: parentMessageID
                        )
                        let duration = Date().timeIntervalSince(start)
                        return FastModeAgentResult(
                            subtask: subtask,
                            answer: answer,
                            durationSeconds: duration,
                            error: nil
                        )
                    } catch {
                        let duration = Date().timeIntervalSince(start)
                        BiscuitsLog.assistant.error("FastMode agent \(subtask.index) (\(subtask.role)) failed: \(error.localizedDescription)")
                        return FastModeAgentResult(
                            subtask: subtask,
                            answer: "",
                            durationSeconds: duration,
                            error: error.localizedDescription
                        )
                    }
                }
            }

            for await result in group {
                results.append(result)
            }
        }

        // Sort by subtask index for deterministic ordering
        return results.sorted { $0.subtask.index < $1.subtask.index }
    }

    /// Run a single sub-agent for one subtask. Uses the same infrastructure as
    /// SubAgentRunner but with a write-capable allowlist.
    private func runSingleAgent(
        subtask: FastModeSubtask,
        maxTurns: Int,
        parentToolCallID: String,
        parentConversationID: String?,
        parentMessageID: String?
    ) async throws -> String {
        // ── Resolve allowlist ────────────────────────────────────────────
        let parentToolNames = Set(parentRouter.allToolNames())
        let resolved: Set<String>
        if let requested = subtask.toolAllowlist, !requested.isEmpty {
            let valid = Set(requested).intersection(parentToolNames)
            resolved = valid.isEmpty
                ? Self.defaultWriteAllowlist.intersection(parentToolNames)
                : valid
        } else {
            resolved = Self.defaultWriteAllowlist.intersection(parentToolNames)
        }

        // ── Build the restricted sub-router ──────────────────────────────
        let subRouter = AssistantToolRouter(settingsStore: settingsStore)
        subRouter.permissionMatrix = permissionMatrix
        let provider = SubAgentToolProvider(parent: parentRouter, allowlist: resolved)
        subRouter.register(provider)

        // ── Build fresh, isolated AssistantService ───────────────────────
        let svc = AssistantService(
            settingsStore: settingsStore,
            toolRouter: subRouter,
            session: session,
            oauthManager: oauthManager
        )
        svc.apiGateway = apiGateway
        svc.eventStore = eventStore
        svc.costGovernor = costGovernor

        // Sub-agent gets half the parent's token budget
        let subBudget = TaskTokenBudget()
        for (complexity, limit) in TaskTokenBudget.defaultTaskLimits {
            subBudget.taskLimits[complexity] = limit > 0 ? max(1, limit / 2) : 0
        }
        svc.taskTokenBudget = subBudget
        svc.eventTag = AgentEventTag(
            parentToolCallID: parentToolCallID,
            parentConversationID: parentConversationID,
            parentMessageID: parentMessageID,
            slotID: "fast_\(subtask.index)",
            slotLabel: subtask.role
        )
        svc.maxLoopsPerSend = max(1, min(maxTurns, Self.maxTurnsPerAgent))
        svc.forceComplexClassification = true
        svc.maxTokensPerConversation = Self.perAgentTokenCap

        // ── Run the sub-agent ────────────────────────────────────────────
        var localConversation = Conversation(messages: [])
        do {
            try await svc.send(userText: subtask.prompt, conversation: &localConversation)
        } catch {
            throw FastModeError.decompositionFailed("Sub-agent \(subtask.role) failed: \(error.localizedDescription)")
        }

        // Extract the final assistant text
        let answer = localConversation.messages
            .reversed()
            .first(where: { $0.role == .assistant && !$0.text.trimmedBiscuitsValue.isEmpty })?
            .text
            ?? "(Agent \(subtask.role) produced no text reply)"
        return answer
    }

    // MARK: - Scratchpad Management

    /// Initialize the shared scratchpad file in the VM.
    private func initializeScratchpad(task: String, subtasks: [FastModeSubtask]) async {
        guard let bridge = linuxBridge else { return }

        let header = """
        # Fast Mode Scratchpad
        ## Task: \(task.prefix(200))
        ## Team: \(subtasks.map(\.role).joined(separator: ", "))
        ## Started: \(ISO8601DateFormatter().string(from: Date()))
        ---

        """
        _ = await bridge.exec("mkdir -p /root/.fast_mode", timeout: 5)
        _ = await bridge.exec(
            "cat > '\(Self.scratchpadPath)' << 'BISCUITS_EOF'\n\(header)\nBISCUITS_EOF",
            timeout: 5
        )
    }

    /// Read the current scratchpad contents.
    private func readScratchpad() async -> [String] {
        guard let bridge = linuxBridge else { return [] }
        let result = await bridge.exec("cat '\(Self.scratchpadPath)' 2>/dev/null || echo ''", timeout: 5)
        let output = result.stdout
        guard !output.isEmpty else { return [] }
        return output.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    /// Clean up the scratchpad directory after the run.
    private func cleanupScratchpad() async {
        guard let bridge = linuxBridge else { return }
        _ = await bridge.exec("rm -rf /root/.fast_mode", timeout: 5)
    }

    // MARK: - Merge Step

    /// Synthesize all sub-agent outputs into a single coherent response.
    private func mergeResults(
        task: String,
        results: [FastModeAgentResult],
        scratchpadLines: [String]
    ) async -> String {
        let settings = settingsStore.settings
        guard settings.isModelConfigured else {
            return buildFallbackMerge(results: results)
        }

        let credential = settings.apiKey.trimmedBiscuitsValue
        guard !credential.isEmpty || settings.modelProvider.isLocal else {
            return buildFallbackMerge(results: results)
        }

        // Build merge prompt with all agent outputs
        var agentOutputs = ""
        for result in results {
            let status = result.didSucceed ? "COMPLETED" : "FAILED"
            agentOutputs += """

            ### Agent \(result.subtask.index + 1) — \(result.subtask.role) [\(status)]
            \(result.didSucceed ? result.answer : "Error: \(result.error ?? "unknown")")

            """
        }

        let scratchpadSection = scratchpadLines.isEmpty
            ? "(empty)"
            : scratchpadLines.joined(separator: "\n")

        let systemPrompt = """
        You are synthesizing the outputs of a parallel agent team. Each agent worked on \
        a different aspect of the same task simultaneously.

        Your job:
        1. Combine their outputs into ONE coherent, well-structured response.
        2. Resolve any conflicts or overlaps between agents.
        3. Present the merged result as if a single expert completed the entire task.
        4. Note any parts that failed or were incomplete.
        5. Do NOT repeat yourself — deduplicate information from different agents.
        """

        let userPrompt = """
        ## Original Task
        \(task)

        ## Agent Outputs
        \(agentOutputs)

        ## Team Scratchpad
        \(scratchpadSection)

        Synthesize all of the above into a single coherent response.
        """

        let messages: [[String: Any]] = [
            ["role": "user", "content": userPrompt]
        ]

        do {
            var request: URLRequest
            let body: [String: Any]

            if settings.modelProvider.usesAnthropicAPI {
                let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !base.isEmpty, let url = URL(string: "\(base)/v1/messages") else {
                    return buildFallbackMerge(results: results)
                }
                request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(credential, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                body = [
                    "model": settings.resolvedModelName,
                    "max_tokens": 4096,
                    "system": systemPrompt,
                    "messages": messages
                ]
            } else {
                let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !base.isEmpty, let url = URL(string: "\(base)/v1/chat/completions") else {
                    return buildFallbackMerge(results: results)
                }
                request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
                body = [
                    "model": settings.resolvedModelName,
                    settings.openAIChatTokenParameterName: 4096,
                    "messages": [["role": "system", "content": systemPrompt]] + messages
                ]
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return buildFallbackMerge(results: results)
            }

            return try extractLLMText(data, settings: settings)
        } catch {
            BiscuitsLog.assistant.error("FastMode merge LLM call failed: \(error.localizedDescription)")
            return buildFallbackMerge(results: results)
        }
    }

    /// Fallback merge when the LLM merge call fails: concatenate agent outputs.
    private func buildFallbackMerge(results: [FastModeAgentResult]) -> String {
        var output = "## Fast Mode Results\n\n"
        for result in results {
            let status = result.didSucceed ? "Done" : "Failed"
            output += "### \(result.subtask.role) [\(status)]\n"
            if result.didSucceed {
                output += result.answer + "\n\n"
            } else {
                output += "Error: \(result.error ?? "unknown")\n\n"
            }
        }
        return output
    }

    // MARK: - LLM Text Extraction

    private func extractLLMText(_ data: Data, settings: BiscuitsSettings) throws -> String {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if settings.modelProvider.usesAnthropicAPI {
            if let content = json?["content"] as? [[String: Any]],
               let text = content.first?["text"] as? String { return text }
        } else {
            if let choices = json?["choices"] as? [[String: Any]],
               let message = choices.first?["message"] as? [String: Any],
               let text = message["content"] as? String { return text }
        }
        return ""
    }
}
