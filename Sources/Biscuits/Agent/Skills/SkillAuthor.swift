import Foundation

// MARK: - Skill Author
// LLM-powered skill generation and mutation. Produces SKILL.md files
// with frontmatter, instructions, and test cases.

final class SkillAuthor {
    private let settingsStore: BiscuitsSettingsStore
    private let store: SkillStore

    init(settingsStore: BiscuitsSettingsStore, store: SkillStore) {
        self.settingsStore = settingsStore
        self.store = store
    }

    // MARK: - Author New Skill

    func authorSkill(for gap: SkillGap) async throws -> (SkillManifest, String) {
        let systemPrompt = """
        You are a skill authoring engine. Given a capability gap description, generate a SKILL.md file \
        that teaches an AI assistant how to handle this type of request.

        Return ONLY valid JSON:
        {
          "name": "kebab-case-skill-name",
          "description": "Pushy description with specific contexts and keywords for reliable trigger activation",
          "keywords": ["keyword1", "keyword2"],
          "body": "Full SKILL.md content in markdown. Use imperative form. Include examples. Explain the why."
        }

        Writing principles:
        1. Explain the WHY, not rigid rules — enable generalization
        2. Keep it lean — under 500 lines
        3. Use imperative form — direct instructions
        4. Include 2-3 input/output examples
        5. Generalize — optimize for many different prompts, not specific test cases
        """

        let userPrompt = """
        Gap type: \(gap.type.rawValue)
        Tool: \(gap.toolName ?? "none")
        Description: \(gap.description)
        Evidence: \(gap.evidence.joined(separator: "; "))
        """

        let response = try await callLLM(system: systemPrompt, user: userPrompt)
        return parseAuthoredSkill(response, gap: gap)
    }

    // MARK: - Generate Test Cases

    func generateTestCases(for manifest: SkillManifest, body: String) async throws -> [SkillTestCase] {
        let systemPrompt = """
        Generate 3-5 realistic test cases for this AI skill. Each test should be something a real user would say.
        Include diverse scenarios and edge cases.

        Return ONLY valid JSON:
        {
          "evals": [
            {
              "id": 1,
              "prompt": "realistic user request",
              "expected_output": "description of what success looks like",
              "assertions": [
                {"text": "assertion to check", "type": "containsText|structuralMatch|countMatch|noError"}
              ]
            }
          ]
        }
        """

        let userPrompt = "Skill: \(manifest.name)\nDescription: \(manifest.description)\n\nSKILL.md:\n\(body.prefix(2000))"
        let response = try await callLLM(system: systemPrompt, user: userPrompt)
        return parseTestCases(response)
    }

    // MARK: - Mutate Skill

    func mutate(manifest: SkillManifest, body: String, strategy: MutationStrategy, feedback: String) async throws -> (SkillManifest, String) {
        let systemPrompt = """
        You are improving an existing AI skill. Apply the following mutation strategy: \(strategy.description).

        Feedback from testing: \(feedback)

        Return ONLY valid JSON:
        {
          "name": "\(manifest.name)",
          "description": "Updated description (make pushier if needed)",
          "keywords": ["updated", "keywords"],
          "body": "Updated SKILL.md content"
        }
        """

        let userPrompt = "Current SKILL.md:\n\(body)"
        let response = try await callLLM(system: systemPrompt, user: userPrompt)

        let (parsedManifest, newBody) = parseAuthoredSkill(response, gap: nil)
        // BUG FIX: Previously this recreated SkillManifest via `init`, which
        // assigned a fresh UUID `id` (the comment claimed to preserve the ID
        // but didn't). That orphaned the existing skill folder on every
        // evolution iteration and broke lineage tracking in `SkillEngine`.
        // Now: clone the original manifest (preserving id, createdAt, lineage)
        // and overlay only the LLM-mutated content fields.
        var preserved = manifest
        preserved.name = manifest.name
        preserved.description = parsedManifest.description
        preserved.triggerDescription = parsedManifest.triggerDescription
        preserved.keywords = parsedManifest.keywords
        preserved.updatedAt = Date()
        return (preserved, newBody)
    }

    // MARK: - Optimize Trigger Description

