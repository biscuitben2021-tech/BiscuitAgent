import Foundation

// MARK: - Skill Reflector
//
// Phase 2 of the Self-Learning Loop. When triggers fire, runs a structured
// reflection step that extracts the reusable procedure from the task execution
// trace. This is the "Document" step from Hermes (Nous Research).
//
// Deduplication: queries MemoryVectorStore with the task description. If
// similarity > 0.85 to an existing skill's trigger description, skips
// authoring (or creates a derived variant if the context differs meaningfully).

// MARK: - Candidate Skill

struct CandidateSkill {
    let manifest: SkillManifest
    let body: String
    let triggerDescription: String
    let testCases: [SkillTestCase]
    let sourceSignals: [TriggerSignal]
    let parentSkillID: UUID?
    let lineageType: SkillLineage
}

// MARK: - Reflector

@MainActor
final class SkillReflector {
    private let skillAuthor: SkillAuthor
    private let skillStore: SkillStore
    private let vectorStore: MemoryVectorStore?
    private let settings: BiscuitsSettingsStore

    init(skillAuthor: SkillAuthor, skillStore: SkillStore, vectorStore: MemoryVectorStore?,
         settings: BiscuitsSettingsStore) {
        self.skillAuthor = skillAuthor
        self.skillStore = skillStore
        self.vectorStore = vectorStore
        self.settings = settings
    }

    // MARK: - Public API

