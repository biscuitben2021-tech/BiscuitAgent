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

        // Build the trace summary. Credentials-gated tools (credentials_*,
        // history_read) carry decrypted secret material in their output. This
        // summary feeds an LLM whose response becomes the new SKILL.md body —
        // persisted to disk and replayed into every future turn's system
        // prompt. Leaking an 80-char output prefix is enough to carry an API
        // key or TOTP seed verbatim into a world-readable skill body. Same
        // threat model as fixes #98 / #99 / #104 / #111.
        // BUG FIX: redact for credentials-gated tools regardless of error
        // status — FIX mode is most often invoked precisely BECAUSE the call
        // failed, and the error message routinely echoes the input secret
        // ("invalid key 'sk-...' for service X").
        let traceSummary = executionTrace.prefix(10).map { call in
            let status = call.isError ? "ERROR" : "OK"
            if AssistantToolRouter.isCredentialsGatedTool(call.toolName) {
                return "\(call.toolName) -> [\(status)] [REDACTED — credentials-gated tool]"
            }
            let output = Self.redactSensitive(
                String(call.output.prefix(80)),
                replacement: "[REDACTED — possible secret in tool output]"
            )
            return "\(call.toolName) -> [\(status)] \(output)"
        }.joined(separator: "\n")

        // Recent lessons that might be relevant
        let recentLessons = lessonsStore.recentLessons(limit: 3)
            .map {
                "- \(Self.redactSensitive($0.body, replacement: "[REDACTED — possible secret in recent lesson]"))"
            }
            .joined(separator: "\n")

        // BUG FIX (HIGH-1): `failureContext` is built by
        // `SelfLearningCoordinator.extractFailureContext` which only redacts
        // user-pasted secrets when `conversationTouchedCredentials == true`.
        // If the user typed a credential directly into chat (e.g. "use my
        // OpenAI key sk-..." without ever invoking `credentials_*`), the raw
        // userPrompt flows verbatim into `failureContext`, then into the
        // reflection LLM, then into the persisted SKILL.md body that replays
        // into every future system prompt. Apply the same sensitive-pattern
        // scrubber unconditionally at this persistence boundary — the
        // trade-off is some over-redaction of innocent messages mentioning
        // "password", which is acceptable for SLL persistence.
        let scrubbedFailureContext = Self.redactSensitive(
            failureContext,
            replacement: "[REDACTED — possible secret in failure context]"
        )

        let systemPrompt = """
        This skill was used but the task failed. Patch the skill with minimal changes \
        to prevent this failure. Do NOT rewrite from scratch -- make targeted fixes.

        FAILURE CONTEXT:
        \(scrubbedFailureContext)

        EXECUTION TRACE:
        \(traceSummary)

        \(recentLessons.isEmpty ? "" : "RECENT FAILURE LESSONS:\n\(recentLessons)")

        Return ONLY valid JSON:
        {
          "name": "\(manifest.name.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n"))",
          "description": "\(manifest.description.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n"))",
          "body": "Updated SKILL.md content with the fix applied"
        }
        """

        do {
            let response = try await skillAuthor.callLLM(
                system: systemPrompt,
                user: "Current SKILL.md:\n\(Self.redactSensitive(body, replacement: "[REDACTED — possible secret in skill body]"))"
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

        // See comment on the FIX-mode trace summary above — same redaction
        // applies to DERIVE, whose output also lands verbatim in a new
        // SKILL.md body persisted to disk.
        // BUG FIX: redact for credentials-gated tools regardless of error
        // status; error paths echo the input secret too.
        let traceSummary = executionTrace.prefix(10).map { call in
            if AssistantToolRouter.isCredentialsGatedTool(call.toolName) {
                return "\(call.toolName) -> [REDACTED — credentials-gated tool]"
            }
            let output = Self.redactSensitive(
                String(call.output.prefix(80)),
                replacement: "[REDACTED — possible secret in tool output]"
            )
            return "\(call.toolName) -> \(output)"
        }.joined(separator: "\n")

        // BUG FIX (HIGH-1): same threat model as FIX mode — `contextDifference`
        // may be derived from raw conversation text and carry user-pasted
        // secrets through to a persisted SKILL.md body. Scrub unconditionally.
        let scrubbedContextDifference = Self.redactSensitive(
            contextDifference,
            replacement: "[REDACTED — possible secret in context difference]"
        )

        let systemPrompt = """
        This skill was a partial match, but the task required diverging because of \
        a different context. Create a specialized variant for this context. Reference \
        the parent skill's structure but adapt the procedure.

        CONTEXT DIFFERENCE:
        \(scrubbedContextDifference)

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
                user: "Parent SKILL.md:\n\(Self.redactSensitive(parentBody, replacement: "[REDACTED — possible secret in parent skill]"))"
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
        return (json["body"] as? String).map {
            Self.redactSensitive($0, replacement: "[REDACTED — possible secret in generated skill]")
        }
    }

    private func parseDeriveResponse(_ text: String, parentManifest: SkillManifest,
                                      parentSkillID: UUID) -> CandidateSkill? {
        let json = extractJSON(from: text)

        let name = Redactor.scrub(json["name"] as? String ?? "\(parentManifest.name)-variant")
        let description = Self.redactSensitive(
            json["description"] as? String ?? "Variant of \(parentManifest.name)",
            replacement: "[REDACTED — possible secret in skill description]"
        )
        let triggerDescription = Self.redactSensitive(
            json["trigger_description"] as? String ?? description,
            replacement: "[REDACTED — possible secret in skill trigger]"
        )
        let body = Self.redactSensitive(
            json["body"] as? String ?? "",
            replacement: "[REDACTED — possible secret in generated skill]"
        )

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
        BiscuitsGuard.safeJSONExtract(from: text)
    }

    // MARK: - Sensitive-pattern scrub

    /// Returns `text` with each line replaced by a `[REDACTED ...]` marker
    /// when the line contains a sensitive marker. Per-line granularity so
    /// surrounding non-sensitive context is preserved for the LLM.
    private static func redactSensitive(_ text: String, replacement: String) -> String {
        Redactor.scrubSensitiveLines(text, replacement: replacement)
    }
}
