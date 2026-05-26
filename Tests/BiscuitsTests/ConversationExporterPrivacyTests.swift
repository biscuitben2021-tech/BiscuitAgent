import XCTest
@testable import Biscuits

final class ConversationExporterPrivacyTests: XCTestCase {

    func testGatedToolResultsRedactBothTextAndPayloadInExports() async throws {
        let rawCookie = "session=short-cookie-value"
        let call = ToolCall(
            id: "browser-call",
            name: "browseruse_evaluate",
            arguments: ["script": .string("localStorage.getItem('token')")]
        )
        let conversation = Conversation(
            title: "Browser secrets",
            messages: [
                AssistantMessage(role: .assistant, text: "Checking the tab", toolCalls: [call]),
                AssistantMessage(
                    role: .tool,
                    text: rawCookie,
                    toolResult: ToolResultPayload(toolCallID: "browser-call", content: rawCookie)
                )
            ]
        )

        let scrubbed = ConversationExporter.scrubSensitiveContent(conversation)
        let markdown = String(
            data: try await ConversationExporter.render(conversation, as: .markdown),
            encoding: .utf8
        )!
        let json = String(
            data: try await ConversationExporter.render(conversation, as: .json),
            encoding: .utf8
        )!

        XCTAssertEqual(scrubbed.messages[0].toolCalls?.first?.arguments, [:])
        XCTAssertTrue(scrubbed.messages[1].text.lowercased().contains("redacted"))
        XCTAssertTrue(scrubbed.messages[1].toolResult?.content.lowercased().contains("redacted") == true)
        XCTAssertFalse(markdown.contains(rawCookie))
        XCTAssertFalse(json.contains(rawCookie))
        XCTAssertFalse(markdown.contains("localStorage.getItem"))
        XCTAssertFalse(json.contains("localStorage.getItem"))
    }

    func testNonGatedNestedToolArgumentsScrubTokenShapesInExports() async throws {
        let rawToken = "ghp_abcdefghijklmnopqrstuvwxyzABCDE1234567890"
        let rawReasoningToken = "sk-ant-abcdefghijklmnopqrstuvwxyz1234567890"
        let call = ToolCall(
            id: "http-call",
            name: "custom_http_request",
            arguments: [
                "headers": .object([
                    "Authorization": .string("Bearer \(rawToken)"),
                    "extra": .array([.string(rawToken)])
                ]),
                "url": .string("https://user:pass@example.com/api")
            ]
        )
        let conversation = Conversation(
            title: "HTTP request",
            messages: [AssistantMessage(
                role: .assistant,
                text: "Calling",
                toolCalls: [call],
                reasoningContent: "Use \(rawReasoningToken)"
            )]
        )

        let markdown = String(
            data: try await ConversationExporter.render(conversation, as: .markdown),
            encoding: .utf8
        )!
        let json = String(
            data: try await ConversationExporter.render(conversation, as: .json),
            encoding: .utf8
        )!

        XCTAssertFalse(markdown.contains(rawToken))
        XCTAssertFalse(json.contains(rawToken))
        XCTAssertFalse(json.contains(rawReasoningToken))
        XCTAssertFalse(markdown.contains("user:pass@"))
        XCTAssertFalse(json.contains("user:pass@"))
        XCTAssertTrue(markdown.contains("[REDACTED"))
        XCTAssertTrue(json.contains("[REDACTED"))
    }
}
