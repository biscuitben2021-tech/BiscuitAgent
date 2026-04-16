import XCTest
@testable import Biscuits

/// Tests for the request complexity classifier and task token budget classifier.
/// These classifiers gate how much prompt / how many tools get sent per turn,
/// so false negatives (a trivial query getting classified as complex) waste
/// tokens, and false positives (a complex query classified as trivial) cripple
/// the model's ability to use tools.
@MainActor
final class ComplexityClassifierTests: XCTestCase {

    // MARK: - TaskTokenBudget.classify

    func testTrivialShortGreeting() {
        XCTAssertEqual(TaskTokenBudget.classify(message: "hi"), .trivial)
        XCTAssertEqual(TaskTokenBudget.classify(message: "hello"), .trivial)
        XCTAssertEqual(TaskTokenBudget.classify(message: "thanks"), .trivial)
    }

    func testTrivialSimpleQuestion() {
        XCTAssertEqual(TaskTokenBudget.classify(message: "what is 2+2"), .trivial)
        XCTAssertEqual(TaskTokenBudget.classify(message: "who is the president"), .trivial)
        XCTAssertEqual(TaskTokenBudget.classify(message: "what is the weather"), .trivial)
    }

    func testNotTrivialInAutonomousMode() {
        // Autonomous mode bumps everything to .complex
        XCTAssertEqual(TaskTokenBudget.classify(message: "hi", autonomousMode: true), .complex)
    }

    func testDevopsKeywords() {
        XCTAssertEqual(TaskTokenBudget.classify(message: "set up the CI/CD pipeline"), .devops)
        XCTAssertEqual(TaskTokenBudget.classify(message: "write a Dockerfile for this"), .devops)
        XCTAssertEqual(TaskTokenBudget.classify(message: "deploy to production"), .devops)
    }

    func testResearchKeywords() {
        XCTAssertEqual(TaskTokenBudget.classify(message: "deep research on Swift concurrency patterns and their trade-offs"), .research)
        XCTAssertEqual(TaskTokenBudget.classify(message: "do a comparison of React vs Vue vs Svelte"), .research)
    }

    func testProjectKeywords() {
        XCTAssertEqual(TaskTokenBudget.classify(message: "build a full-stack app with auth and payments"), .project)
        XCTAssertEqual(TaskTokenBudget.classify(message: "create an app from scratch"), .project)
    }

    func testComplexKeywords() {
        XCTAssertEqual(TaskTokenBudget.classify(message: "refactor the entire authentication module"), .complex)
        XCTAssertEqual(TaskTokenBudget.classify(message: "overhaul the database layer"), .complex)
    }

    func testHardKeywords() {
        // "build a full" matches project markers before "api endpoint" hits hard,
        // so use a message that only triggers hard markers.
        XCTAssertEqual(TaskTokenBudget.classify(message: "create a REST API endpoint with tests"), .hard)
        XCTAssertEqual(TaskTokenBudget.classify(message: "debug this GraphQL resolver issue"), .hard)
    }

    func testMediumKeywords() {
        XCTAssertEqual(TaskTokenBudget.classify(message: "update the blog post template across files in the project"), .medium)
        XCTAssertEqual(TaskTokenBudget.classify(message: "write a report summarizing this quarter's analysis of sales"), .medium)
    }

    func testEasyKeywords() {
        XCTAssertEqual(TaskTokenBudget.classify(message: "write a quick script to rename files in a directory"), .easy)
        XCTAssertEqual(TaskTokenBudget.classify(message: "write a single function to validate emails"), .easy)
    }

    func testLongMessageWithoutMarkersDefaultsToMedium() {
        // Messages with 25+ words but no specific keyword markers fall to the
        // default bucket: .medium (non-autonomous) or .complex (autonomous).
        let long = "I want you to please help me understand the general reasoning behind the various approaches taken and discussed in the documentation and let me know your thoughts on what works well"
        let wordCount = long.split(whereSeparator: { $0.isWhitespace }).count
        XCTAssertGreaterThanOrEqual(wordCount, 25)
        XCTAssertEqual(TaskTokenBudget.classify(message: long), .medium)
    }

    func testLongMessageInAutonomousModeIsComplex() {
        let long = "I want you to please help me understand the general reasoning behind the various approaches taken and discussed in the documentation and let me know your thoughts on what works well"
        XCTAssertEqual(TaskTokenBudget.classify(message: long, autonomousMode: true), .complex)
    }

    func testEmptyMessageIsEasy() {
        XCTAssertEqual(TaskTokenBudget.classify(message: ""), .easy)
    }

    // MARK: - Token Budget Limits (all unlimited)

    func testAllTaskLimitsAreUnlimited() {
        let budget = TaskTokenBudget()
        for (_, limit) in budget.taskLimits {
            XCTAssertEqual(limit, 0, "All task token limits should be 0 (unlimited)")
        }
    }

    func testMonthlyLimitIsUnlimited() {
        let budget = TaskTokenBudget()
        XCTAssertEqual(budget.monthlyLimit, 0, "Monthly token limit should be 0 (unlimited)")
    }

    func testPreflightAlwaysOKWithUnlimitedLimits() {
        let budget = TaskTokenBudget()
        budget.beginTask(complexity: .trivial)
        XCTAssertEqual(budget.preflightCheck(), .ok)
        budget.recordUsage(tokens: 1_000_000)
        XCTAssertEqual(budget.preflightCheck(), .ok, "Should still be .ok since limit is 0 (unlimited)")
    }
}
