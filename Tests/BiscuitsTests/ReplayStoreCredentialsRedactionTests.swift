import XCTest
@testable import Biscuits

/// Tests for credentials-gated redaction inside `ReplaySnapshotBuilder`.
///
/// The recent fix (audit 15, CRITICAL) scrubs credentials-gated tool output
/// from BOTH `recordedToolCalls[].result.content` AND
/// `conversationAfter.messages[].toolResult.content` — the prior implementation
/// only redacted the dedicated ledger, leaving the parallel `Conversation`
/// copy as a plaintext on-disk leak of the decrypted vault payload.
@MainActor
final class ReplayStoreCredentialsRedactionTests: XCTestCase {

    private func emptyContext() -> ReplayContext {
        ReplayContext(
            activePersonaID: nil,
            activePersonaName: nil,
            activeCollaborationAgentID: nil,
            activeCollaborationAgentName: nil,
            soulContent: nil,
            memoriesContent: nil,
            toolNames: [],
            toolCatalogHash: "0",
            toolDefinitionsJSON: [],
            sanitizedSettings: BiscuitsSettings()
        )
    }

    // MARK: - recordedToolCalls redaction

    func testCredentialsReadResultRedactedInRecordedToolCalls() {
        let builder = ReplaySnapshotBuilder(
            conversationID: UUID(),
            userMessage: "what's my openai key",
            conversationBefore: Conversation(messages: []),
            context: emptyContext()
        )
        let call = ToolCall(id: "tc-1", name: "credentials_read",
                            arguments: ["name": .string("openai")])
        let secret = ToolResultPayload(
            toolCallID: "tc-1",
            content: "sk-live-DO-NOT-LEAK-7c3a92...",
            isError: false
        )
        builder.recordToolCall(call: call, result: secret, durationMs: 1.0)

        let snapshot = builder.finalize(conversationAfter: Conversation(messages: []))

        XCTAssertEqual(snapshot.recordedToolCalls.count, 1)
        let recorded = snapshot.recordedToolCalls[0]
        XCTAssertFalse(
            recorded.result.content.contains("sk-live"),
            "raw secret must not appear in recorded tool call"
        )
        XCTAssertTrue(
            recorded.result.content.contains("REDACTED"),
            "recorded tool call must carry a redaction placeholder"
        )
        // Tool-call args + identifiers preserved.
        XCTAssertEqual(recorded.call.name, "credentials_read")
        XCTAssertEqual(recorded.result.toolCallID, "tc-1")
    }

    func testHistoryReadRedactedInRecordedToolCalls() {
        let builder = ReplaySnapshotBuilder(
            conversationID: UUID(),
            userMessage: "search past chat for 'address'",
            conversationBefore: Conversation(messages: []),
            context: emptyContext()
        )
        let call = ToolCall(id: "tc-2", name: "history_read",
                            arguments: ["q": .string("address")])
        let result = ToolResultPayload(
            toolCallID: "tc-2",
            content: "decrypted past chat mentioning the user's home address",
            isError: false
        )
        builder.recordToolCall(call: call, result: result, durationMs: 1.0)

        let snapshot = builder.finalize(conversationAfter: Conversation(messages: []))
        XCTAssertTrue(snapshot.recordedToolCalls[0].result.content.contains("REDACTED"))
        XCTAssertFalse(snapshot.recordedToolCalls[0].result.content.contains("home address"))
    }

    // MARK: - conversationAfter redaction (the fix)

    func testConversationAfterToolMessageAlsoRedacted() {
        let builder = ReplaySnapshotBuilder(
            conversationID: UUID(),
            userMessage: "reveal",
            conversationBefore: Conversation(messages: []),
            context: emptyContext()
        )

        // 1. Record the credentials_read tool call so the builder knows
        //    which tool-call IDs to scrub from the conversation.
        let call = ToolCall(id: "tc-A", name: "credentials_read",
                            arguments: ["name": .string("k")])
        let secret = ToolResultPayload(
            toolCallID: "tc-A",
            content: "PLAINTEXT-VAULT-SECRET",
            isError: false
        )
        builder.recordToolCall(call: call, result: secret, durationMs: 1.0)

        // 2. Construct a conversationAfter that includes a tool-role message
        //    whose toolResult.toolCallID matches the gated call.
        let toolMsg = AssistantMessage(
            id: UUID(),
            role: .tool,
            text: "PLAINTEXT-VAULT-SECRET",
            toolCalls: nil,
            toolResult: secret,
            timestamp: Date(),
            metadata: nil
        )
        let convo = Conversation(messages: [toolMsg])

        let snapshot = builder.finalize(conversationAfter: convo)

        // Both copies of the secret must be redacted.
        XCTAssertEqual(snapshot.conversationAfter.messages.count, 1)
        let scrubbed = snapshot.conversationAfter.messages[0]
        XCTAssertFalse(scrubbed.text.contains("PLAINTEXT-VAULT-SECRET"),
                       "tool message text must be scrubbed in conversationAfter")
        XCTAssertFalse(scrubbed.toolResult?.content.contains("PLAINTEXT-VAULT-SECRET") ?? true,
                       "tool message toolResult.content must be scrubbed in conversationAfter")
        XCTAssertTrue(scrubbed.text.contains("REDACTED"))
        // Critical preservation properties: id, toolCallID, role.
        XCTAssertEqual(scrubbed.id, toolMsg.id,
                       "message id must survive scrub (replay determinism)")
        XCTAssertEqual(scrubbed.toolResult?.toolCallID, "tc-A")
        XCTAssertEqual(scrubbed.role, .tool)
    }

