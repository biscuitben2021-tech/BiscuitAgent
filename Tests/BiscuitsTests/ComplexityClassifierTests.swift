import XCTest
@testable import Biscuits

/// Tests for `ComplexityClassifier` — the per-turn classifier that
/// drives the SystemPromptBuilder's context budget.
///
/// Current behaviour: `.trivial` is no longer returned (the regression
/// where soul.md / memories.md silently got dropped on borderline-
/// trivial messages caused identity drift). Autonomous mode →
/// `.complex`; everything else → `.standard`.
final class ComplexityClassifierTests: XCTestCase {

    func testNonAutonomousAlwaysStandard() {
        let conv = Conversation()
        // Wide variety of message shapes — none should land at .trivial
        // because the .trivial path was removed.
        let cases: [String] = [
            "hi",
            "what time is it",
            "thanks!",
            "ok",
            "Can you read the file at /home/foo and tell me what it contains?",
            ""
        ]
        for msg in cases {
            let result = ComplexityClassifier.classify(
                userMessage: msg, conversation: conv, autonomousMode: false
            )
            XCTAssertEqual(result, .standard,
                "non-autonomous turn for '\(msg)' should be .standard; got \(result)")
        }
    }

    func testAutonomousModeAlwaysComplex() {
        let conv = Conversation()
        let result = ComplexityClassifier.classify(
            userMessage: "hi", conversation: conv, autonomousMode: true
        )
        XCTAssertEqual(result, .complex,
            "autonomous mode must classify as .complex regardless of message")
    }

    func testRecentToolCallNamesCollectsFromLastNTurns() {
        let m1 = AssistantMessage(
            role: .assistant, text: "",
            toolCalls: [ToolCall(id: "a", name: "files_read", arguments: [:])]
        )
        let m2 = AssistantMessage(role: .user, text: "follow-up")
        let m3 = AssistantMessage(
            role: .assistant, text: "",
            toolCalls: [
                ToolCall(id: "b", name: "files_write", arguments: [:]),
                ToolCall(id: "c", name: "terminal_run", arguments: [:])
            ]
        )
        let conv = Conversation(messages: [m1, m2, m3])
        let names = ComplexityClassifier.recentToolCallNames(in: conv, lookback: 4)
        XCTAssertEqual(names, Set(["files_read", "files_write", "terminal_run"]))
    }

    func testRecentToolCallNamesRespectsLookback() {
        // 6 messages, 3 with tool calls. Lookback of 2 captures only the
        // last two messages — so only the tool calls in those messages.
        let toolMsg = { (name: String) in
            AssistantMessage(
                role: .assistant, text: "",
                toolCalls: [ToolCall(id: name, name: name, arguments: [:])]
            )
        }
        let messages: [AssistantMessage] = [
            toolMsg("first_tool"),
            AssistantMessage(role: .user, text: "x"),
            toolMsg("second_tool"),
            AssistantMessage(role: .user, text: "y"),
            AssistantMessage(role: .user, text: "z"),
            toolMsg("third_tool")
        ]
        let conv = Conversation(messages: messages)
        // Lookback 2: messages 4..5. Only `third_tool` has tool calls.
        let names = ComplexityClassifier.recentToolCallNames(in: conv, lookback: 2)
        XCTAssertEqual(names, Set(["third_tool"]))
    }

    func testRecentToolCallNamesEmptyWhenNoToolCalls() {
        let conv = Conversation(messages: [
            AssistantMessage(role: .user, text: "hi"),
            AssistantMessage(role: .assistant, text: "hello")
        ])
        let names = ComplexityClassifier.recentToolCallNames(in: conv)
        XCTAssertTrue(names.isEmpty)
    }
}
