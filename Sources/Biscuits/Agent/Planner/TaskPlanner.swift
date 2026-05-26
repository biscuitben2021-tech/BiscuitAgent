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

    /// - Important: `permissionMatrix` is nominally optional for testability,
    ///   but production wiring MUST pass one. Without it, the planner cannot
    ///   set `confirmationGate = true` on confirm/restricted-tier steps at
    ///   plan-build time. `PlanExecutionEngine.executeStep` re-checks the
    ///   matrix at dispatch time as defense in depth, so a missing matrix
    ///   here is not a privilege-escalation hole — but it does mean every
    ///   confirm-tier tool prompts the user at execute-time instead of at
    ///   plan-approval-time, which is a worse UX.
    init(settingsStore: BiscuitsSettingsStore, permissionMatrix: PermissionMatrix? = nil,
         availableTools: @escaping () -> [ToolSummary]) {
        self.settingsStore = settingsStore
        self.permissionMatrix = permissionMatrix
        self.availableTools = availableTools
        if permissionMatrix == nil {
            BiscuitsLog.assistant.warning("TaskPlanner constructed without a PermissionMatrix — confirm-tier tools will only be gated at PlanExecutionEngine.executeStep dispatch time, not at plan-build time. Pass a matrix in production wiring.")
        }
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

        // SSRF: settings-derived host (LLM provider URL). See audit table in
        // SSRFGuardedFetcher.swift.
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
            let dict = BiscuitsGuard.safeJSONExtract(from: text)
            if !dict.isEmpty, validate(dict).isEmpty {
                json = dict
            }
        }

        guard let json else {
            return ExecutionPlan(goal: originalMessage, steps: [])
        }

        let goal = json["goal"] as? String ?? originalMessage
        let rawSteps = json["steps"] as? [[String: Any]] ?? []

        // BUG FIX: reject duplicate LLM-authored step IDs at parse time. A
        // duplicate would collapse in `completed: Set<String>`, double-fire
        // under `firstIndex(where:)`, and generally corrupt execution. If we
        // detect one, fall back to auto-generated IDs for ALL steps — but
        // then `dependsOn` references in the LLM-authored plan become
        // dangling. The least-bad outcome is to drop `dependsOn` too, since
        // any salvage attempt would silently change ordering. Caller will
        // see the empty-deps fallback in the trace.
        var seenIDs: Set<String> = []
        var hasDuplicateID = false
        for raw in rawSteps {
            if let s = (raw["id"] as? String)?.trimmedBiscuitsValue, !s.isEmpty {
                if !seenIDs.insert(s).inserted { hasDuplicateID = true; break }
            }
        }

        // BUG FIX (MED-11): build a known-tool name set so we can validate
        // each step's `action` against registered tools at plan-build time.
        // Previously, a hostile or hallucinated `action` would land in the
        // plan and only fail later at `router.execute(call)` with "Unknown
        // tool" — the plan still reported as "ran". Reject unknown actions
        // here so the planner returns an empty plan when the LLM
        // hallucinates tool names.
        let knownToolNames = Set(availableTools().map { $0.name })
        var droppedUnknown: [String] = []

        let steps = rawSteps.compactMap { raw -> PlanStep? in
            // Pass the LLM-authored ID through verbatim. The system prompt
            // asks the model to emit `"id": "step-1"`, `"step-2"`, etc., and
            // `depends_on` references those same IDs. If we drop `raw["id"]`
            // and let `PlanStep.init` generate a fresh UUID-suffixed ID, the
            // IDs in `completed` no longer match the strings in `dependsOn`
            // and `readySteps` can never advance past the first independent
            // step. Normalise whitespace but otherwise keep the ID as-is.
            // BUG FIX: when a duplicate ID was detected above, drop both the
            // LLM ID and the LLM-authored `depends_on` for safety.
            let rawID = (raw["id"] as? String)?.trimmedBiscuitsValue
            let id: String? = (hasDuplicateID || rawID?.isEmpty != false) ? nil : rawID

            let action = raw["action"] as? String ?? "unknown"
            // BUG FIX (MED-11): reject steps whose action is not a registered
            // tool. Empty `knownToolNames` (no tools wired) skips validation
            // so test harnesses without a tool catalogue still parse plans.
            if !knownToolNames.isEmpty, !knownToolNames.contains(action) {
                droppedUnknown.append(action)
                return nil
            }
            let description = raw["description"] as? String ?? ""
            let dependsOn: [String] = hasDuplicateID
                ? []
                : (raw["depends_on"] as? [String] ?? [])
            let parallelGroup = raw["parallel_group"] as? String
            var confirmationGate = raw["confirmation_gate"] as? Bool ?? false
            let gateMessage = raw["gate_message"] as? String

            // Auto-insert confirmation gates based on permission matrix
            if let matrix = permissionMatrix, matrix.requiresConfirmation(for: action) {
                confirmationGate = true
            }

            return PlanStep(
                id: id,
                action: action,
                description: description,
                dependsOn: dependsOn,
                parallelGroup: parallelGroup,
                confirmationGate: confirmationGate,
                gateMessage: gateMessage
            )
        }
        if !droppedUnknown.isEmpty {
            BiscuitsLog.assistant.warning("TaskPlanner: dropped \(droppedUnknown.count) step(s) with unknown actions: \(droppedUnknown.joined(separator: ", "), privacy: .public)")
        }

        let plan = ExecutionPlan(goal: goal, steps: steps)
        // BUG FIX: if the resulting plan is malformed (cycle / dangling dep),
        // log it and return an empty plan rather than handing a stallable
        // plan downstream. The executor would otherwise mark every step
        // failed with the same reason — empty plan keeps the caller path
        // identical to "planning skipped".
        if let problem = plan.validateGraph() {
            BiscuitsLog.assistant.error("TaskPlanner: rejecting malformed plan: \(problem)")
            return ExecutionPlan(goal: goal, steps: [])
        }
        return plan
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
