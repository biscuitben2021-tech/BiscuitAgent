import XCTest
@testable import Biscuits

final class MultiSessionUsageSummaryTests: XCTestCase {
    func testUsageSummaryAggregatesAssistantMessageMetadataOnly() {
        let conversation = Conversation(messages: [
            AssistantMessage(
                role: .user,
                text: "Do the thing",
                metadata: MessageMetadata(tokensUsed: 10, costUSD: 10)
            ),
            AssistantMessage(
                role: .assistant,
                text: "First pass",
                metadata: MessageMetadata(tokensUsed: 1_500, costUSD: 0.0042)
            ),
            AssistantMessage(
                role: .tool,
                text: "tool output",
                metadata: MessageMetadata(tokensUsed: 5_000, costUSD: 5)
            ),
            AssistantMessage(
                role: .assistant,
                text: "Second pass",
                metadata: MessageMetadata(tokensUsed: 500, costUSD: 0.02)
            )
        ])
        let session = MultiSession(conversation: conversation, title: "Worker")

        XCTAssertEqual(session.usageSummary.tokensUsed, 2_000)
        XCTAssertEqual(session.usageSummary.costUSD, 0.0242, accuracy: 0.000001)
        XCTAssertEqual(session.usageSummary.headerLabel, "$0.024 / 2.0k tok")
    }

    func testUsageSummaryFallsBackToTokenBreakdown() {
        let conversation = Conversation(messages: [
            AssistantMessage(
                role: .assistant,
                text: "Done",
                metadata: MessageMetadata(
                    inputTokens: 100,
                    outputTokens: 50,
                    cacheCreationInputTokens: 30,
                    cacheReadInputTokens: 20
                )
            )
        ])
        let session = MultiSession(conversation: conversation, title: "Worker")

        XCTAssertEqual(session.usageSummary.tokensUsed, 200)
        XCTAssertEqual(session.usageSummary.headerLabel, "200 tok")
    }

    func testEmptyUsageSummaryHidesHeaderPill() {
        let session = MultiSession(conversation: Conversation(), title: "Worker")

        XCTAssertFalse(session.usageSummary.hasUsage)
    }
}