    func testNonGatedToolMessageInConversationAfterIsUntouched() {
        let builder = ReplaySnapshotBuilder(
            conversationID: UUID(),
            userMessage: "read file",
            conversationBefore: Conversation(messages: []),
            context: emptyContext()
        )
        // Non-gated tool — should round-trip untouched.
        let filesResult = ToolResultPayload(
            toolCallID: "tc-files",
            content: "file contents here",
            isError: false
        )
        builder.recordToolCall(
            call: ToolCall(id: "tc-files", name: "files_read",
                           arguments: ["path": .string("/root/x")]),
            result: filesResult,
            durationMs: 1.0
        )
        let toolMsg = AssistantMessage(
            id: UUID(),
            role: .tool,
            text: "file contents here",
            toolCalls: nil,
            toolResult: filesResult,
            timestamp: Date(),
            metadata: nil
        )

        let snapshot = builder.finalize(
            conversationAfter: Conversation(messages: [toolMsg])
        )
        XCTAssertEqual(snapshot.conversationAfter.messages[0].text, "file contents here")
        XCTAssertEqual(snapshot.conversationAfter.messages[0].toolResult?.content,
                       "file contents here")
        // Recorded call is preserved verbatim.
        XCTAssertEqual(snapshot.recordedToolCalls[0].result.content, "file contents here")
    }

    // MARK: - Error payloads are NOT redacted

    func testErrorPayloadForCredentialsToolPassesThrough() {
        let builder = ReplaySnapshotBuilder(
            conversationID: UUID(),
            userMessage: "x",
            conversationBefore: Conversation(messages: []),
            context: emptyContext()
        )
        let err = ToolResultPayload(
            toolCallID: "tc-err",
            content: "credentials vault is locked",
            isError: true
        )
        builder.recordToolCall(
            call: ToolCall(id: "tc-err", name: "credentials_read",
                           arguments: [:]),
            result: err,
            durationMs: 1.0
        )

        let snapshot = builder.finalize(conversationAfter: Conversation(messages: []))
        // Error payloads aren't secret material — the redaction guard skips
        // them so the user can still see why a call failed.
        XCTAssertEqual(snapshot.recordedToolCalls[0].result.content, "credentials vault is locked")
        XCTAssertTrue(snapshot.recordedToolCalls[0].result.isError)
    }

    // MARK: - Settings sanitization

    func testSanitizedForReplayBlanksSensitiveFields() {
        var s = BiscuitsSettings()
        s.apiKey = "sk-secret"
        s.apiBaseURL = "https://my-private-host.invalid"
        s.googleClientID = "google-id"
        s.openAIClientID = "openai-id"
        s.specialInstructions = "instr"

        let sanitized = s.sanitizedForReplay()
        XCTAssertEqual(sanitized.apiKey, "")
        XCTAssertEqual(sanitized.apiBaseURL, "")
        XCTAssertEqual(sanitized.googleClientID, "")
        XCTAssertEqual(sanitized.openAIClientID, "")
        XCTAssertEqual(sanitized.specialInstructions, "")
    }

    // MARK: - Header derivation

    func testReplaySnapshotHeaderPreviewIsCappedAt80() {
        let userMsg = String(repeating: "A", count: 200)
        let snapshot = ReplaySnapshot(
            turnID: UUID(),
            conversationID: UUID(),
            createdAt: Date(),
            userMessage: userMsg,
            conversationBefore: Conversation(messages: []),
            conversationAfter: Conversation(messages: []),
            recordedToolCalls: [],
            finalAssistantMessage: nil,
            context: emptyContext(),
            durationMs: nil,
            inputTokens: nil,
            outputTokens: nil,
            note: nil
        )
        let header = ReplaySnapshotHeader(snapshot: snapshot)
        XCTAssertLessThanOrEqual(header.userMessagePreview.count, 81,
                                 "preview must cap at 80 chars plus an ellipsis")
        XCTAssertTrue(header.userMessagePreview.hasSuffix("…"))
    }
}
