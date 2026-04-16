import Foundation

// MARK: - Task Planner
// Decomposes complex user requests into ExecutionPlans via LLM analysis.
// Determines whether a request needs planning or can go directly to a tool.

final class TaskPlanner {
    private let settingsStore: BiscuitsSettingsStore
    private let permissionMatrix: PermissionMatrix?
    private let availableTools: () -> [ToolSummary]
    /// Optional self-repair layer. When set, malformed plan JSON from weak local
    /// models is sent back to the LLM with the validation errors so it can fix
    /// itself before we return an empty plan.
    var repairService: StructuredOutputRepair?

    init(settingsStore: BiscuitsSettingsStore, permissionMatrix: PermissionMatrix? = nil,
         availableTools: @escaping () -> [ToolSummary]) {
        self.settingsStore = settingsStore
        self.permissionMatrix = permissionMatrix
        self.availableTools = availableTools
    }

    // MARK: - Plan Generation

    /// Analyze a user message and produce an execution plan if multi-step.
    /// Returns nil if the request is single-step (should go directly to the LLM).
    func planIfNeeded(message: String) async -> ExecutionPlan? {
        // Quick heuristics: skip planning for simple messages
        if isSimpleRequest(message) { return nil }

        do {
            return try await generatePlan(for: message)
        } catch {
            BiscuitsLog.assistant.error("Task planning failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Force plan generation regardless of complexity heuristics.
    func generatePlan(for message: String) async throws -> ExecutionPlan {
        let settings = await MainActor.run { settingsStore.settings }
        guard settings.isModelConfigured else {
            return ExecutionPlan(goal: message, steps: [])
        }

        let credential = settings.apiKey.trimmedBiscuitsValue
        // Local providers (Ollama, LM Studio) require no API key — allow empty credential for them
        guard !credential.isEmpty || settings.modelProvider.isLocal else {
            return ExecutionPlan(goal: message, steps: [])
        }

        let tools = availableTools()
        let toolList = tools.map { "- \($0.name): \($0.description)" }.joined(separator: "\n")

        let systemPrompt = """
        You are a task decomposition engine. Given a user request and available tools, \
        break the request into discrete execution steps.

        Available tools:
        \(toolList)

        Return ONLY valid JSON with this schema:
        {
          "goal": "one-line summary of what the user wants",
          "steps": [
            {
              "id": "step-1",
              "action": "tool_name",
              "description": "what this step does",
              "depends_on": [],
              "parallel_group": "A" or null,
              "confirmation_gate": false,
              "gate_message": null
            }
          ]
        }

        Rules:
        - Each step maps to exactly one tool invocation
        - Use depends_on to express ordering (step IDs that must complete first)
        - Steps with the same parallel_group and no cross-dependencies run concurrently
        - Add confirmation_gate: true for steps that send messages, make purchases, delete data, or modify external systems
        - Keep plans minimal: don't add unnecessary steps
        - If the request is a single tool call, return just one step
        """

        let messages: [[String: Any]] = [
            ["role": "user", "content": message]
        ]

        var request: URLRequest
        let body: [String: Any]

        if settings.modelProvider.usesAnthropicAPI {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty, let url = URL(string: "\(base)/v1/messages") else {
                throw AssistantServiceError.apiError("No API endpoint configured. Go to Settings and set your provider.")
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
                throw AssistantServiceError.apiError("No API endpoint configured. Go to Settings and set your provider.")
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
            return ExecutionPlan(goal: message, steps: [])
        }

        let responseText = try extractLLMText(data, settings: settings)
        return await parsePlan(responseText, originalMessage: message)
    }

    // MARK: - Complexity Heuristics

    /// Quick check if a request is simple enough to skip planning.
    private func isSimpleRequest(_ message: String) -> Bool {
        let lower = message.lowercased()
        let wordCount = message.split(separator: " ").count

        // Very short messages are usually simple
        if wordCount <= 8 { return true }

        // Explicit multi-step markers
        let multiStepMarkers = ["then", "after that", "and also", "first", "next", "finally",
                                 "step 1", "step 2", "1.", "2.", "3."]
        if multiStepMarkers.contains(where: { lower.contains($0) }) { return false }

        // Requests involving multiple services/tools
        let serviceKeywords = ["email", "send", "schedule", "book", "order", "search", "write",
                                "create", "analyze", "translate", "summarize", "generate"]
        let matchCount = serviceKeywords.filter { lower.contains($0) }.count
        if matchCount >= 2 { return false }

        return true
    }

    // MARK: - Response Parsing

    @MainActor
    private func parsePlan(_ text: String, originalMessage: String) async -> ExecutionPlan {
        // Closure used by both fast-path and repair-path validation. Returns a
        // list of human-readable error strings (empty when the plan is valid).
        let validate: ([String: Any]) -> [String] = { dict in
            var errs: [String] = []
            if !(dict["goal"] is String) {
                errs.append("Missing or invalid 'goal' (expected string).")
            }
            guard let steps = dict["steps"] as? [Any] else {
                errs.append("Missing or invalid 'steps' (expected array).")
                return errs
            }
            for (i, step) in steps.enumerated() {
                guard let s = step as? [String: Any] else {
                    errs.append("Step \(i) is not an object.")
                    continue
                }
                if !(s["action"] is String) {
                    errs.append("Step \(i) missing 'action' string.")
                }
            }
            return errs
        }

        // Try to parse the response. If it fails to parse OR fails validation,
        // route through the repair service so a weak local model gets a second
        // chance to emit a usable plan.
        var json: [String: Any]?
        if let repair = repairService {
            json = await repair.repairFreeformJSON(
                rawText: text,
                schemaDescription: """
                {
                  "goal": "string",
                  "steps": [
                    {
                      "id": "string",
                      "action": "string (tool name)",
                      "description": "string",
                      "depends_on": ["string"],
                      "parallel_group": "string or null",
                      "confirmation_gate": false,
                      "gate_message": "string or null"
                    }
                  ]
                }
                """,
                validate: validate,
                context: "task_planner"
            )
        } else {
            // Lenient brace-balance scan as legacy fallback.
            var jsonString = text
            if let start = text.range(of: "{"), let end = text.range(of: "}", options: .backwards) {
                jsonString = String(text[start.lowerBound...end.upperBound])
            }
            if let data = jsonString.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               validate(dict).isEmpty {
                json = dict
            }
        }

        guard let json else {
            return ExecutionPlan(goal: originalMessage, steps: [])
        }

        let goal = json["goal"] as? String ?? originalMessage
        let rawSteps = json["steps"] as? [[String: Any]] ?? []

        let steps = rawSteps.map { raw -> PlanStep in
            let action = raw["action"] as? String ?? "unknown"
            let description = raw["description"] as? String ?? ""
            let dependsOn = raw["depends_on"] as? [String] ?? []
            let parallelGroup = raw["parallel_group"] as? String
            var confirmationGate = raw["confirmation_gate"] as? Bool ?? false
            let gateMessage = raw["gate_message"] as? String

            // Auto-insert confirmation gates based on permission matrix
            if let matrix = permissionMatrix, matrix.requiresConfirmation(for: action) {
                confirmationGate = true
            }

            return PlanStep(
                action: action,
                description: description,
                dependsOn: dependsOn,
                parallelGroup: parallelGroup,
                confirmationGate: confirmationGate,
                gateMessage: gateMessage
            )
        }

        return ExecutionPlan(goal: goal, steps: steps)
    }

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
        return "{}"
    }
}

// MARK: - Tool Summary

/// Lightweight tool description used for planning context.
struct ToolSummary {
    let name: String
    let description: String
    let isReadOnly: Bool
}
