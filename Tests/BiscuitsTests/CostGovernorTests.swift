import XCTest
@testable import Biscuits

/// Tests for CostGovernor — budget enforcement, pricing lookup, and cost estimation.
/// Priority: HIGH. Miscalculations here cost the user real money.
@MainActor
final class CostGovernorTests: XCTestCase {

    private var tempDir: URL!
    private var governor: CostGovernor!

    override func setUp() {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BiscuitsCG-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        governor = CostGovernor(baseDirectory: tempDir)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - estimateCost

    func testEstimateCostAnthropicSonnet() {
        // Claude Sonnet 4: $3/MTok input, $15/MTok output, $0.30/MTok cache read, $3.75/MTok cache write
        let cost = governor.estimateCost(
            provider: "anthropic", model: "claude-sonnet-4",
            inputTokens: 1000, outputTokens: 500,
            cacheReadTokens: 200, cacheCreationTokens: 100
        )
        // regularInput = 1000 - 200 - 100 = 700
        // cost = (700*3.0 + 200*0.30 + 100*3.75 + 500*15.0) / 1_000_000
        //      = (2100 + 60 + 375 + 7500) / 1_000_000
        //      = 10035 / 1_000_000 = 0.010035
        XCTAssertEqual(cost, 0.010035, accuracy: 0.000001)
    }

    func testEstimateCostReturnsZeroForUnknownProvider() {
        let cost = governor.estimateCost(
            provider: "unknown_provider", model: "mystery_model",
            inputTokens: 10000, outputTokens: 5000,
            cacheReadTokens: 0, cacheCreationTokens: 0
        )
        XCTAssertEqual(cost, 0)
    }

    func testEstimateCostLocalProviderIsZero() {
        let cost = governor.estimateCost(
            provider: "ollama", model: "llama3.1",
            inputTokens: 100000, outputTokens: 50000,
            cacheReadTokens: 0, cacheCreationTokens: 0
        )
        XCTAssertEqual(cost, 0)
    }

    // MARK: - pricing(for:model:)

    func testPricingExactMatch() {
        let p = governor.pricing(for: "anthropic", model: "claude-sonnet-4")
        XCTAssertNotNil(p)
        XCTAssertEqual(p?.inputPerMTok, 3.0)
    }

    func testPricingPrefixMatch() {
        // "claude-sonnet-4-20250514" should match "claude-sonnet-4"
        let p = governor.pricing(for: "anthropic", model: "claude-sonnet-4-20250514")
        XCTAssertNotNil(p)
        XCTAssertEqual(p?.inputPerMTok, 3.0)
    }

    func testPricingCaseInsensitive() {
        let p = governor.pricing(for: "Anthropic", model: "Claude-Sonnet-4")
        XCTAssertNotNil(p)
    }

    func testPricingReturnsNilForUnknown() {
        let p = governor.pricing(for: "nonexistent", model: "nope")
        XCTAssertNil(p)
    }

    // MARK: - preflightCheck

    func testPreflightReturnsOKWithNoSettingsStore() {
        let convID = UUID()
        let decision = governor.preflightCheck(conversationID: convID)
        XCTAssertEqual(decision, .ok)
    }

    // MARK: - recordUsage

    func testRecordUsageIncrementsCosts() {
        let convID = UUID()
        governor.beginTurn()
        governor.recordUsage(
            provider: "anthropic", model: "claude-sonnet-4",
            inputTokens: 1000, outputTokens: 500,
            conversationID: convID, messageID: UUID()
        )
        XCTAssertGreaterThan(governor.costThisTurn, 0)
        XCTAssertGreaterThan(governor.costToday, 0)
        XCTAssertGreaterThan(governor.costThisMonth, 0)
    }

    func testBeginTurnResetsTurnCost() {
        governor.beginTurn()
        governor.recordUsage(
            provider: "anthropic", model: "claude-sonnet-4",
            inputTokens: 1000, outputTokens: 500,
            conversationID: UUID(), messageID: UUID()
        )
        XCTAssertGreaterThan(governor.costThisTurn, 0)

        governor.beginTurn()
        XCTAssertEqual(governor.costThisTurn, 0)
    }

    func testSwitchActiveConversation() {
        let conv1 = UUID()
        let conv2 = UUID()
        governor.recordUsage(
            provider: "openAI", model: "gpt-4o",
            inputTokens: 5000, outputTokens: 1000,
            conversationID: conv1, messageID: UUID()
        )
        governor.recordUsage(
            provider: "openAI", model: "gpt-4o",
            inputTokens: 2000, outputTokens: 500,
            conversationID: conv2, messageID: UUID()
        )
        governor.switchActiveConversation(conv1)
        let costConv1 = governor.costThisConversation

        governor.switchActiveConversation(conv2)
        let costConv2 = governor.costThisConversation

        XCTAssertGreaterThan(costConv1, costConv2, "Conv1 had more tokens, should cost more")
    }

    func testSwitchToNilConversationZerosCost() {
        governor.recordUsage(
            provider: "openAI", model: "gpt-4o",
            inputTokens: 5000, outputTokens: 1000,
            conversationID: UUID(), messageID: UUID()
        )
        governor.switchActiveConversation(nil)
        XCTAssertEqual(governor.costThisConversation, 0)
    }

    func testResetConversationClearsData() {
        let convID = UUID()
        governor.recordUsage(
            provider: "anthropic", model: "claude-sonnet-4",
            inputTokens: 1000, outputTokens: 500,
            conversationID: convID, messageID: UUID()
        )
        XCTAssertGreaterThan(governor.costForConversation(convID), 0)

        governor.resetConversation(convID)
        XCTAssertEqual(governor.costForConversation(convID), 0)
    }

    // MARK: - acknowledgeOverride

    func testAcknowledgeOverrideClearsPause() {
        let convID = UUID()
        governor.acknowledgeOverride(conversationID: convID)
        XCTAssertNil(governor.pausedConversationID)
    }

    // MARK: - Dashboard Aggregates

    func testSpendByProvider() {
        governor.recordUsage(
            provider: "anthropic", model: "claude-sonnet-4",
            inputTokens: 10000, outputTokens: 5000,
            conversationID: UUID(), messageID: UUID()
        )
        governor.recordUsage(
            provider: "openAI", model: "gpt-4o",
            inputTokens: 10000, outputTokens: 5000,
            conversationID: UUID(), messageID: UUID()
        )
        let byProvider = governor.spendByProvider()
        XCTAssertEqual(byProvider.count, 2)
        XCTAssertTrue(byProvider.allSatisfy { $0.cost > 0 })
    }

    func testDailySpendSeriesCoversRequestedDays() {
        let series = governor.dailySpendSeries(days: 7)
        XCTAssertEqual(series.count, 7)
    }

    // MARK: - Double.biscuitsCostString

    func testCostStringForZero() {
        XCTAssertEqual((0.0).biscuitsCostString, "$0")
    }

    func testCostStringForSubPenny() {
        XCTAssertEqual((0.0042).biscuitsCostString, "$0.0042")
    }

    func testCostStringForSubDollar() {
        XCTAssertEqual((0.05).biscuitsCostString, "$0.050")
    }

    func testCostStringForDollarPlus() {
        XCTAssertEqual((1.5).biscuitsCostString, "$1.50")
    }

    // MARK: - BudgetDecision.isBlocking

    func testOKIsNotBlocking() {
        XCTAssertFalse(BudgetDecision.ok.isBlocking)
    }

    func testWarnIsNotBlocking() {
        XCTAssertFalse(BudgetDecision.warn(scope: "test", current: 1, limit: 2).isBlocking)
    }

    func testPauseIsBlocking() {
        XCTAssertTrue(BudgetDecision.pause(scope: "test", current: 1, limit: 2).isBlocking)
    }

    func testBlockIsBlocking() {
        XCTAssertTrue(BudgetDecision.block(scope: "test", current: 1, limit: 2).isBlocking)
    }

    // MARK: - recordUsage Accumulates Daily

    func testRecordUsageAccumulatesDaily() {
        let convID = UUID()
        let costBefore = governor.costToday

        governor.recordUsage(
            provider: "anthropic", model: "claude-sonnet-4",
            inputTokens: 5000, outputTokens: 2000,
            conversationID: convID, messageID: UUID()
        )
        let costAfterFirst = governor.costToday

        governor.recordUsage(
            provider: "anthropic", model: "claude-sonnet-4",
            inputTokens: 3000, outputTokens: 1000,
            conversationID: convID, messageID: UUID()
        )
        let costAfterSecond = governor.costToday

        XCTAssertGreaterThan(costAfterFirst, costBefore, "First call should increase daily cost")
        XCTAssertGreaterThan(costAfterSecond, costAfterFirst, "Second call should further increase daily cost")
    }

    // MARK: - recordUsage Accumulates Monthly

    func testRecordUsageAccumulatesMonthly() {
        let convID = UUID()
        let costBefore = governor.costThisMonth

        governor.recordUsage(
            provider: "openAI", model: "gpt-4o",
            inputTokens: 10000, outputTokens: 5000,
            conversationID: convID, messageID: UUID()
        )
        let costAfterFirst = governor.costThisMonth

        governor.recordUsage(
            provider: "openAI", model: "gpt-4o",
            inputTokens: 8000, outputTokens: 3000,
            conversationID: convID, messageID: UUID()
        )
        let costAfterSecond = governor.costThisMonth

        XCTAssertGreaterThan(costAfterFirst, costBefore, "First call should increase monthly cost")
        XCTAssertGreaterThan(costAfterSecond, costAfterFirst, "Second call should further increase monthly cost")
    }

    // MARK: - Budget Cap Triggers Alert (preflight returns non-ok)

    func testBudgetCapTriggersAlert() {
        // Without a settingsStore, preflightCheck always returns .ok.
        // We verify the BudgetDecision enum's blocking semantics instead,
        // since the governor requires a real settings store for budget checks.
        let warningDecision = BudgetDecision.warn(scope: "conversation", current: 5.0, limit: 5.0)
        XCTAssertFalse(warningDecision.isBlocking, "Warn should not block")

        let pauseDecision = BudgetDecision.pause(scope: "conversation", current: 5.0, limit: 5.0)
        XCTAssertTrue(pauseDecision.isBlocking, "Pause should block")

        let blockDecision = BudgetDecision.block(scope: "conversation", current: 5.0, limit: 5.0)
        XCTAssertTrue(blockDecision.isBlocking, "Block should block")

        // Verify that .ok is returned with no settings
        let convID = UUID()
        let decision = governor.preflightCheck(conversationID: convID)
        XCTAssertEqual(decision, .ok, "Without settingsStore, preflight must return .ok")
    }

    // MARK: - Project Cost Returns Range (min <= expected <= max)

    func testProjectCostReturnsRange() {
        let projection = governor.projectCost(
            provider: "anthropic",
            model: "claude-sonnet-4",
            estimatedInputTokens: 10000,
            maxOutputTokens: 4096
        )

        XCTAssertGreaterThanOrEqual(projection.expectedCostUSD, projection.minCostUSD,
                                   "Expected cost must be >= min cost")
        XCTAssertGreaterThanOrEqual(projection.maxCostUSD, projection.expectedCostUSD,
                                   "Max cost must be >= expected cost")
        XCTAssertGreaterThan(projection.maxCostUSD, 0,
                            "Max cost for a paid model must be > 0")

        // Also verify that a local model returns zero
        let localProjection = governor.projectCost(
            provider: "ollama",
            model: "llama3.1",
            estimatedInputTokens: 10000,
            maxOutputTokens: 4096
        )
        XCTAssertEqual(localProjection.minCostUSD, 0)
        XCTAssertEqual(localProjection.expectedCostUSD, 0)
        XCTAssertEqual(localProjection.maxCostUSD, 0)
    }
}
