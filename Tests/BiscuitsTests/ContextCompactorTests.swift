import XCTest
@testable import Biscuits

@MainActor
final class ContextCompactorTests: XCTestCase {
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

    func testRestoreReplacesSummaryPlaceholderWithOriginalMessages() async {
        let original = [
            AssistantMessage(role: .user, text: "Original user ask"),
            AssistantMessage(role: .assistant, text: "Original answer")
        ]
        let segment = CompactedSegment(summary: "Earlier turn summary", originalMessages: original)
        let recent = AssistantMessage(role: .user, text: "Recent follow-up")
        var conversation = Conversation(
            messages: [
                AssistantMessage(role: .user, text: "\(ContextCompactor.summaryTag)\nEarlier turn summary"),
                recent
            ],
            compactedHistory: [segment]
        )
        let compactor = ContextCompactor()
        compactor.conversationStore = conversationStore

        let restored = await compactor.restore(segmentID: segment.id, in: &conversation)

        XCTAssertTrue(restored)
        XCTAssertEqual(conversation.messages, original + [recent])
        XCTAssertNil(conversation.compactedHistory)
    }

    func testRestorePrependsOriginalMessagesWhenSummaryPlaceholderIsMissing() async {
        let original = [AssistantMessage(role: .user, text: "Lost older prompt")]
        let segment = CompactedSegment(summary: "Summary", originalMessages: original)
        let recent = AssistantMessage(role: .assistant, text: "Current answer")
        var conversation = Conversation(messages: [recent], compactedHistory: [segment])
        let compactor = ContextCompactor()
        compactor.conversationStore = conversationStore

        let restored = await compactor.restore(segmentID: segment.id, in: &conversation)

        XCTAssertTrue(restored)
        XCTAssertEqual(conversation.messages, original + [recent])
        XCTAssertNil(conversation.compactedHistory)
    }

    func testRestoreReturnsFalseForUnknownSegment() async {
        let segment = CompactedSegment(summary: "Summary", originalMessages: [
            AssistantMessage(role: .user, text: "Old")
        ])
        var conversation = Conversation(
            messages: [AssistantMessage(role: .user, text: "Current")],
            compactedHistory: [segment]
        )
        let before = conversation
        let compactor = ContextCompactor()
        compactor.conversationStore = conversationStore

        let restored = await compactor.restore(segmentID: UUID(), in: &conversation)

        XCTAssertFalse(restored)
        XCTAssertEqual(conversation, before)
    }

    func testCompactIfNeededDoesNotCompactWhenBudgetInvalidOrServiceMissing() async {
        let settings = BiscuitsSettingsStore(baseDirectory: tempDir)
        settings.settings.compactionMode = .conservative
        settings.settings.compactionThreshold = 0.5
        var conversation = Conversation(messages: (0..<20).map {
            AssistantMessage(role: $0.isMultiple(of: 2) ? .user : .assistant, text: "message \($0)")
        })
        let before = conversation
        let compactor = ContextCompactor()
        compactor.settingsStore = settings
        compactor.conversationStore = conversationStore

        let invalidBudgetCompacted = await compactor.compactIfNeeded(&conversation, sessionTokens: 1_000, budget: 0)
        XCTAssertFalse(invalidBudgetCompacted)
        XCTAssertEqual(conversation, before)

        let missingServiceCompacted = await compactor.compactIfNeeded(&conversation, sessionTokens: 1_000, budget: 100)
        XCTAssertFalse(missingServiceCompacted)
        XCTAssertEqual(conversation, before)
    }
}
