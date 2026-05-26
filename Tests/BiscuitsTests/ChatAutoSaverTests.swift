import XCTest
@testable import Biscuits

final class ChatAutoSaverTests: XCTestCase {

    func testSlugifyProducesReadableFilesystemSafeNames() {
        XCTAssertEqual(ChatAutoSaver.slugify("Debug / API: token?"), "Debug_API_token")
        XCTAssertEqual(ChatAutoSaver.slugify(""), "conversation")
        XCTAssertEqual(
            ChatAutoSaver.slugify(String(repeating: "a", count: 80)).count,
            60
        )
    }

    func testRenderMarkdownIncludesRolesToolCallsResultsAndAttachments() {
        let toolCall = ToolCall(
            id: "call-1",
            name: "files_read",
            arguments: ["path": .string("README.md")]
        )
        let message = AssistantMessage(
            role: .assistant,
            text: "Reading it now.",
            toolCalls: [toolCall],
            metadata: MessageMetadata(imageAttachments: [
                ImageAttachment(path: "/tmp/screenshot.png", altText: "Screenshot")
            ])
        )
        let result = AssistantMessage(
            role: .tool,
            text: "file body",
            toolResult: ToolResultPayload(toolCallID: "call-1", content: "file body")
        )
        let conversation = Conversation(
            title: "Markdown test",
            messages: [
                AssistantMessage(role: .user, text: "Open README"),
                message,
                result
            ]
        )

        let markdown = ChatAutoSaver.renderMarkdown(conversation)

        XCTAssertTrue(markdown.contains("# Markdown test"))
        XCTAssertTrue(markdown.contains("## User"))
        XCTAssertTrue(markdown.contains("## Assistant"))
        XCTAssertTrue(markdown.contains("`files_read(path: README.md)`"))
        XCTAssertTrue(markdown.contains("**Tool result:**"))
        XCTAssertTrue(markdown.contains("![Screenshot](/tmp/screenshot.png)"))
    }

    func testRedactCredentialsGatedToolOutputAndAssistantEchoes() {
        let rawSecret = "sk-live-secret-token"
        let credentialCall = ToolCall(
            id: "secret-call",
            name: "credentials_read",
            arguments: ["name": .string("prod_api_key")]
        )
        let conversation = Conversation(
            messages: [
                AssistantMessage(
                    role: .assistant,
                    text: "I will read it.",
                    toolCalls: [credentialCall]
                ),
                AssistantMessage(
                    role: .tool,
                    text: rawSecret,
                    toolResult: ToolResultPayload(toolCallID: "secret-call", content: rawSecret)
                ),
                AssistantMessage(
                    role: .assistant,
                    text: "The token is \(rawSecret)"
                )
            ]
        )

        let redacted = ChatAutoSaver.redactCredentialsGated(conversation)
        let markdown = ChatAutoSaver.renderMarkdown(redacted)
        let json = String(
            data: try! BiscuitsStorage.makeEncoder().encode(redacted),
            encoding: .utf8
        )!

        XCTAssertEqual(redacted.messages[0].toolCalls?.first?.name, "credentials_read")
        XCTAssertEqual(redacted.messages[0].toolCalls?.first?.arguments, [:])
        XCTAssertFalse(markdown.contains(rawSecret))
        XCTAssertFalse(json.contains(rawSecret))
        XCTAssertTrue(redacted.messages[1].text.lowercased().contains("redacted"))
        XCTAssertTrue(redacted.messages[1].toolResult?.content.lowercased().contains("redacted") == true)
        XCTAssertTrue(redacted.messages[2].text.lowercased().contains("redacted"))
    }

    func testRedactScrubsSensitiveNonCredentialToolOutput() {
        let call = ToolCall(id: "read-call", name: "files_read", arguments: ["path": .string("notes.txt")])
        let conversation = Conversation(
            messages: [
                AssistantMessage(role: .assistant, text: "Reading", toolCalls: [call]),
                AssistantMessage(
                    role: .tool,
                    text: "password appears in regular file text",
                    toolResult: ToolResultPayload(toolCallID: "read-call", content: "password appears in regular file text")
                )
            ]
        )

        let redacted = ChatAutoSaver.redactCredentialsGated(conversation)

        XCTAssertEqual(redacted.messages[0].toolCalls?.first?.arguments["path"], .string("notes.txt"))
        XCTAssertTrue(redacted.messages[1].text.lowercased().contains("redacted"))
        XCTAssertTrue(redacted.messages[1].toolResult?.content.lowercased().contains("redacted") == true)
    }

    func testRedactScrubsNestedNonGatedToolArgumentsThroughRedactor() {
        let rawToken = "sk-proj-abcdefghijklmnopqrstuvwxyz123456"
        let call = ToolCall(
            id: "fetch-call",
            name: "web_fetch",
            arguments: [
                "url": .string("https://user:pass@example.com/data?api_key=\(rawToken)"),
                "headers": .object([
                    "Authorization": .string("Bearer \(rawToken)"),
                    "nested": .array([.string(rawToken)])
                ])
            ]
        )
        let conversation = Conversation(
            messages: [AssistantMessage(role: .assistant, text: "Fetching", toolCalls: [call])]
        )

        let redacted = ChatAutoSaver.redactCredentialsGated(conversation)
        let rendered = ChatAutoSaver.renderMarkdown(redacted)

        XCTAssertFalse(rendered.contains(rawToken))
        XCTAssertFalse(rendered.contains("user:pass@"))
        XCTAssertTrue(rendered.contains("[REDACTED"))
    }

    func testShouldPersistRejectsPrivateAutosaveConversations() {
        let registeredPrivateID = UUID()
        PrivacyRegistry.shared.register(registeredPrivateID, privacy: .incognito)
        defer { PrivacyRegistry.shared.unregister(registeredPrivateID) }

        XCTAssertFalse(ChatAutoSaver.shouldPersist(Conversation(
            privacy: .ephemeral
        )))
        XCTAssertFalse(ChatAutoSaver.shouldPersist(Conversation(
            messages: [AssistantMessage(role: .user, text: "secret")],
            privacy: .ephemeral
        )))
        XCTAssertFalse(ChatAutoSaver.shouldPersist(Conversation(
            messages: [AssistantMessage(role: .user, text: "secret")],
            privacy: .incognito
        )))
        XCTAssertFalse(ChatAutoSaver.shouldPersist(Conversation(
            id: registeredPrivateID,
            messages: [AssistantMessage(role: .user, text: "secret")]
        )))
        XCTAssertTrue(ChatAutoSaver.shouldPersist(Conversation(
            messages: [AssistantMessage(role: .user, text: "normal")]
        )))
    }
}
