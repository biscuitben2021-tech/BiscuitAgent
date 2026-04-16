import XCTest
@testable import Biscuits

/// Tests for TokenEstimator and UncertaintyCalibrator.extractClarifyingQuestion.
final class TokenEstimatorTests: XCTestCase {

    // MARK: - TokenEstimator.estimate

    func testEstimateEmptyStringReturnsZero() {
        XCTAssertEqual(TokenEstimator.estimate(""), 0)
    }

    func testEstimateSingleWordReturnsAtLeastOne() {
        XCTAssertGreaterThanOrEqual(TokenEstimator.estimate("hello"), 1)
    }

    func testEstimateTwoWords() {
        let est = TokenEstimator.estimate("hello world")
        XCTAssertGreaterThanOrEqual(est, 1)
    }

    func testEstimateLongTextProportionalToWordCount() {
        let short = TokenEstimator.estimate("hello world")
        let long = TokenEstimator.estimate("This is a much longer sentence that contains many more words than the short one does and should produce a proportionally larger token estimate")
        XCTAssertGreaterThan(long, short)
    }

    func testEstimateConsistentForSameInput() {
        let text = "The quick brown fox jumps over the lazy dog"
        let est1 = TokenEstimator.estimate(text)
        let est2 = TokenEstimator.estimate(text)
        XCTAssertEqual(est1, est2)
    }

    // MARK: - TokenEstimator.estimateMessage

    func testEstimateMessageTextOnly() {
        let msg = AssistantMessage(role: .assistant, text: "Hello, how can I help you?")
        let est = TokenEstimator.estimateMessage(msg)
        XCTAssertGreaterThan(est, 0)
    }

    func testEstimateMessageWithToolCalls() {
        let msg = AssistantMessage(
            role: .assistant, text: "Let me search for that.",
            toolCalls: [ToolCall(name: "web_search", arguments: ["query": .string("swift concurrency")])]
        )
        let textOnly = TokenEstimator.estimate("Let me search for that.")
        let withTools = TokenEstimator.estimateMessage(msg)
        XCTAssertGreaterThan(withTools, textOnly, "Tool calls should add to the estimate")
    }

    func testEstimateMessageWithToolResult() {
        let msg = AssistantMessage(
            role: .tool, text: "",
            toolResult: ToolResultPayload(toolCallID: "tc1", content: "Search returned 5 results about Swift concurrency patterns")
        )
        let est = TokenEstimator.estimateMessage(msg)
        XCTAssertGreaterThan(est, 0, "Tool result content should contribute to estimate")
    }

    func testEstimateMessageEmptyText() {
        let msg = AssistantMessage(role: .assistant, text: "")
        let est = TokenEstimator.estimateMessage(msg)
        XCTAssertEqual(est, 0)
    }
}

/// Tests for UncertaintyCalibrator.extractClarifyingQuestion — the pre-LLM heuristic
/// that decides whether a message contains a clarifying question worth scoring.
@MainActor
final class UncertaintyCalibratorExtractTests: XCTestCase {

    // MARK: - extractClarifyingQuestion

    func testExtractsQuestionWithShouldI() {
        let text = "I can help with that. Should I proceed with the refactoring?"
        let result = UncertaintyCalibrator.extractClarifyingQuestion(from: text)
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.lowercased().contains("should i"))
    }

    func testExtractsQuestionWithWouldYouLike() {
        let text = "Here's the plan. Would you like me to start with the database layer?"
        let result = UncertaintyCalibrator.extractClarifyingQuestion(from: text)
        XCTAssertNotNil(result)
    }

    func testExtractsQuestionWithQuestionMark() {
        let text = "I noticed two approaches. Which one do you prefer?"
        let result = UncertaintyCalibrator.extractClarifyingQuestion(from: text)
        XCTAssertNotNil(result)
    }

    func testRejectsPleasantryAnythingElse() {
        let text = "I've completed the task. Anything else?"
        let result = UncertaintyCalibrator.extractClarifyingQuestion(from: text)
        XCTAssertNil(result, "Pleasantries like 'anything else' should be rejected")
    }

    func testRejectsPleasantryDidThatWork() {
        let text = "I made the changes. Did that work?"
        let result = UncertaintyCalibrator.extractClarifyingQuestion(from: text)
        XCTAssertNil(result)
    }

    func testRejectsPleasantryDoesThatHelp() {
        let text = "Here's the explanation. Does that help?"
        let result = UncertaintyCalibrator.extractClarifyingQuestion(from: text)
        XCTAssertNil(result)
    }

    func testReturnsNilForEmptyString() {
        XCTAssertNil(UncertaintyCalibrator.extractClarifyingQuestion(from: ""))
    }

    func testReturnsNilForStatementWithoutQuestion() {
        let text = "I've completed the task and everything looks good."
        let result = UncertaintyCalibrator.extractClarifyingQuestion(from: text)
        XCTAssertNil(result)
    }

    func testReturnsNilForWhitespaceOnly() {
        XCTAssertNil(UncertaintyCalibrator.extractClarifyingQuestion(from: "   "))
    }

    func testExtractsBeforeProceeding() {
        let text = "I want to confirm the approach before proceeding. Can you confirm the target directory?"
        let result = UncertaintyCalibrator.extractClarifyingQuestion(from: text)
        XCTAssertNotNil(result)
    }

    func testExtractsWhichOneQuestion() {
        let text = "There are two configs. Which one should I modify?"
        let result = UncertaintyCalibrator.extractClarifyingQuestion(from: text)
        XCTAssertNotNil(result)
    }

    func testExtractsDoYouPrefer() {
        let text = "I can use either REST or GraphQL. Do you prefer one over the other?"
        let result = UncertaintyCalibrator.extractClarifyingQuestion(from: text)
        XCTAssertNotNil(result)
    }
}
