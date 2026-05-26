import XCTest
@testable import Biscuits

/// Tests for the `TokenEstimator` helper. It replaces the naïve
/// `text.count / 4` heuristic with an `NLTokenizer`-driven word count times
/// the BPE-ratio 1.3, falling back to `max(1, text.count / 4)` for inputs
/// where the tokenizer reports zero words. Tests pin the contract:
///
///  - empty string → 0
///  - non-empty input → at least 1
///  - estimate grows monotonically with content length
///  - estimateMessage sums text + tool call args + tool result content
final class TokenEstimatorTests: XCTestCase {

    func testEmptyStringReturnsZero() {
        XCTAssertEqual(TokenEstimator.estimate(""), 0)
    }

    func testNonEmptyStringReturnsAtLeastOne() {
        // Even a single character must produce >= 1 (the spec's `max(1, ...)`
        // floor — callers use the count to gate routing decisions and a
        // zero would mis-classify a present-but-tiny payload as "no input").
        XCTAssertGreaterThanOrEqual(TokenEstimator.estimate("a"), 1)
        XCTAssertGreaterThanOrEqual(TokenEstimator.estimate("hi"), 1)
        XCTAssertGreaterThanOrEqual(TokenEstimator.estimate("hello world"), 1)
    }

    func testTokenEstimateGrowsWithContentLength() {
        let short = TokenEstimator.estimate("hello")
        let long  = TokenEstimator.estimate(
            "hello world, this is a much longer English sentence with many tokens to count"
        )
        XCTAssertGreaterThan(long, short)
    }

    func testEstimateMessageIncludesTextAndToolResult() {
        let textOnly = AssistantMessage(role: .user, text: "explain this codebase to me")
        let resultPayload = ToolResultPayload(
            toolCallID: "abc",
            content: "this is the tool result content from a search call",
            isError: false
        )
        let withResult = AssistantMessage(
            role: .tool, text: "", toolResult: resultPayload
        )
        // The estimator must add the tool-result content into the count, so a
        // tool-role message with a non-empty payload should report strictly
        // more tokens than its (empty) text would suggest.
        XCTAssertGreaterThan(TokenEstimator.estimateMessage(withResult), 0)
        // And a text-only message must report a non-zero token estimate.
        XCTAssertGreaterThan(TokenEstimator.estimateMessage(textOnly), 0)
    }

    func testEstimateMessageIncludesToolCalls() {
        let call = ToolCall(name: "files_read", arguments: [
            "path": .string("/Downloads/foo.md"),
            "max_bytes": .number(4096)
        ])
        let msg = AssistantMessage(
            role: .assistant, text: "Let me read the file.", toolCalls: [call]
        )
        // The body-text version is the floor; the with-call version must be
        // strictly larger because the call name + arg name + arg value are
        // each fed through `estimate(...)`.
        let textOnlyCount = TokenEstimator.estimate("Let me read the file.")
        XCTAssertGreaterThan(TokenEstimator.estimateMessage(msg), textOnlyCount)
    }
}
