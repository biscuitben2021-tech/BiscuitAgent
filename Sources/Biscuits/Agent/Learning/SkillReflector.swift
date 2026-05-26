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

        // BUG FIX (HIGH-6): `SelfLearningCoordinator.redactDecisionForLLM`
        // only scrubs `userPrompt` when `conversationTouchedCredentials ==
        // true`. If the user pastes a credential into chat without invoking
        // a credentials_* tool ("my OpenAI key is sk-... can you remember
        // that?"), the raw prompt flows verbatim through this method into
        // the reflection LLM, and the resulting CandidateSkill body may
        // paraphrase the secret into a persisted SKILL.md replayed into
        // every future system prompt. Apply the same scrubber here
        // unconditionally — the trade-off is some over-redaction of innocent
        // prompts that mention "password", acceptable at SLL persistence.
        let scrubbedUserPrompt = Self.redactSensitive(
            decision.userPrompt,
            replacement: "[REDACTED — possible secret in user prompt]"
        )

        // Deduplication: check if a very similar skill already exists
        if let vectorStore {
            let results = vectorStore.search(query: scrubbedUserPrompt, topK: 3, sourceType: "skill")
            if let topMatch = results.first, topMatch.similarity > 0.85 {
                BiscuitsLog.learning.info("Skill dedup: existing skill '\(topMatch.sourceID)' has similarity \(String(format: "%.2f", topMatch.similarity)), skipping")
                return nil
            }
        }

        // Build the reflection prompt
        let traceDescription = buildTraceDescription(decision.toolSequence)
        let signalNames = decision.signals.map(\.rawValue).joined(separator: ", ")

        // Check for existing similar skills to include context
        let existingSkillContext = await buildExistingSkillContext(for: scrubbedUserPrompt)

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

        // BUG FIX (HIGH): `conversationContext` was interpolated verbatim into
        // the reflection LLM prompt without running the same `redactSensitive`
        // scrub applied to `userPrompt` above. A user who pastes a credential
        // into chat without invoking a credentials_* tool would have the secret
        // flow through `conversationContext` into the reflection LLM, which
        // paraphrases it into a persisted SKILL.md replayed into every future
        // system prompt. Apply the same unconditional scrub.
        let scrubbedConversationContext = Self.redactSensitive(
            String(conversationContext.prefix(3000)),
            replacement: "[REDACTED — possible secret in conversation context]"
        )

        let userPrompt = """
        User's original request: \(scrubbedUserPrompt)

        Task outcome: \(decision.taskOutcome.rawValue)
        \(decision.errorRecoveryPath.map { "Recovery path: \($0.joined(separator: " -> "))" } ?? "")

        Conversation excerpt:
        \(scrubbedConversationContext)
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
        \(Self.redactSensitive(feedback, replacement: "[REDACTED — possible secret in validator feedback]"))

        ORIGINAL SKILL:
        Name: \(Redactor.scrub(candidate.manifest.name))
        Description: \(Self.redactSensitive(candidate.manifest.description, replacement: "[REDACTED — possible secret in skill description]"))
        Body: \(Self.redactSensitive(String(candidate.body.prefix(2000)), replacement: "[REDACTED — possible secret in skill body]"))

        Respond with ONLY valid JSON:
        {
          "is_generalizable": true,
          "skill_name": "\(Redactor.scrub(candidate.manifest.name))",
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
            // Credentials-gated tools (credentials_read, credentials_write,
            // credentials_delete, history_read) carry decrypted secret material
            // in their arguments and output. The reflection prompt is fed to
            // an LLM that paraphrases the trace into a SKILL.md body — that
            // body is persisted to disk AND replayed into every future turn's
            // system prompt via SkillRetriever. Leaking even a 100-char prefix
            // of the decrypted output here is enough to carry an API key,
            // TOTP seed, or WiFi password verbatim into a world-readable
            // skill body. Same threat model fixes #98 / #99 / #104 / #111
            // closed on the replay / export / vault-storage side — this is
            // the Self-Learning Loop's parallel path.
            // BUG FIX: redact for credentials-gated tools regardless of
            // error status. A failed `credentials_write` still carries the
            // secret value being written in its args, and the error message
            // routinely echoes that input verbatim ("invalid key 'sk-...'").
            if AssistantToolRouter.isCredentialsGatedTool(call.toolName) {
                lines.append("\(i+1). \(call.toolName)(...) -> [\(status)] [REDACTED — credentials-gated tool]")
                continue
            }
            let argsStr = call.arguments.map {
                let value = Self.redactSensitive(
                    String($0.value.prefix(50)),
                    replacement: "[REDACTED — possible secret in tool argument]"
                )
                return "\($0.key)=\(value)"
            }.joined(separator: ", ")
            let outputPreview = Self.redactSensitive(
                String(call.output.prefix(100)).replacingOccurrences(of: "\n", with: " "),
                replacement: "[REDACTED — possible secret in tool output]"
            )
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
                let name = Redactor.scrub(manifest.name)
                let description = Self.redactSensitive(
                    manifest.description,
                    replacement: "[REDACTED — possible secret in skill description]"
                )
                lines.append("- \(name): \(description) (similarity: \(String(format: "%.2f", result.similarity)))")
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

        let name = Redactor.scrub(json["skill_name"] as? String ?? "unnamed-skill")
        let description = Self.redactSensitive(
            json["description"] as? String ?? "Auto-discovered skill",
            replacement: "[REDACTED — possible secret in skill description]"
        )
        let triggerDescription = Self.redactSensitive(
            json["trigger_description"] as? String ?? description,
            replacement: "[REDACTED — possible secret in skill trigger]"
        )
        let procedure = Self.redactSensitive(
            json["procedure"] as? String ?? "",
            replacement: "[REDACTED — possible secret in generated skill]"
        )
        let pitfalls = Self.redactSensitive(
            json["pitfalls"] as? String ?? "",
            replacement: "[REDACTED — possible secret in generated skill]"
        )
        let verification = Self.redactSensitive(
            json["verification"] as? String ?? "",
            replacement: "[REDACTED — possible secret in generated skill]"
        )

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
                prompt: Self.redactSensitive(
                    prompt,
                    replacement: "[REDACTED — possible secret in skill test prompt]"
                ),
                expectedOutput: Self.redactSensitive(
                    expected,
                    replacement: "[REDACTED — possible secret in skill expected output]"
                ),
                assertions: [
                    SkillAssertion(
                        text: Self.redactSensitive(
                            expected,
                            replacement: "[REDACTED — possible secret in skill assertion]"
                        ),
                        type: .containsText
                    ),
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
        BiscuitsGuard.safeJSONExtract(from: text)
    }

    // MARK: - Sensitive-pattern scrub

    /// Returns `text` with each line replaced by a fixed redaction marker
    /// when the line contains a sensitive marker. Per-line granularity so
    /// surrounding non-sensitive context is preserved for the reflection LLM.
    private static func redactSensitive(_ text: String, replacement: String) -> String {
        Redactor.scrubSensitiveLines(text, replacement: replacement)
    }
}

// MARK: - Array Extension

private extension Array where Element: Hashable {
    func unique() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
