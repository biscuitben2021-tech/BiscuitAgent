import Foundation

// MARK: - Skill Evolver
//
// Phase 5 of the Self-Learning Loop. Evolves skills over time using
// OpenSpace's 3-mode model:
//
//   FIX:     Repair a broken/degraded skill in-place. Triggered by
//            SelfHealingExecutor when recovery fails and a skill was involved,
//            or by SkillHealthMonitor when degradation is detected.
//
//   DERIVE:  Create a specialized variant from a parent skill. Triggered by
//            SkillRetriever when a partial match (0.65-0.80 similarity)
//            succeeds with divergent tool calls.
//
//   CAPTURE: Extract a brand new skill from execution trace. This mode is
//            handled by SkillReflector (Phase 2); no new code needed here.

// MARK: - Types

enum EvolutionMode: String, Codable {
    case fix
    case derive
    case capture
}

// MARK: - Evolver

@MainActor
final class SkillEvolver {
    private let skillEngine: SkillEngine?
    private let skillAuthor: SkillAuthor
    private let skillStore: SkillStore
    private let validator: SkillValidator
    private let lessonsStore: BacktrackLessonsStore
    private let eventStore: AgentEventStore?

    init(skillEngine: SkillEngine?, skillAuthor: SkillAuthor, skillStore: SkillStore,
         validator: SkillValidator, lessonsStore: BacktrackLessonsStore,
         eventStore: AgentEventStore?) {
        self.skillEngine = skillEngine
        self.skillAuthor = skillAuthor
        self.skillStore = skillStore
        self.validator = validator
        self.lessonsStore = lessonsStore
        self.eventStore = eventStore
    }

    // MARK: - FIX Mode

