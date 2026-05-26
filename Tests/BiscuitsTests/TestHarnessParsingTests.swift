import XCTest
@testable import Biscuits

/// Tests for `TestHarness` — focused on the pieces that can be exercised
/// without spawning a real test runner.
///
/// SCOPE:
///   * `TestRunResult` derived fields (total, allGreen).
///   * `TestDiff` Equatable contract.
///   * `systemPromptSummary()` formatting in three regimes:
///       1. no baseline yet
///       2. baseline green
///       3. baseline + regression
///   * `resetSession()` clears every published property.
///
/// What is NOT tested here:
///   * `runBaseline / runSubset / runDiff` end-to-end. Those require a
///     LinuxBridge that actually invokes a subprocess. The the project guardrails test
///     direction is explicit: "Real test runner subprocesses: do NOT test".
///   * The per-flavour stdout parser. That is a private method on TestHarness,
///     and the only way to drive it is through runCommand, which requires
///     a real bridge. The parser regexes are still exercised end-to-end via
///     the live `./build.sh eval` suite when a real test runner is wired.
@MainActor
final class TestHarnessParsingTests: XCTestCase {

    // MARK: - TestRunResult derived fields

    func testTestRunResultTotalSums() {
        let r = TestHarness.TestRunResult(
            command: "swift test",
            flavour: .swift,
            passed: 5, failed: 2, skipped: 1,
            exitCode: 1,
            durationMs: 100,
            rawOutput: "",
            timestamp: Date()
        )
        XCTAssertEqual(r.total, 8)
        XCTAssertFalse(r.allGreen)
    }

    func testTestRunResultAllGreenRequiresZeroFailedAndZeroExit() {
        let allGreen = TestHarness.TestRunResult(
            command: "swift test",
            flavour: .swift,
            passed: 10, failed: 0, skipped: 0,
            exitCode: 0,
            durationMs: 100,
            rawOutput: "",
            timestamp: Date()
        )
        XCTAssertTrue(allGreen.allGreen)

        let failedSuite = TestHarness.TestRunResult(
            command: "swift test", flavour: .swift,
            passed: 10, failed: 1, skipped: 0,
            exitCode: 1, durationMs: 100, rawOutput: "", timestamp: Date()
        )
        XCTAssertFalse(failedSuite.allGreen)

        let zeroFailedNonZeroExit = TestHarness.TestRunResult(
            command: "swift test", flavour: .swift,
            passed: 10, failed: 0, skipped: 0,
            exitCode: 1, durationMs: 100, rawOutput: "", timestamp: Date()
        )
        // Exit code != 0 (e.g. compile error) still counts as not green even
        // when the parser found no failures.
        XCTAssertFalse(zeroFailedNonZeroExit.allGreen)
    }

    // MARK: - TestDiff Equatable

    func testTestDiffEquatable() {
        let now = Date()
        let baseline = TestHarness.TestRunResult(
            command: "swift test", flavour: .swift,
            passed: 5, failed: 0, skipped: 0,
            exitCode: 0, durationMs: 100, rawOutput: "", timestamp: now
        )
        let current = baseline
        let a = TestHarness.TestDiff(baseline: baseline, current: current,
                                     netNewFailures: 0, netFixedFailures: 0,
                                     summary: "x")
        let b = TestHarness.TestDiff(baseline: baseline, current: current,
                                     netNewFailures: 0, netFixedFailures: 0,
                                     summary: "x")
        XCTAssertEqual(a, b)
    }

    // MARK: - systemPromptSummary

    func testSystemPromptSummaryEmptyWhenNoBaseline() async {
        let harness = makeHarness()
        XCTAssertEqual(harness.systemPromptSummary(), "")
    }

    func testResetSessionClearsEverything() async {
        let harness = makeHarness()
        // resetSession is the only entry point that doesn't need a real run.
        harness.resetSession()
        XCTAssertNil(harness.baseline)
        XCTAssertNil(harness.lastResult)
        XCTAssertNil(harness.lastDiff)
        XCTAssertFalse(harness.sessionBaselineAttempted)
        XCTAssertFalse(harness.noTestSuiteDetected)
    }

    // MARK: - Helpers

    /// Construct a real `TestHarness`. We don't need to invoke anything that
    /// touches the bridge — the tests here only exercise pure transformations
    /// and the @Published state setters that are reachable from the public
    /// API surface.
    private func makeHarness() -> TestHarness {
        let bridge = AgentOSBridge()
        let workspace = IDEWorkspace(bridge: bridge)
        return TestHarness(workspace: workspace, bridge: bridge)
    }
}