    func optimizeTriggerDescription(manifest: SkillManifest, evalResults: [SkillTestResult]) async throws -> String {
        let passedTests = evalResults.filter { $0.passRate > 0.8 }.count
        let failedTests = evalResults.filter { $0.passRate < 0.5 }.count

        let systemPrompt = """
        Optimize this skill's trigger description for better router matching.
        The description should be "pushy" — include specific contexts, keywords, and example phrases \
        so the router reliably activates this skill.

        Current description: \(manifest.triggerDescription)
        Tests passed: \(passedTests)/\(evalResults.count)
        Tests failed: \(failedTests)/\(evalResults.count)

        Return ONLY the new description text, nothing else.
        """

        return try await callLLM(system: systemPrompt, user: "Optimize the trigger description.")
    }

    // MARK: - LLM Call

    func callLLM(system: String, user: String) async throws -> String {
        let settings = await MainActor.run { settingsStore.settings }
        guard settings.isModelConfigured else { throw AssistantServiceError.noModelConfigured }
        let credential = settings.apiKey.trimmedBiscuitsValue
        // Local providers (Ollama, LM Studio) need no API key
        guard !credential.isEmpty || settings.modelProvider.isLocal else { throw AssistantServiceError.noModelConfigured }

        let messages: [[String: Any]] = [["role": "user", "content": user]]
        var request: URLRequest
        let body: [String: Any]

        if settings.modelProvider.usesAnthropicAPI {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty, let url = URL(string: "\(base)/v1/messages") else {
                throw AssistantServiceError.apiError("No API endpoint configured.")
            }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(credential, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = ["model": settings.resolvedModelName, "max_tokens": 4096, "system": system, "messages": messages]
        } else {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty, let url = URL(string: "\(base)/v1/chat/completions") else {
                throw AssistantServiceError.apiError("No API endpoint configured.")
            }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            body = ["model": settings.resolvedModelName, settings.openAIChatTokenParameterName: 4096,
                    "messages": [["role": "system", "content": system]] + messages]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        // SSRF: settings-derived host (LLM provider URL). See audit table in
        // SSRFGuardedFetcher.swift.
        let (data, resp) = try await URLSession.shared.data(for: request)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AssistantServiceError.apiError("Skill author LLM call failed")
        }

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if settings.modelProvider.usesAnthropicAPI {
            if let c = json?["content"] as? [[String: Any]], let t = c.first?["text"] as? String { return t }
        } else {
            if let c = json?["choices"] as? [[String: Any]], let m = c.first?["message"] as? [String: Any],
               let t = m["content"] as? String { return t }
        }
        return "{}"
    }

    // MARK: - Parsing

    private func parseAuthoredSkill(_ text: String, gap: SkillGap?) -> (SkillManifest, String) {
        let json = extractJSON(from: text)

        let name = json["name"] as? String ?? gap?.toolName ?? "new-skill"
        let description = json["description"] as? String ?? gap?.description ?? "Auto-generated skill"
        let keywords = json["keywords"] as? [String] ?? []
        let body = json["body"] as? String ?? "# \(name)\n\nNo instructions generated."

        let manifest = SkillManifest(name: name, description: description, triggerDescription: description, keywords: keywords)
        return (manifest, body)
    }

    private func parseTestCases(_ text: String) -> [SkillTestCase] {
        let json = extractJSON(from: text)
        guard let evals = json["evals"] as? [[String: Any]] else { return [] }

        return evals.compactMap { raw -> SkillTestCase? in
            guard let id = raw["id"] as? Int,
                  let prompt = raw["prompt"] as? String,
                  let expected = raw["expected_output"] as? String else { return nil }

            let rawAssertions = raw["assertions"] as? [[String: String]] ?? []
            let assertions = rawAssertions.compactMap { a -> SkillAssertion? in
                guard let text = a["text"], let typeStr = a["type"],
                      let type = AssertionType(rawValue: typeStr) else { return nil }
                return SkillAssertion(text: text, type: type)
            }

            return SkillTestCase(id: id, prompt: prompt, expectedOutput: expected, assertions: assertions)
        }
    }

    private func extractJSON(from text: String) -> [String: Any] {
        BiscuitsGuard.safeJSONExtract(from: text)
    }
}