    /// Called when a task that used a skill fails or produces poor results.
    /// Patches the skill with minimal changes (not a full rewrite).
    func fix(
        skillID: UUID,
        failureContext: String,
        executionTrace: [ToolCallRecord]
    ) async -> SkillManifest? {
        let idString = skillID.uuidString
        guard var manifest = await skillStore.loadManifest(skillID: idString) else {
            BiscuitsLog.learning.warning("SkillEvolver.fix: skill \(idString) not found")
            return nil
        }
        guard let body = await skillStore.loadBody(skillID: idString) else {
            BiscuitsLog.learning.warning("SkillEvolver.fix: skill body for \(idString) not found")
            return nil
        }

        BiscuitsLog.learning.info("Evolving skill '\(manifest.name)' (FIX mode)")

        // Snapshot current version before mutation
        let snapshot = SkillVersion(manifest: manifest, body: body,
                                    benchmark: await skillStore.loadBenchmark(skillID: idString))
        try? await skillStore.saveVersion(snapshot, skillID: idString)

        // Build the trace summary
        let traceSummary = executionTrace.prefix(10).map { call in
            let status = call.isError ? "ERROR" : "OK"
            return "\(call.toolName) -> [\(status)] \(call.output.prefix(80))"
        }.joined(separator: "\n")

        // Recent lessons that might be relevant
        let recentLessons = lessonsStore.recentLessons(limit: 3)
            .map { "- \($0.body)" }
            .joined(separator: "\n")

        let systemPrompt = """
        This skill was used but the task failed. Patch the skill with minimal changes \
        to prevent this failure. Do NOT rewrite from scratch -- make targeted fixes.

        FAILURE CONTEXT:
        \(failureContext)

        EXECUTION TRACE:
        \(traceSummary)

        \(recentLessons.isEmpty ? "" : "RECENT FAILURE LESSONS:\n\(recentLessons)")

        Return ONLY valid JSON:
        {
          "name": "\(manifest.name)",
          "description": "\(manifest.description)",
          "body": "Updated SKILL.md content with the fix applied"
        }
        """

        do {
            let response = try await skillAuthor.callLLM(
                system: systemPrompt,
                user: "Current SKILL.md:\n\(body)"
            )

            guard let newBody = parseFixResponse(response) else {
                BiscuitsLog.learning.warning("SkillEvolver.fix: failed to parse LLM response")
                return nil
            }

            // Validate the fix (lightweight: security only)
            let result = await validator.validateFix(manifest, body: newBody)

            switch result {
            case .approved(_, let approvedBody):
                manifest.bumpPatch()
                manifest.lineageType = .fixed
                try? await skillStore.save(manifest: manifest, body: approvedBody)
                BiscuitsLog.learning.info("Skill '\(manifest.name)' fixed: v\(manifest.version)")

                eventStore?.log(AgentEvent(
                    type: .skillInvocation,
                    level: .userFacing,
                    toolName: "skill_\(manifest.name)",
                    outputStatus: true,
                    metadata: ["action": "fixed", "version": manifest.version, "mode": "fix"]
                ))

                return manifest

            case .rejected(let reason):
                BiscuitsLog.learning.warning("Skill fix rejected: \(reason). Rolling back.")
                try? await skillStore.rollback(skillID: idString, toVersion: snapshot.version)
                return nil

            case .needsRevision:
                // For FIX mode, we don't do revision rounds -- just rollback
                try? await skillStore.rollback(skillID: idString, toVersion: snapshot.version)
                return nil
            }
        } catch {
            BiscuitsLog.learning.error("SkillEvolver.fix LLM call failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - DERIVE Mode

    /// Called when a skill is a partial match but the execution diverged
    /// significantly from the skill's procedure.
    func derive(
        parentSkillID: UUID,
        contextDifference: String,
        executionTrace: [ToolCallRecord]
    ) async -> SkillManifest? {
        let parentIDStr = parentSkillID.uuidString
        guard let parentManifest = await skillStore.loadManifest(skillID: parentIDStr) else {
            BiscuitsLog.learning.warning("SkillEvolver.derive: parent skill \(parentIDStr) not found")
            return nil
        }
        guard let parentBody = await skillStore.loadBody(skillID: parentIDStr) else {
            BiscuitsLog.learning.warning("SkillEvolver.derive: parent skill body not found")
            return nil
        }

        BiscuitsLog.learning.info("Deriving from skill '\(parentManifest.name)' (DERIVE mode)")

        let traceSummary = executionTrace.prefix(10).map { call in
            "\(call.toolName) -> \(call.output.prefix(80))"
        }.joined(separator: "\n")

        let systemPrompt = """
        This skill was a partial match, but the task required diverging because of \
        a different context. Create a specialized variant for this context. Reference \
        the parent skill's structure but adapt the procedure.

        CONTEXT DIFFERENCE:
        \(contextDifference)

        ACTUAL EXECUTION TRACE:
        \(traceSummary)

        Return ONLY valid JSON:
        {
          "name": "\(parentManifest.name)-variant",
          "description": "Specialized: ...",
          "trigger_description": "When to use this variant specifically",
          "body": "Full SKILL.md content for the specialized variant",
          "test_cases": [
            {"prompt": "...", "expected_contains": "..."},
            {"prompt": "...", "expected_contains": "..."}
          ]
        }
        """

        do {
            let response = try await skillAuthor.callLLM(
                system: systemPrompt,
                user: "Parent SKILL.md:\n\(parentBody)"
            )

            guard let parsed = parseDeriveResponse(response, parentManifest: parentManifest,
                                                    parentSkillID: parentSkillID) else {
                return nil
            }

            // Full validation for derived skills
            let result = await validator.validate(parsed)

            switch result {
            case .approved(let manifest, let body):
                try? await skillStore.save(manifest: manifest, body: body)
                await skillEngine?.deploySkill(manifest: manifest)
                BiscuitsLog.learning.info("Derived skill '\(manifest.name)' created from '\(parentManifest.name)'")

                eventStore?.log(AgentEvent(
                    type: .skillInvocation,
                    level: .userFacing,
                    toolName: "skill_\(manifest.name)",
                    outputStatus: true,
                    metadata: ["action": "derived", "parent": parentManifest.name, "mode": "derive"]
                ))

                return manifest

            case .needsRevision(let feedback):
                BiscuitsLog.learning.info("Derived skill needs revision: \(feedback)")
                return nil

            case .rejected(let reason):
                BiscuitsLog.learning.info("Derived skill rejected: \(reason)")
                return nil
            }
        } catch {
            BiscuitsLog.learning.error("SkillEvolver.derive LLM call failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Private Parsing

    private func parseFixResponse(_ text: String) -> String? {
        let json = extractJSON(from: text)
        return json["body"] as? String
    }

    private func parseDeriveResponse(_ text: String, parentManifest: SkillManifest,
                                      parentSkillID: UUID) -> CandidateSkill? {
        let json = extractJSON(from: text)

        let name = json["name"] as? String ?? "\(parentManifest.name)-variant"
        let description = json["description"] as? String ?? "Variant of \(parentManifest.name)"
        let triggerDescription = json["trigger_description"] as? String ?? description
        let body = json["body"] as? String ?? ""

        guard !body.isEmpty else { return nil }

        let manifest = SkillManifest(
            name: name,
            description: description,
            triggerDescription: triggerDescription,
            keywords: parentManifest.keywords,
            category: parentManifest.category,
            parentSkillID: parentSkillID,
            lineageType: .derived
        )

        // Parse test cases
        var testCases: [SkillTestCase] = []
        if let rawCases = json["test_cases"] as? [[String: Any]] {
            for (i, raw) in rawCases.enumerated() {
                if let prompt = raw["prompt"] as? String,
                   let expected = raw["expected_contains"] as? String {
                    testCases.append(SkillTestCase(
                        id: i + 1,
                        prompt: prompt,
                        expectedOutput: expected,
                        assertions: [
                            SkillAssertion(text: expected, type: .containsText),
                            SkillAssertion(text: "no error", type: .noError)
                        ]
                    ))
                }
            }
        }

        return CandidateSkill(
            manifest: manifest,
            body: body,
            triggerDescription: triggerDescription,
            testCases: testCases,
            sourceSignals: [],
            parentSkillID: parentSkillID,
            lineageType: .derived
        )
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
