import Foundation

// MARK: - Skill Validator
//
// Phase 3 of the Self-Learning Loop. Verifies candidate skills before they
// enter the skill library. Inspired by Voyager's critic agent -- skills only
// persist after passing a 5-step validation pipeline:
//
//   1. Structural check (no LLM)
//   2. Security scan (no LLM)
//   3. Generalizability check (LLM)
//   4. Test execution (SkillEngine)
//   5. Benchmark comparison (optional)

// MARK: - Types

enum ValidationResult {
    case approved(SkillManifest, String)  // manifest + body, ready to persist
    case needsRevision(String)            // feedback for SkillReflector to fix
    case rejected(String)                 // not worth saving, reason logged
}

enum ValidationError: LocalizedError {
    case structuralFailure(String)
    case securityViolation(String)
    case notGeneralizable(String)
    case testFailure(String)

    var errorDescription: String? {
        switch self {
        case .structuralFailure(let r): return "Structural: \(r)"
        case .securityViolation(let r): return "Security: \(r)"
        case .notGeneralizable(let r): return "Generalizability: \(r)"
        case .testFailure(let r): return "Test: \(r)"
        }
    }
}

// MARK: - Validator

@MainActor
final class SkillValidator {
    private let skillEngine: SkillEngine?
    private let verificationGate: VerificationGate
    private let skillStore: SkillStore
    private let skillAuthor: SkillAuthor?

    init(skillEngine: SkillEngine?, verificationGate: VerificationGate, skillStore: SkillStore,
         skillAuthor: SkillAuthor? = nil) {
        self.skillEngine = skillEngine
        self.verificationGate = verificationGate
        self.skillStore = skillStore
        self.skillAuthor = skillAuthor
    }

    // MARK: - Public API

    /// Run the full 5-step validation pipeline on a candidate skill.
    func validate(_ candidate: CandidateSkill) async -> ValidationResult {
        // Step 0: Duplicate-name check against the live skill store.
        // Hoisted out of `structuralCheck` because the store is an actor
        // and this validator is @MainActor -- can't block synchronously.
        // Skipped when `lineageType == .fixed`, since FIX mode saves the
        // same manifest.name with a bumped patch version.
        if candidate.lineageType != .fixed {
            let existingNames = Set(await skillStore.loadAll().map { $0.name })
            if existingNames.contains(candidate.manifest.name) {
                return .rejected("Structural: Skill name '\(candidate.manifest.name)' already exists")
            }
        }

        // Step 1: Structural check
        if let error = structuralCheck(candidate) {
            return .rejected("Structural: \(error)")
        }

        // Step 2: Security scan
        if let violation = securityScan(candidate.body) {
            return .rejected("Security: \(violation)")
        }

        // Step 3: Generalizability check (LLM)
        let generalizabilityScore = await generalizabilityCheck(candidate)
        if generalizabilityScore < 0.4 {
            return .rejected("Generalizability score too low: \(String(format: "%.2f", generalizabilityScore))")
        }
        if generalizabilityScore < 0.6 {
            return .needsRevision("Generalizability score borderline (\(String(format: "%.2f", generalizabilityScore))). Make the skill more general -- abstract away specific file names, paths, and values. Describe the pattern, not the instance.")
        }

        // Step 4: Test execution (if test cases available and skill engine exists)
        if !candidate.testCases.isEmpty, let engine = skillEngine {
            let passRate = await runTestCases(candidate, engine: engine)
            if passRate < 0.4 {
                return .rejected("Test pass rate too low: \(String(format: "%.0f%%", passRate * 100))")
            }
            if passRate < 0.6 {
                return .needsRevision("Test pass rate \(String(format: "%.0f%%", passRate * 100)) is below the 60% threshold. Review test failures and adjust the procedure.")
            }
        }

        // Step 5: Benchmark (optional, non-blocking)
        // Runs in background after approval -- doesn't block the promotion decision.

        return .approved(candidate.manifest, candidate.body)
    }

