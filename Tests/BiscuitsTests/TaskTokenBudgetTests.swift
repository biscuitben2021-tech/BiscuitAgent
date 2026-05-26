import XCTest
@testable import Biscuits

/// Tests for `TaskTokenBudget`. Pin the per-task / per-month preflight
/// contract and the keyword-driven `classify(message:)` heuristic that
/// chooses which bucket a turn is billed against.
@MainActor
final class TaskTokenBudgetTests: XCTestCase {

    private var tempDir: URL!
    private var budget: TaskTokenBudget!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        budget = TaskTokenBudget(baseDirectory: tempDir)
    }

    override func tearDown() async throws {
        budget = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Preflight ok by default (zero limits == unlimited)

    func testPreflightOKWithDefaultZeroLimits() {
        // Defaults are zero (no cap). Preflight must be `.ok` even after
        // arbitrary usage.
        budget.recordUsage(tokens: 10_000_000)
        XCTAssertEqual(budget.preflightCheck(), .ok)
    }

    // MARK: - Per-task cap

    func testPreflightTripsTaskCap() {
        budget.beginTask(complexity: .easy)
        budget.taskLimits[.easy] = 100
        budget.recordUsage(tokens: 100)  // hits cap exactly
        if case let .taskExceeded(c, used, limit) = budget.preflightCheck() {
            XCTAssertEqual(c, .easy)
            XCTAssertEqual(used, 100)
            XCTAssertEqual(limit, 100)
        } else {
            XCTFail("Expected .taskExceeded after recording tokens equal to the cap.")
        }
    }

    func testEndTaskResetsTaskScope() {
        budget.beginTask(complexity: .easy)
        budget.taskLimits[.easy] = 100
        budget.recordUsage(tokens: 200)  // over cap
        XCTAssertNotEqual(budget.preflightCheck(), .ok)
        budget.endTask()
        // Without an active task, the per-task check can't trip.
        XCTAssertEqual(budget.preflightCheck(), .ok,
                       "endTask must clear the activeComplexity so preflight reverts to .ok.")
    }

    // MARK: - Monthly cap

    func testPreflightTripsMonthlyCap() {
        budget.monthlyLimit = 50
        budget.recordUsage(tokens: 50)
        if case let .monthlyExceeded(used, limit) = budget.preflightCheck() {
            XCTAssertEqual(used, 50)
            XCTAssertEqual(limit, 50)
        } else {
            XCTFail("Expected .monthlyExceeded after recording tokens equal to the monthly cap.")
        }
    }

    func testResetMonthlyCounterClearsRollingTotal() {
        budget.monthlyLimit = 50
        budget.recordUsage(tokens: 100)
        XCTAssertEqual(budget.tokensThisMonth, 100)
        budget.resetMonthlyCounter()
        XCTAssertEqual(budget.tokensThisMonth, 0)
        XCTAssertEqual(budget.preflightCheck(), .ok)
    }

    // MARK: - Classification

    func testClassifyDevOpsKeyword() {
        XCTAssertEqual(TaskTokenBudget.classify(message: "Set up a CI/CD pipeline on GitHub Actions"), .devops)
        XCTAssertEqual(TaskTokenBudget.classify(message: "Write a Dockerfile"), .devops)
        XCTAssertEqual(TaskTokenBudget.classify(message: "Use Terraform to provision the cluster"), .devops)
    }

    func testClassifyResearch() {
        XCTAssertEqual(TaskTokenBudget.classify(message: "Do deep research on quantum cryptography"), .research)
        XCTAssertEqual(TaskTokenBudget.classify(message: "Compare these three frameworks"), .research)
    }

    func testClassifyTrivial() {
        XCTAssertEqual(TaskTokenBudget.classify(message: "what's 1 + 1?"), .trivial)
    }

    func testClassifyEasyDefault() {
        // Empty message → .easy fallback (spec).
        XCTAssertEqual(TaskTokenBudget.classify(message: ""), .easy)
    }

    func testClassifyAutonomousBumpsUnknownToComplex() {
        // Long-ish message with no keyword signals + autonomous mode →
        // .complex, not the .medium it would default to in chat mode.
        let msg = "Look around, find what needs doing, and start working on whichever feels most impactful right now."
        XCTAssertEqual(TaskTokenBudget.classify(message: msg, autonomousMode: true), .complex)
    }
}
