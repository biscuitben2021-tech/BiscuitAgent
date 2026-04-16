import XCTest
@testable import Biscuits

/// Tests for SkillTypes — manifest versioning, test results, benchmarks.
final class SkillTypesTests: XCTestCase {

    // MARK: - SkillGap Severity Clamping

    func testGapSeverityClampedToFloor() {
        let gap = SkillGap(type: .missing, description: "test", severity: -0.5)
        XCTAssertEqual(gap.severity, 0)
    }

    func testGapSeverityClampedToCeiling() {
        let gap = SkillGap(type: .weak, description: "test", severity: 1.5)
        XCTAssertEqual(gap.severity, 1)
    }

    func testGapSeverityWithinRangeUnchanged() {
        let gap = SkillGap(type: .stale, description: "test", severity: 0.7)
        XCTAssertEqual(gap.severity, 0.7)
    }

    // MARK: - SkillManifest Version Bumping

    func testBumpMinor() {
        var manifest = SkillManifest(name: "Test", description: "A test skill")
        XCTAssertEqual(manifest.version, "1.0.0")
        manifest.bumpMinor()
        XCTAssertEqual(manifest.version, "1.1.0")
    }

    func testBumpMinorFromHigherVersion() {
        var manifest = SkillManifest(name: "Test", description: "A test skill")
        manifest.version = "2.3.7"
        manifest.bumpMinor()
        XCTAssertEqual(manifest.version, "2.4.0")
    }

    func testBumpPatch() {
        var manifest = SkillManifest(name: "Test", description: "A test skill")
        manifest.bumpPatch()
        XCTAssertEqual(manifest.version, "1.0.1")
    }

    func testBumpPatchFromHigherVersion() {
        var manifest = SkillManifest(name: "Test", description: "A test skill")
        manifest.version = "3.2.5"
        manifest.bumpPatch()
        XCTAssertEqual(manifest.version, "3.2.6")
    }

    func testBumpMinorMalformedVersionNoOp() {
        var manifest = SkillManifest(name: "Test", description: "A test skill")
        manifest.version = "invalid"
        manifest.bumpMinor()
        XCTAssertEqual(manifest.version, "invalid", "Malformed version should not change")
    }

    func testBumpPatchMalformedVersionNoOp() {
        var manifest = SkillManifest(name: "Test", description: "A test skill")
        manifest.version = "1.0"
        manifest.bumpPatch()
        XCTAssertEqual(manifest.version, "1.0", "Two-part version should not change")
    }

    func testKeywordSet() {
        let manifest = SkillManifest(name: "Test", description: "desc", keywords: ["swift", "ios", "swift"])
        XCTAssertEqual(manifest.keywordSet, Set(["swift", "ios"]))
    }

    // MARK: - SkillTestResult

    func testPassRateEmpty() {
        let result = SkillTestResult(evalID: 1, expectations: [])
        XCTAssertEqual(result.passRate, 0)
    }

    func testPassRateAllPass() {
        let result = SkillTestResult(evalID: 1, expectations: [
            AssertionResult(text: "a", passed: true, evidence: ""),
            AssertionResult(text: "b", passed: true, evidence: "")
        ])
        XCTAssertEqual(result.passRate, 1.0)
    }

    func testPassRatePartial() {
        let result = SkillTestResult(evalID: 1, expectations: [
            AssertionResult(text: "a", passed: true, evidence: ""),
            AssertionResult(text: "b", passed: false, evidence: ""),
            AssertionResult(text: "c", passed: true, evidence: ""),
            AssertionResult(text: "d", passed: false, evidence: "")
        ])
        XCTAssertEqual(result.passRate, 0.5)
    }

    // MARK: - SkillBenchmark

    func testPassRateDelta() {
        let benchmark = SkillBenchmark(
            skillName: "test",
            withSkill: BenchmarkMetrics(passRate: 0.9, avgTokens: 100, avgDurationSeconds: 1.0),
            baseline: BenchmarkMetrics(passRate: 0.7, avgTokens: 150, avgDurationSeconds: 1.5),
            iterationNumber: 1,
            timestamp: Date()
        )
        XCTAssertEqual(benchmark.passRateDelta, 0.2, accuracy: 0.001)
    }

    func testTokensDelta() {
        let benchmark = SkillBenchmark(
            skillName: "test",
            withSkill: BenchmarkMetrics(passRate: 0.9, avgTokens: 200, avgDurationSeconds: 1.0),
            baseline: BenchmarkMetrics(passRate: 0.7, avgTokens: 100, avgDurationSeconds: 1.5),
            iterationNumber: 1,
            timestamp: Date()
        )
        // (200 - 100) / 100 = 1.0
        XCTAssertEqual(benchmark.tokensDelta, 1.0, accuracy: 0.001)
    }

    func testTokensDeltaZeroBaseline() {
        let benchmark = SkillBenchmark(
            skillName: "test",
            withSkill: BenchmarkMetrics(passRate: 0.9, avgTokens: 200, avgDurationSeconds: 1.0),
            baseline: BenchmarkMetrics(passRate: 0.7, avgTokens: 0, avgDurationSeconds: 1.5),
            iterationNumber: 1,
            timestamp: Date()
        )
        XCTAssertEqual(benchmark.tokensDelta, 0)
    }

    func testIsImprovementTrue() {
        let benchmark = SkillBenchmark(
            skillName: "test",
            withSkill: BenchmarkMetrics(passRate: 0.9, avgTokens: 100, avgDurationSeconds: 1.0),
            baseline: BenchmarkMetrics(passRate: 0.7, avgTokens: 100, avgDurationSeconds: 1.0),
            iterationNumber: 1,
            timestamp: Date()
        )
        XCTAssertTrue(benchmark.isImprovement)
    }

    func testIsImprovementFalse() {
        let benchmark = SkillBenchmark(
            skillName: "test",
            withSkill: BenchmarkMetrics(passRate: 0.5, avgTokens: 100, avgDurationSeconds: 1.0),
            baseline: BenchmarkMetrics(passRate: 0.7, avgTokens: 100, avgDurationSeconds: 1.0),
            iterationNumber: 1,
            timestamp: Date()
        )
        XCTAssertFalse(benchmark.isImprovement)
    }
}