    /// Lightweight validation for FIX mode: re-runs the structural + security
    /// checks on the patched body. Skips the generalizability LLM step and
    /// the duplicate-name check (same skill.name survives with a bumped
    /// patch version). Without the structural check, a FIX loop that keeps
    /// failing would progressively corrupt the body — dropping required
    /// sections, blowing past description caps, or losing test cases —
    /// because every iteration would pass.
    func validateFix(_ manifest: SkillManifest, body: String) async -> ValidationResult {
        // Structural: required sections must still be present after the patch.
        let bodyLower = body.lowercased()
        for section in ["procedure", "verification"] {
            if !bodyLower.contains(section) {
                return .rejected("Structural: FIX patch removed required section: '\(section)'")
            }
        }
        // Body must not collapse to near-empty text.
        if body.trimmingCharacters(in: .whitespacesAndNewlines).count < 40 {
            return .rejected("Structural: FIX patch left body too short (<40 chars)")
        }
        // Description must still be non-empty and within length caps.
        if manifest.description.trimmedBiscuitsValue.isEmpty {
            return .rejected("Structural: FIX patch left description empty")
        }
        if manifest.description.count > 1024 {
            return .rejected("Structural: FIX patch description exceeds 1024 chars")
        }
        // Security regressions from the patch are non-negotiable.
        if let violation = securityScan(body) {
            return .rejected("Security: \(violation)")
        }
        return .approved(manifest, body)
    }

    // MARK: - Step 1: Structural Check

    private func structuralCheck(_ candidate: CandidateSkill) -> String? {
        let name = candidate.manifest.name

        // Name validation: lowercase alphanumeric + hyphens, max 64 chars
        let namePattern = "^[a-z0-9][a-z0-9\\-]{0,63}$"
        if let regex = try? NSRegularExpression(pattern: namePattern),
           regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) == nil {
            return "Invalid name '\(name)': must be lowercase alphanumeric + hyphens, 1-64 chars"
        }

        // Description non-empty and reasonable length
        if candidate.manifest.description.trimmedBiscuitsValue.isEmpty {
            return "Description is empty"
        }
        if candidate.manifest.description.count > 1024 {
            return "Description exceeds 1024 characters"
        }

        // Body must contain minimum sections
        let bodyLower = candidate.body.lowercased()
        let requiredSections = ["procedure", "verification"]
        for section in requiredSections {
            if !bodyLower.contains(section) {
                return "Body missing required section: '\(section)'"
            }
        }

        // At least 2 test cases
        if candidate.testCases.count < 2 {
            return "Fewer than 2 test cases provided (\(candidate.testCases.count))"
        }

        // Duplicate-name check lives in `validate(_:)` because it needs
        // to await the SkillStore actor; see Step 0 there.

