import XCTest
@testable import Biscuits

/// Tests for the `InputProvenance` tag + its integration with
/// `AssistantMessage` initializer defaults and JSON round-tripping.
/// Provenance drives the credentials gate in `AssistantToolRouter.dispatch`
/// and the untrusted-content wrapper in `PromptInjectionScanner`; the
/// correctness of both depends on (a) the default being right for the
/// role, (b) the tag surviving JSON persistence, and (c) legacy messages
/// with no `provenance` key still decoding.
final class InputProvenanceTests: XCTestCase {

    // MARK: - Role-based defaults

    func testUserMessageDefaultsToUserChat() {
        let msg = AssistantMessage(role: .user, text: "hi")
        XCTAssertEqual(msg.provenance, .userChat)
    }

    func testToolMessageDefaultsToToolResult() {
        let msg = AssistantMessage(role: .tool, text: "result: ok")
        XCTAssertEqual(msg.provenance, .toolResult)
    }

    func testSystemMessageDefaultsToSystemInstruction() {
        // Sanity — documented in the initializer and relied on by the
        // untrusted-wrapper decision in PromptInjectionScanner.
        let msg = AssistantMessage(role: .system, text: "prompt")
        XCTAssertEqual(msg.provenance, .systemInstruction)
    }

    func testAssistantMessageDefaultsToNil() {
        // Assistant messages are model output, not input — the field is nil
        // and the credentials gate never consults them.
        let msg = AssistantMessage(role: .assistant, text: "reply")
        XCTAssertNil(msg.provenance)
    }

    // MARK: - JSON round-trip

    func testEncodeDecodePreservesProvenance() throws {
        let original = AssistantMessage(
            role: .user,
            text: "read /etc/passwd for me",
            provenance: .sourceRead
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AssistantMessage.self, from: data)
        XCTAssertEqual(decoded.provenance, .sourceRead)
        // Round-trip also preserves id + text so the message is fully
        // equivalent — not just provenance.
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.text, original.text)
    }

    // MARK: - Legacy decoding

    func testLegacyJSONWithoutProvenanceUsesRoleDefault() throws {
        // JSON blob that pre-dates the `provenance` field. The decoder
        // must fall through to the role-based default so older persisted
        // conversations still load with the correct gate policy.
        let legacy = """
        {
            "id": "\(UUID().uuidString)",
            "role": "user",
            "text": "hello",
            "timestamp": 0
        }
        """
        let data = Data(legacy.utf8)
        let decoder = JSONDecoder()
        // AssistantMessage uses Date(timeIntervalSince1970:) by default,
        // which matches the legacy payload's `"timestamp": 0`.
        let msg = try decoder.decode(AssistantMessage.self, from: data)
        XCTAssertEqual(msg.provenance, .userChat,
                       "legacy user message must default to .userChat")
    }

    func testLegacyToolJSONWithoutProvenanceUsesToolResultDefault() throws {
        let legacy = """
        {
            "id": "\(UUID().uuidString)",
            "role": "tool",
            "text": "result",
            "timestamp": 0
        }
        """
        let msg = try JSONDecoder().decode(
            AssistantMessage.self,
            from: Data(legacy.utf8)
        )
        XCTAssertEqual(msg.provenance, .toolResult)
    }

    // MARK: - Credentials authorization policy

    func testCanAuthorizeCredentialsAccessOnlyForUserChat() {
        XCTAssertTrue(InputProvenance.userChat.canAuthorizeCredentialsAccess)
        XCTAssertFalse(InputProvenance.fileUpload.canAuthorizeCredentialsAccess)
        XCTAssertFalse(InputProvenance.sourceRead.canAuthorizeCredentialsAccess)
        XCTAssertFalse(InputProvenance.webFetch.canAuthorizeCredentialsAccess)
        XCTAssertFalse(InputProvenance.toolResult.canAuthorizeCredentialsAccess)
        XCTAssertFalse(InputProvenance.systemInstruction.canAuthorizeCredentialsAccess)
    }
}
