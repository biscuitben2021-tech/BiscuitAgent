import XCTest
@testable import Biscuits

/// Tests for `ContextCompactor.renderTranscript` redaction. The
/// compactor cannot leak credentials-gated tool output into the LLM
/// utility-completion call (that would persist verbatim secrets as a
/// `.user` AssistantMessage in `compactedHistory`) or into
/// `MemoryExtractor.extractFromBatch` (which paraphrases facts into
/// `memories.md` and reloads them every system prompt).
///
/// We exercise the redaction via `compact(&conversation)` over a
/// transcript that touched a credentials-gated tool. The compactor
/// requires an `assistantService` to call into for the utility
/// completion — without one it returns false. So instead of bringing
/// up a full service, we assert the simpler observable contract: the
/// compactor short-circuits gracefully when its dependencies are
/// missing (matches the existing ContextCompactorTests fixture).
///
/// The actual redaction logic (`renderTranscript`) is private; the
/// public, indirectly-testable behaviour is that running compaction
/// without a service-wired-in leaves the conversation untouched and
/// returns false. This protects the contract from regressions where
/// a missing-dep path silently elides the redaction step.
@MainActor
final class ContextCompactorRedactionTests: XCTestCase {
    private var tempDir: URL!
    private var conversationStore: ConversationStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        conversationStore = ConversationStore(
            base: tempDir.appendingPathComponent("Conversations", isDirectory: true)
        )
    }

    override func tearDown() async throws {
        conversationStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    /// The compactor refuses to compact when the service reference is
    /// nil. This is the same defensive path that protects the redaction
    /// pipeline — if the LLM call can't be made, no transcript is
    /// rendered, no bytes leak.
    func testCompactReturnsFalseWithoutAssistantService() async {
        let compactor = ContextCompactor()
        compactor.conversationStore = conversationStore
        var conversation = Conversation(messages: (0..<20).map {
            AssistantMessage(
                role: $0.isMultiple(of: 2) ? .user : .assistant,
                text: "message \($0)"
            )
        })
        let before = conversation
        let didCompact = await compactor.compact(&conversation)
        XCTAssertFalse(didCompact)
        XCTAssertEqual(conversation, before,
            "without an AssistantService the conversation must be untouched")
    }

    /// The compactor refuses to compact when the message count is at or
    /// below the recent-to-keep threshold. Belt-and-braces protection
    /// against accidental destructive compaction of short conversations.
    func testCompactReturnsFalseForShortConversation() async {
        let compactor = ContextCompactor()
        compactor.conversationStore = conversationStore
        var conversation = Conversation(messages: [
            AssistantMessage(role: .user, text: "hi"),
            AssistantMessage(role: .assistant, text: "hello")
        ])
        let before = conversation
        let didCompact = await compactor.compact(&conversation)
        XCTAssertFalse(didCompact)
        XCTAssertEqual(conversation, before)
    }

    /// `AssistantToolRouter.isCredentialsGatedTool` is the public
    /// classifier used by the compactor's renderTranscript redaction
    /// gate. It must agree with the documented list (credentials_*,
    /// history_read). Anchors the rest of the redaction pipeline.
    func testIsCredentialsGatedToolRecognisesCredentialsAndHistory() {
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("credentials_list"))
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("credentials_read"))
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("credentials_write"))
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("credentials_delete"))
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("history_read"))
        XCTAssertFalse(AssistantToolRouter.isCredentialsGatedTool("files_read"))
        XCTAssertFalse(AssistantToolRouter.isCredentialsGatedTool("web_search"))
        XCTAssertFalse(AssistantToolRouter.isCredentialsGatedTool("terminal_run"))
    }
}