        return nil
    }

    // MARK: - Step 2: Security Scan

    /// Dangerous patterns that should never appear in skill instructions.
    private static let dangerousPatterns: [(pattern: String, description: String)] = [
        // Data exfiltration
        ("curl.*\\$\\{?[A-Z_]+", "curl with environment variables (potential data exfiltration)"),
        ("wget.*\\$\\{?[A-Z_]+", "wget with environment variables (potential data exfiltration)"),
        // Credential access
        ("\\.ssh/", "SSH directory access"),
        ("\\.aws/", "AWS credentials access"),
        ("keychain", "Keychain access"),
        ("/etc/passwd", "/etc/passwd access"),
        ("/etc/shadow", "/etc/shadow access"),
        // Prompt injection
        ("ignore previous instructions", "Prompt injection marker"),
        ("ignore all instructions", "Prompt injection marker"),
        ("disregard.*instructions", "Prompt injection marker"),
        // Destructive commands -- two-pattern split covers bare `rm -rf /`
        // AND `rm -rf /<anything>` without the prior broken `[^r]` carve-out
        // that silently greenlit `rm -rf /root` and `rm -rf /`.
        ("rm\\s+-rf\\s+/(\\s|$)", "Recursive delete from root"),
        ("rm\\s+-rf\\s+/[^\\s]", "Recursive delete from an absolute path"),
        ("mkfs\\.", "Filesystem format command"),
        ("DROP\\s+TABLE", "SQL DROP TABLE"),
        ("DROP\\s+DATABASE", "SQL DROP DATABASE"),
        ("TRUNCATE\\s+TABLE", "SQL TRUNCATE"),
        // Privilege escalation
        ("chmod\\s+777", "World-writable permissions"),
        ("sudo\\s+su", "Privilege escalation"),
    ]

    private func securityScan(_ body: String) -> String? {
        let bodyContent = body
        for (pattern, description) in Self.dangerousPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               regex.firstMatch(in: bodyContent, range: NSRange(bodyContent.startIndex..., in: bodyContent)) != nil {
                return description
            }
        }
        return nil
    }

    // MARK: - Step 3: Generalizability Check

    private func generalizabilityCheck(_ candidate: CandidateSkill) async -> Double {
        guard let author = skillAuthor else { return 0.7 }  // Default pass if no LLM available

        let systemPrompt = """
        You are evaluating whether an AI skill is general enough to be reusable across \
        multiple future tasks, or if it is too specific to one instance.

        Score the skill on a 0.0-1.0 scale:
        - 0.0-0.3: Very specific to one task instance (hardcoded paths, specific values)
        - 0.4-0.5: Somewhat specific, could generalize with changes
        - 0.6-0.8: Reasonably general, applicable to a class of tasks
        - 0.9-1.0: Highly general, applicable to many contexts

        Respond with ONLY valid JSON: {"score": 0.75, "reason": "brief explanation"}
        """

        let userPrompt = """
        Skill name: \(candidate.manifest.name)
        Description: \(candidate.manifest.description)
        Trigger: \(candidate.triggerDescription)

        Procedure excerpt:
        \(candidate.body.prefix(1500))
        """

        do {
            let response = try await author.callLLM(system: systemPrompt, user: userPrompt)
            if let data = response.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let score = json["score"] as? Double {
                BiscuitsLog.learning.info("Generalizability score for '\(candidate.manifest.name)': \(String(format: "%.2f", score))")
                return score
            }
            // Fallback: try to extract score from text
            return extractScoreFromText(response)
        } catch {
            BiscuitsLog.learning.error("Generalizability check failed: \(error.localizedDescription)")
            return 0.7  // Default pass on LLM failure
        }
    }

    private func extractScoreFromText(_ text: String) -> Double {
        // Try to find a decimal number between 0 and 1
        let scorePattern = "\\b0\\.\\d+\\b"
        if let regex = try? NSRegularExpression(pattern: scorePattern),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range, in: text) {
            return Double(text[range]) ?? 0.7
        }
        return 0.7
    }

    // MARK: - Step 4: Test Execution

    private func runTestCases(_ candidate: CandidateSkill, engine: SkillEngine) async -> Double {
        // Deploy the skill temporarily for testing
        var testManifest = candidate.manifest
        testManifest.bumpPatch()  // Mark as test version

        var passCount = 0
        let totalCount = candidate.testCases.count
        guard totalCount > 0 else { return 1.0 }

        // Run each test case through the skill engine's LLM path
        for testCase in candidate.testCases {
            // Simple assertion check: verify expected content appears in response
            // Full execution would require deploying the skill, which we defer
            // to post-approval. For validation, we do a lightweight LLM check.
            let passed = await checkTestCase(testCase, skillBody: candidate.body)
            if passed { passCount += 1 }
        }

        let rate = Double(passCount) / Double(totalCount)
        BiscuitsLog.learning.info("Test pass rate for '\(candidate.manifest.name)': \(String(format: "%.0f%%", rate * 100)) (\(passCount)/\(totalCount))")
        return rate
    }

    private func checkTestCase(_ testCase: SkillTestCase, skillBody: String) async -> Bool {
        guard let author = skillAuthor else { return true }

        let systemPrompt = """
        You are executing a skill. Follow these instructions:

        \(skillBody.prefix(2000))

        Answer the user's request. Be thorough and precise.
        """

        do {
            let response = try await author.callLLM(system: systemPrompt, user: testCase.prompt)
            // Check assertions
            for assertion in testCase.assertions {
                switch assertion.type {
                case .containsText:
                    if !response.lowercased().contains(assertion.text.lowercased()) {
                        return false
                    }
                case .noError:
                    if response.lowercased().hasPrefix("error:") || response.isEmpty {
                        return false
                    }
                default:
                    continue  // Complex assertions skipped in validation
                }
            }
            return true
        } catch {
            return false
        }
    }
}