    /// Given a learning decision, reflect on the task and produce a candidate skill.
    /// Returns nil if reflection determines the workflow isn't generalizable.
    func reflect(
        decision: SelfLearningDecision,
        conversationContext: String
    ) async -> CandidateSkill? {
        // Check skill cap
        let currentCount = await skillStore.loadAll().count
        guard currentCount < settings.settings.selfLearningMaxSkills else {
            BiscuitsLog.learning.info("Skill cap reached (\(currentCount)/\(self.settings.settings.selfLearningMaxSkills)), skipping reflection")
            return nil
        }

        // Deduplication: check if a very similar skill already exists
        if let vectorStore {
            let taskDescription = decision.userPrompt
            let results = vectorStore.search(query: taskDescription, topK: 3, sourceType: "skill")
            if let topMatch = results.first, topMatch.similarity > 0.85 {
                BiscuitsLog.learning.info("Skill dedup: existing skill '\(topMatch.sourceID)' has similarity \(String(format: "%.2f", topMatch.similarity)), skipping")
                return nil
            }
        }

        // Build the reflection prompt
        let traceDescription = buildTraceDescription(decision.toolSequence)
        let signalNames = decision.signals.map(\.rawValue).joined(separator: ", ")

        // Check for existing similar skills to include context
        let existingSkillContext = await buildExistingSkillContext(for: decision.userPrompt)

        let systemPrompt = """
        You just completed a task. Analyze the execution trace below and determine \
        if a reusable skill can be extracted.

        EXECUTION TRACE:
        \(traceDescription)

        TRIGGER SIGNALS: \(signalNames)

        \(existingSkillContext)

        Respond with ONLY valid JSON:
        {
          "is_generalizable": true,
          "skill_name": "kebab-case-name",
          "description": "One line, max 60 chars",
          "trigger_description": "When to use this skill - be specific",
          "procedure": "Step-by-step markdown instructions",
          "pitfalls": "Known failure modes from this execution",
          "verification": "How to confirm the skill worked",
          "test_cases": [
            {"prompt": "realistic test prompt", "expected_contains": "expected substring"},
            {"prompt": "another test prompt", "expected_contains": "expected substring"},
            {"prompt": "edge case prompt", "expected_contains": "expected substring"}
          ]
        }

        If the workflow is too specific to generalize, respond with:
        {"is_generalizable": false, "reason": "explanation"}
        """

        let userPrompt = """
        User's original request: \(decision.userPrompt)

        Task outcome: \(decision.taskOutcome.rawValue)
        \(decision.errorRecoveryPath.map { "Recovery path: \($0.joined(separator: " -> "))" } ?? "")

        Conversation excerpt:
        \(conversationContext.prefix(3000))
        """

        do {
            let response = try await skillAuthor.callLLM(system: systemPrompt, user: userPrompt)
            return parseReflectionResponse(response, decision: decision)
        } catch {
            BiscuitsLog.learning.error("Skill reflection LLM call failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Revise a candidate skill based on validator feedback (max 2 revision rounds).
    func revise(_ candidate: CandidateSkill, feedback: String) async -> CandidateSkill? {
        let systemPrompt = """
        A candidate skill was reviewed and needs revision. Apply the feedback below \
        to improve it. Return the same JSON format as the original reflection.

        FEEDBACK:
        \(feedback)

        ORIGINAL SKILL:
        Name: \(candidate.manifest.name)
        Description: \(candidate.manifest.description)
        Body: \(candidate.body.prefix(2000))

        Respond with ONLY valid JSON:
        {
          "is_generalizable": true,
          "skill_name": "\(candidate.manifest.name)",
          "description": "Updated description",
          "trigger_description": "Updated trigger",
          "procedure": "Updated procedure",
          "pitfalls": "Updated pitfalls",
          "verification": "Updated verification",
          "test_cases": [
            {"prompt": "...", "expected_contains": "..."},
            {"prompt": "...", "expected_contains": "..."}
          ]
        }
        """

        do {
            let response = try await skillAuthor.callLLM(system: systemPrompt, user: "Revise the skill.")
            let decision = SelfLearningDecision(
                signals: candidate.sourceSignals,
                toolSequence: [],
                userPrompt: candidate.triggerDescription,
                taskOutcome: .success,
                errorRecoveryPath: nil
            )
            return parseReflectionResponse(response, decision: decision)
        } catch {
            BiscuitsLog.learning.error("Skill revision LLM call failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Private

    private func buildTraceDescription(_ toolCalls: [ToolCallRecord]) -> String {
        var lines: [String] = []
        for (i, call) in toolCalls.prefix(20).enumerated() {
            let status = call.isError ? "ERROR" : "OK"
            let argsStr = call.arguments.map { "\($0.key)=\($0.value.prefix(50))" }.joined(separator: ", ")
            let outputPreview = call.output.prefix(100).replacingOccurrences(of: "\n", with: " ")
            lines.append("\(i+1). \(call.toolName)(\(argsStr)) -> [\(status)] \(outputPreview)")
        }
        return lines.joined(separator: "\n")
    }

    private func buildExistingSkillContext(for query: String) async -> String {
        guard let vectorStore else { return "" }
        let results = vectorStore.search(query: query, topK: 3, sourceType: "skill")
        guard !results.isEmpty else { return "" }

        var lines = ["EXISTING SIMILAR SKILLS:"]
        for result in results {
            if let manifest = await skillStore.loadManifest(skillID: result.sourceID) {
                lines.append("- \(manifest.name): \(manifest.description) (similarity: \(String(format: "%.2f", result.similarity)))")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func parseReflectionResponse(_ text: String, decision: SelfLearningDecision) -> CandidateSkill? {
        let json = extractJSON(from: text)

        guard let isGeneralizable = json["is_generalizable"] as? Bool, isGeneralizable else {
            let reason = json["reason"] as? String ?? "not generalizable"
            BiscuitsLog.learning.info("Skill reflection: not generalizable - \(reason)")
            return nil
        }

        let name = json["skill_name"] as? String ?? "unnamed-skill"
        let description = json["description"] as? String ?? "Auto-discovered skill"
        let triggerDescription = json["trigger_description"] as? String ?? description
        let procedure = json["procedure"] as? String ?? ""
        let pitfalls = json["pitfalls"] as? String ?? ""
        let verification = json["verification"] as? String ?? ""

        // Build SKILL.md body
        let body = """
        # \(name)

        ## When to Use
        \(triggerDescription)

        ## Procedure
        \(procedure)

        ## Pitfalls
        \(pitfalls)

        ## Verification
        \(verification)
        """

        let manifest = SkillManifest(
            name: name,
            description: description,
            triggerDescription: triggerDescription,
            keywords: extractKeywords(from: description + " " + triggerDescription),
            lineageType: .captured
        )

        // Parse test cases
        let testCases = parseTestCases(json["test_cases"])

        return CandidateSkill(
            manifest: manifest,
            body: body,
            triggerDescription: triggerDescription,
            testCases: testCases,
            sourceSignals: decision.signals,
            parentSkillID: nil,
            lineageType: .captured
        )
    }

    private func parseTestCases(_ raw: Any?) -> [SkillTestCase] {
        guard let cases = raw as? [[String: Any]] else { return [] }
        return cases.enumerated().compactMap { index, item -> SkillTestCase? in
            guard let prompt = item["prompt"] as? String,
                  let expected = item["expected_contains"] as? String else { return nil }
            return SkillTestCase(
                id: index + 1,
                prompt: prompt,
                expectedOutput: expected,
                assertions: [
                    SkillAssertion(text: expected, type: .containsText),
                    SkillAssertion(text: "no error", type: .noError)
                ]
            )
        }
    }

    private func extractKeywords(from text: String) -> [String] {
        let stopWords: Set<String> = ["the", "a", "an", "is", "are", "was", "were", "be", "been",
                                       "to", "of", "in", "for", "on", "with", "at", "by", "from",
                                       "and", "or", "but", "not", "this", "that", "it", "as"]
        return text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !stopWords.contains($0) }
            .unique()
            .prefix(10)
            .map { $0 }
    }

    private func extractJSON(from text: String) -> [String: Any] {
        var jsonString = text
        if let start = text.range(of: "{"), let end = text.range(of: "}", options: .backwards) {
            jsonString = String(text[start.lowerBound...end.upperBound])
        }
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }
}

// MARK: - Array Extension

private extension Array where Element: Hashable {
    func unique() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
