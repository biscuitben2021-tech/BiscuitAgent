import XCTest
@testable import Biscuits

/// Tests for `SkillHealthMonitor.recordApplication` and derived accumulator
/// properties (`successCount`, `failureCount`, `degradationStreak`,
/// `successRate`, `isEffective`, `isDegraded`).
///
/// Each `recordApplication(skillID:outcome:)` call is the closed-loop input
/// that the Self-Learning Loop reads to decide whether a skill is
/// healthy / degraded / stale. A miscount here would either silently demote
/// a working skill or hide an actually-broken one from FIX-mode evolution.
@MainActor
final class SkillHealthMonitorTests: XCTestCase {
    private var tempDir: URL!
    private var skillStore: SkillStore!
    private var monitor: SkillHealthMonitor!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        skillStore = SkillStore(baseDir: tempDir)
        monitor = SkillHealthMonitor(skillStore: skillStore, eventStore: nil)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        skillStore = nil
        monitor = nil
        try await super.tearDown()
    }

    // MARK: - Counters

    func testFirstApplicationCreatesMetricRecord() {
        let id = UUID()
        XCTAssertNil(monitor.metricsFor(skillID: id))

        monitor.recordApplication(skillID: id, outcome: .success)

        let m = monitor.metricsFor(skillID: id)
        XCTAssertNotNil(m)
        XCTAssertEqual(m?.totalApplications, 1)
        XCTAssertEqual(m?.successCount, 1)
        XCTAssertEqual(m?.failureCount, 0)
        XCTAssertEqual(m?.degradationStreak, 0)
    }

    func testSuccessIncrementsSuccessCountAndResetsStreak() {
        let id = UUID()
        // Prime the streak with two failures
        monitor.recordApplication(skillID: id, outcome: .failure)
        monitor.recordApplication(skillID: id, outcome: .failure)
        XCTAssertEqual(monitor.metricsFor(skillID: id)?.degradationStreak, 2)

        monitor.recordApplication(skillID: id, outcome: .success)

        let m = monitor.metricsFor(skillID: id)!
        XCTAssertEqual(m.successCount, 1)
        XCTAssertEqual(m.failureCount, 2)
        XCTAssertEqual(m.totalApplications, 3)
        XCTAssertEqual(m.degradationStreak, 0, "Success must reset the degradation streak to 0")
    }

    func testFailureIncrementsFailureCountAndStreak() {
        let id = UUID()
        monitor.recordApplication(skillID: id, outcome: .failure)
        monitor.recordApplication(skillID: id, outcome: .failure)
        monitor.recordApplication(skillID: id, outcome: .failure)

        let m = monitor.metricsFor(skillID: id)!
        XCTAssertEqual(m.failureCount, 3)
        XCTAssertEqual(m.successCount, 0)
        XCTAssertEqual(m.degradationStreak, 3, "Consecutive failures must accumulate the streak")
        XCTAssertNotNil(m.lastFailed, "lastFailed must be set on a failure")
    }

    func testPartialOutcomeCountsAsHalfSuccessAndResetsStreak() {
        // Per the implementation note in SkillHealthMonitor: "Count partial as
        // half-success for metrics" — partial increments successCount and
        // resets degradationStreak just like .success does.
        let id = UUID()
        monitor.recordApplication(skillID: id, outcome: .failure)
        monitor.recordApplication(skillID: id, outcome: .partial)

        let m = monitor.metricsFor(skillID: id)!
        XCTAssertEqual(m.successCount, 1, "Partial increments successCount")
        XCTAssertEqual(m.failureCount, 1)
        XCTAssertEqual(m.totalApplications, 2)
        XCTAssertEqual(m.degradationStreak, 0, "Partial resets the streak")
    }

    // MARK: - Derived Booleans

    func testIsDegradedFiresOnThreeConsecutiveFailures() {
        let id = UUID()
        for _ in 0..<3 {
            monitor.recordApplication(skillID: id, outcome: .failure)
        }
        XCTAssertTrue(monitor.metricsFor(skillID: id)!.isDegraded)
    }

    func testIsDegradedFiresOnLowSuccessRateAfterFiveAttempts() {
        // Five attempts, one success — successRate = 0.2 < 0.4 threshold.
        let id = UUID()
        monitor.recordApplication(skillID: id, outcome: .success)
        for _ in 0..<4 {
            monitor.recordApplication(skillID: id, outcome: .failure)
        }
        let m = monitor.metricsFor(skillID: id)!
        XCTAssertEqual(m.totalApplications, 5)
        XCTAssertLessThan(m.successRate, 0.4)
        XCTAssertTrue(m.isDegraded)
    }

    func testIsEffectiveRequiresThreePlusAndSixtyPercent() {
        let id = UUID()
        // 3 successes -> successRate 1.0, totalApplications 3 -> isEffective
        for _ in 0..<3 {
            monitor.recordApplication(skillID: id, outcome: .success)
        }
        XCTAssertTrue(monitor.metricsFor(skillID: id)!.isEffective)
    }

    func testIsEffectiveFalseUnderThreeApplications() {
        // Even 100% rate on 2 attempts doesn't qualify (minimum sample size).
        let id = UUID()
        monitor.recordApplication(skillID: id, outcome: .success)
        monitor.recordApplication(skillID: id, outcome: .success)
        XCTAssertFalse(monitor.metricsFor(skillID: id)!.isEffective,
                       "Sample size below 3 cannot be 'effective' regardless of rate")
    }

    // MARK: - Skip Counter

    func testRecordSkipIncrementsOnlySkipCount() {
        let id = UUID()
        monitor.recordApplication(skillID: id, outcome: .success)
        let before = monitor.metricsFor(skillID: id)!

        monitor.recordSkip(skillID: id)

        let after = monitor.metricsFor(skillID: id)!
        XCTAssertEqual(after.skipCount, 1)
        XCTAssertEqual(after.successCount, before.successCount, "Skip must not touch success")
        XCTAssertEqual(after.failureCount, before.failureCount, "Skip must not touch failure")
        XCTAssertEqual(after.totalApplications, before.totalApplications,
                       "Skip must not increment totalApplications")
    }

    // MARK: - Independence Across Skills

    func testTwoSkillsAccumulateIndependently() {
        let id1 = UUID()
        let id2 = UUID()
        monitor.recordApplication(skillID: id1, outcome: .success)
        monitor.recordApplication(skillID: id1, outcome: .success)
        monitor.recordApplication(skillID: id2, outcome: .failure)

        XCTAssertEqual(monitor.metricsFor(skillID: id1)?.successCount, 2)
        XCTAssertEqual(monitor.metricsFor(skillID: id1)?.failureCount, 0)
        XCTAssertEqual(monitor.metricsFor(skillID: id2)?.successCount, 0)
        XCTAssertEqual(monitor.metricsFor(skillID: id2)?.failureCount, 1)
    }
}
