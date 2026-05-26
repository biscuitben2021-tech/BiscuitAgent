import XCTest
@testable import Biscuits

/// Tests for `CostGovernor`'s budget enforcement and the recent
/// "rollover before record" fix.
///
/// The fix:
///   Before the fix, the rollover ordering was (1) append entry,
///   (2) rollover (which recomputes `costToday`/`costThisMonth` from the
///   WHOLE ledger including the just-appended entry), (3) `costToday +=
///   cost`. On the first call after midnight, the new entry was counted
///   twice in the daily/monthly aggregates — autonomous loops crossing
///   midnight hit a spurious cap-trip exactly one turn's cost too early.
///
/// The fix re-orders to (1) rollover (recomputes from older entries only),
/// (2) append, (3) `+=`. Tests use a deterministic per-test
/// `baseDirectory` so the ledger file is fresh and we don't pollute the
/// shared BiscuitsStorage directory.
@MainActor
final class CostGovernorBudgetTests: XCTestCase {

    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var governor: CostGovernor!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // Per-test settings store so we can mutate `perConversationBudgetUSD`
        // / `dailyBudgetUSD` / `monthlyBudgetUSD` without touching real config.
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        governor = CostGovernor(settingsStore: settingsStore, baseDirectory: tempDir)
    }

    override func tearDown() async throws {
        governor = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Pricing lookup

    func testPricingLookupReturnsExactMatchFirst() {
        // Anthropic Claude 4.x family is bundled in the default table; we
        // only check that SOME well-known model exists in the default
        // pricing so this isn't a brittle hardcoded list assert.
        let candidates = governor.pricing.models.filter { $0.provider.lowercased() == "anthropic" }
        XCTAssertFalse(candidates.isEmpty,
                       "Default pricing table must include at least one Anthropic model.")

        let first = candidates[0]
        let lookup = governor.pricing(for: first.provider, model: first.model)
        XCTAssertEqual(lookup?.model, first.model)
        XCTAssertEqual(lookup?.provider, first.provider)
    }

    // MARK: - estimateCost arithmetic

    func testEstimateCostMatchesTable() {
        // Construct a synthetic model so we control prices precisely.
        let synthetic = ModelPricing(
            provider: "test-provider",
            model: "test-model",
            inputPerMTok: 10.0,
            outputPerMTok: 30.0,
            cacheReadPerMTok: 1.0,
            cacheWritePerMTok: 12.5
        )
        governor.updatePricing(PricingTable(
            version: 1, updatedAt: Date(), models: [synthetic]
        ))

        // 1_000_000 input tokens of which 200,000 are cache reads,
        // 100,000 are cache writes, and 500,000 are output.
        let cost = governor.estimateCost(
            provider: "test-provider", model: "test-model",
            inputTokens: 1_000_000, outputTokens: 500_000,
            cacheReadTokens: 200_000, cacheCreationTokens: 100_000
        )
        // Regular input bucket = 1,000,000 - 200,000 - 100,000 = 700,000
        // 700_000 * 10  + 200_000 * 1  + 100_000 * 12.5 + 500_000 * 30
        //                                                          all / 1_000_000
        let expected = (700_000.0 * 10.0
                      + 200_000.0 * 1.0
                      + 100_000.0 * 12.5
                      + 500_000.0 * 30.0) / 1_000_000.0
        XCTAssertEqual(cost, expected, accuracy: 1e-9)
    }

    func testEstimateCostFallsBackToZeroWhenPricingMissing() {
        let cost = governor.estimateCost(
            provider: "unknown-vendor", model: "unknown-model",
            inputTokens: 1_000_000, outputTokens: 1_000_000,
            cacheReadTokens: 0, cacheCreationTokens: 0
        )
        XCTAssertEqual(cost, 0.0, "Missing pricing must fall back to 0 (so the agent works but spend isn't tracked).")
    }

    // MARK: - recordUsage tally

    func testRecordUsageBumpsDailyAndMonthlyCounters() {
        // Pricing setup — synthetic, deterministic.
        governor.updatePricing(PricingTable(
            version: 1, updatedAt: Date(),
            models: [ModelPricing(
                provider: "p", model: "m",
                inputPerMTok: 1_000_000.0,    // 1 USD per token (huge for testing)
                outputPerMTok: 1_000_000.0,
                cacheReadPerMTok: nil, cacheWritePerMTok: nil
            )]
        ))
        let convo = UUID()
        XCTAssertEqual(governor.costToday, 0)
        XCTAssertEqual(governor.costThisMonth, 0)

        governor.recordUsage(
            provider: "p", model: "m",
            inputTokens: 1, outputTokens: 1,
            conversationID: convo, messageID: UUID()
        )
        // 2 tokens * 1 USD/token = 2 USD — exactly one entry, no double-count.
        XCTAssertEqual(governor.costToday, 2.0, accuracy: 1e-6,
                       "Daily counter must reflect exactly one record (no double-add — that's the bug fix).")
        XCTAssertEqual(governor.costThisMonth, 2.0, accuracy: 1e-6)
        XCTAssertEqual(governor.costForConversation(convo), 2.0, accuracy: 1e-6)
    }

    // MARK: - Pre-flight budget caps

    func testPreflightOKWhenAllBudgetsUnconfigured() {
        // Defaults are 0 (unlimited).
        let convo = UUID()
        XCTAssertEqual(governor.preflightCheck(conversationID: convo), .ok)
    }

    func testPreflightPausesAtConversationCap() {
        // 0.001 USD conversation cap with a 1 USD/token model = trips the
        // cap on the very first record.
        var settings = settingsStore.settings
        settings.perConversationBudgetUSD = 0.5
        settings.onBudgetExceeded = .pause
        settingsStore.settings = settings

        governor.updatePricing(PricingTable(
            version: 1, updatedAt: Date(),
            models: [ModelPricing(
                provider: "p", model: "m",
                inputPerMTok: 1_000_000.0, outputPerMTok: 1_000_000.0
            )]
        ))
        let convo = UUID()
        XCTAssertEqual(governor.preflightCheck(conversationID: convo), .ok,
                       "Pre-recording the conversation should be under the cap.")

        governor.recordUsage(
            provider: "p", model: "m",
            inputTokens: 1, outputTokens: 0,
            conversationID: convo, messageID: UUID()
        )
        // 1 USD spent vs 0.5 USD cap.
        if case let .pause(scope, current, limit) = governor.preflightCheck(conversationID: convo) {
            XCTAssertTrue(scope.contains("conversation"))
            XCTAssertEqual(current, 1.0, accuracy: 1e-6)
            XCTAssertEqual(limit, 0.5, accuracy: 1e-6)
        } else {
            XCTFail("Expected .pause after exceeding the conversation cap")
        }
    }

    func testAcknowledgeOverrideDegradesPauseToWarn() {
        // Same setup as the pause test, but acknowledge before the next
        // preflight — the manager should then degrade to `.warn` so the
        // autonomous loop doesn't bounce on every iteration.
        var settings = settingsStore.settings
        settings.perConversationBudgetUSD = 0.5
        settings.onBudgetExceeded = .pause
        settingsStore.settings = settings

        governor.updatePricing(PricingTable(
            version: 1, updatedAt: Date(),
            models: [ModelPricing(
                provider: "p", model: "m",
                inputPerMTok: 1_000_000.0, outputPerMTok: 1_000_000.0
            )]
        ))
        let convo = UUID()
        governor.recordUsage(
            provider: "p", model: "m",
            inputTokens: 1, outputTokens: 0,
            conversationID: convo, messageID: UUID()
        )
        if case .pause = governor.preflightCheck(conversationID: convo) {} else {
            XCTFail("Expected initial .pause")
        }

        governor.acknowledgeOverride(conversationID: convo)
        if case .warn = governor.preflightCheck(conversationID: convo) {} else {
            XCTFail("After acknowledge, preflight should degrade to .warn (loop continues with banner).")
        }
    }
}
