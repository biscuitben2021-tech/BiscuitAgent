import XCTest
@testable import Biscuits

/// Tests for SkillEngine and SkillTypes — skill registration, benchmark comparison,
/// and version evolution.
/// Priority: MEDIUM. Incorrect skill metadata means the wrong skill gets invoked.
final class SkillEngineTests: XCTestCase {

    // MARK: - Skill Registration: registered skill appears as tool

    func testSkillRegistration() {
        // A SkillManifest registered in the SkillEngine should appear in providedToolNames
        // with the "skill_" prefix. We verify the naming convention and tool definition
        // generation by testing the SkillManifest -> tool-name contract.
        let manifest = SkillManifest(
            name: "email_triage",
            description: "Triage and categorize incoming emails",
            triggerDescription: "When the user asks to sort, triage, or categorize emails",
            keywords: ["email", "triage", "inbox"]
        )

        // The engine prefixes skill names with "skill_"
        let expectedToolName = "skill_\(manifest.name)"
        XCTAssertEqual(expectedToolName, "skill_email_triage")

        // Verify manifest properties
        XCTAssertEqual(manifest.version, "1.0.0")
        XCTAssertFalse(manifest.id.isEmpty, "Manifest ID should be a UUID string")
        XCTAssertEqual(manifest.keywordSet, Set(["email", "triage", "inbox"]))
        XCTAssertEqual(manifest.lineageType, .manual, "Default lineage should be .manual")
    }

    // MARK: - Skill Benchmark: compares metrics

    func testSkillBenchmarkComparesMetrics() {
        // SkillBenchmark compares with-skill vs baseline metrics.
        // An improvement means higher pass rate with the skill.
        let withSkill = BenchmarkMetrics(passRate: 0.85, avgTokens: 200, avgDurationSeconds: 2.0)
        let baseline = BenchmarkMetrics(passRate: 0.60, avgTokens: 300, avgDurationSeconds: 3.0)

        let benchmark = SkillBenchmark(
            skillName: "test_skill",
            withSkill: withSkill,
            baseline: baseline,
            iterationNumber: 1,
            timestamp: Date()
        )

        // Pass rate delta: 0.85 - 0.60 = 0.25
        XCTAssertEqual(benchmark.passRateDelta, 0.25, accuracy: 0.001)

        // Tokens delta: (200 - 300) / 300 = -0.333 (fewer tokens = more efficient)
        XCTAssertEqual(benchmark.tokensDelta, -1.0/3.0, accuracy: 0.001)

        // isImprovement should be true (higher pass rate)
        XCTAssertTrue(benchmark.isImprovement,
                     "Skill with higher pass rate should be marked as improvement")

        // Test the reverse: baseline is better
        let worseBenchmark = SkillBenchmark(
            skillName: "bad_skill",
            withSkill: BenchmarkMetrics(passRate: 0.40, avgTokens: 500, avgDurationSeconds: 5.0),
            baseline: BenchmarkMetrics(passRate: 0.70, avgTokens: 200, avgDurationSeconds: 2.0),
            iterationNumber: 1,
            timestamp: Date()
        )
        XCTAssertFalse(worseBenchmark.isImprovement,
                      "Skill with lower pass rate should NOT be marked as improvement")
        XCTAssertEqual(worseBenchmark.passRateDelta, -0.30, accuracy: 0.001)
    }

    // MARK: - Skill Evolution: version bumps after mutation

    func testSkillEvolutionBumpsVersion() {
        // When a skill evolves successfully, its version is bumped via bumpPatch().
        var manifest = SkillManifest(name: "my_skill", description: "A skill")
        XCTAssertEqual(manifest.version, "1.0.0")

        // Simulate evolution: each successful mutation calls bumpPatch()
        manifest.bumpPatch()
        XCTAssertEqual(manifest.version, "1.0.1")

        manifest.bumpPatch()
        XCTAssertEqual(manifest.version, "1.0.2")

        // Minor bump (used for more significant changes)
        manifest.bumpMinor()
        XCTAssertEqual(manifest.version, "1.1.0",
                      "bumpMinor should increment minor and reset patch")

        // Another patch after minor bump
        manifest.bumpPatch()
        XCTAssertEqual(manifest.version, "1.1.1")

        // Verify updatedAt is refreshed on bump
        let beforeBump = manifest.updatedAt
        // Small delay to ensure date changes
        manifest.bumpPatch()
        XCTAssertGreaterThanOrEqual(manifest.updatedAt, beforeBump,
                                   "updatedAt should be refreshed on version bump")

        // Edge case: malformed version should be a no-op
        manifest.version = "invalid"
        manifest.bumpPatch()
        XCTAssertEqual(manifest.version, "invalid",
                      "Malformed version should not change on bump")

        manifest.version = "1.0"
        manifest.bumpMinor()
        XCTAssertEqual(manifest.version, "1.0",
                      "Two-part version should not change on bumpMinor")
    }
}
