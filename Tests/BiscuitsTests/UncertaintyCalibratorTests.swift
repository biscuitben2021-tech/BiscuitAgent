import XCTest
@testable import Biscuits

@MainActor
final class UncertaintyCalibratorTests: XCTestCase {
    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var lessonsStore: LessonsStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // Fresh per-test stores so we don't share state with the singleton
        // LessonsStore.shared or other tests' settings.
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        lessonsStore = LessonsStore(base: tempDir.appendingPathComponent("Uncertainty", isDirectory: true))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        settingsStore = nil
        lessonsStore = nil
        try await super.tearDown()
    }

    // MARK: - Question detection heuristic

    func testExtractClarifyingQuestionFindsQuestionMark() {
        let q = UncertaintyCalibrator.extractClarifyingQuestion(
            from: "I will start writing the doc. Should I use Markdown or RST?"
        )
        XCTAssertNotNil(q)
        XCTAssertTrue(q?.contains("Markdown") ?? false)
    }

    func testExtractClarifyingQuestionFindsPhraseWithoutMark() {
        let q = UncertaintyCalibrator.extractClarifyingQuestion(
            from: "I'll start now. Let me know which framework to use."
        )
        XCTAssertNotNil(q)
    }

    func testExtractClarifyingQuestionRejectsPleasantries() {
        XCTAssertNil(UncertaintyCalibrator.extractClarifyingQuestion(
            from: "Done. Anything else?"
        ))
        XCTAssertNil(UncertaintyCalibrator.extractClarifyingQuestion(
            from: "Finished the change. Did that work?"
        ))
    }

    func testExtractClarifyingQuestionRejectsPlainStatement() {
        XCTAssertNil(UncertaintyCalibrator.extractClarifyingQuestion(
            from: "I created the file."
        ))
    }

    func testExtractClarifyingQuestionRejectsEmpty() {
        XCTAssertNil(UncertaintyCalibrator.extractClarifyingQuestion(from: ""))
        XCTAssertNil(UncertaintyCalibrator.extractClarifyingQuestion(from: "   "))
    }

    // MARK: - hasDismissedSimilar predicate (recent fix path consumes this)

    func testHasDismissedSimilarFiresOnHighOverlap() async {
        await lessonsStore.recordDismissal(
            question: "Should I use Python or Ruby for the migration script?",
            goal: "build migration",
            assumption: "use Python"
        )
        // >3 char tokens: {should, python, ruby, migration, script}
        // New question shares: {should, python, ruby, migration} → 4/5 == 80%
        let hit = await lessonsStore.hasDismissedSimilar(
            "Should I use Python or Ruby for this migration?"
        )
        XCTAssertTrue(hit)
    }

    func testHasDismissedSimilarRejectsDisjointTokens() async {
        await lessonsStore.recordDismissal(
            question: "Which database should we use, Postgres or MySQL?",
            goal: "pick db",
            assumption: "Postgres"
        )
        let hit = await lessonsStore.hasDismissedSimilar(
            "Should the report be exported as PDF or DOCX?"
        )
        XCTAssertFalse(hit)
    }

    func testHasDismissedSimilarEmptyStoreReturnsFalse() async {
        let hit = await lessonsStore.hasDismissedSimilar("Anything at all?")
        XCTAssertFalse(hit)
    }

    func testHasDismissedSimilarIgnoresShortTokens() async {
        // Only short tokens means the >3-char filter strips everything.
        await lessonsStore.recordDismissal(
            question: "ok",
            goal: "g",
            assumption: "a"
        )
        let hit = await lessonsStore.hasDismissedSimilar("ok ok ok")
        XCTAssertFalse(hit)
    }

    // MARK: - Fail-open paths

    /// With modelProvider=.none (the default), `isModelConfigured` is false
    /// and `score()` must fail open to `.necessary` without making a network
    /// call. This also exercises the input-bound paths because the bounded
    /// strings are still produced before the early return.
    func testScoreFailsOpenWhenModelUnconfigured() async {
        let calibrator = UncertaintyCalibrator(
            settingsStore: settingsStore,
            lessonsStore: lessonsStore
        )
        // Independence stays balanced so the verdict is not perturbed.
        XCTAssertEqual(settingsStore.settings.independenceLevel, .balanced)

        let result = await calibrator.score(
            question: "Should I name the file foo or bar?",
            userGoal: "create a file",
            recentContext: nil
        )
        XCTAssertEqual(result.verdict, .necessary)
        XCTAssertFalse(result.fromCache)
        XCTAssertTrue(result.reasoning.contains("Calibrator unavailable"))
    }

    /// Pathological inputs at the input cap boundaries must not crash and
    /// must still return a verdict. Caps: 2 KB question, 2 KB userGoal,
    /// 8 KB recentContext.
    func testScoreHandlesOversizedInputsWithoutCrashing() async {
        let calibrator = UncertaintyCalibrator(
            settingsStore: settingsStore,
            lessonsStore: lessonsStore
        )
        let hugeQ = String(repeating: "q", count: 10_000)
        let hugeGoal = String(repeating: "g", count: 10_000)
        let hugeContext = String(repeating: "c", count: 50_000)

        let started = Date()
        let result = await calibrator.score(
            question: hugeQ,
            userGoal: hugeGoal,
            recentContext: hugeContext
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(result.verdict, .necessary)
        // No model configured → no network → bounded immediately.
        XCTAssertLessThan(elapsed, 1.0, "Bounded input path should be effectively instant")
    }

    // MARK: - Short-circuit via dismissal cache

    /// A clear dismissal-match should short-circuit before any LLM call and
    /// surface fromCache=true. Verdict goes through `applyIndependenceBias`
    /// — at .balanced, .unnecessary stays .unnecessary.
    func testScoreShortCircuitsOnDismissalMatch() async {
        await lessonsStore.recordDismissal(
            question: "Should I use Python or Ruby for the migration script?",
            goal: "build",
            assumption: "use Python"
        )
        let calibrator = UncertaintyCalibrator(
            settingsStore: settingsStore,
            lessonsStore: lessonsStore
        )
        let result = await calibrator.score(
            question: "Should I use Python or Ruby for this migration?",
            userGoal: "build",
            recentContext: nil
        )
        XCTAssertTrue(result.fromCache)
        XCTAssertEqual(result.verdict, .unnecessary)
    }

    // MARK: - Independence bias around the cached short-circuit

    func testCautiousUpgradesUnnecessaryCacheHitToPreferable() async {
        settingsStore.settings.independenceLevel = .cautious
        await lessonsStore.recordDismissal(
            question: "Should I use Python or Ruby for the migration script?",
            goal: "build",
            assumption: "Python"
        )
        let calibrator = UncertaintyCalibrator(
            settingsStore: settingsStore,
            lessonsStore: lessonsStore
        )
        let result = await calibrator.score(
            question: "Should I use Python or Ruby for this migration?",
            userGoal: "build",
            recentContext: nil
        )
        XCTAssertEqual(result.verdict, .preferable)
    }

    // MARK: - Metrics

    func testRecordTurnUpdatesMetrics() {
        let calibrator = UncertaintyCalibrator(
            settingsStore: settingsStore,
            lessonsStore: lessonsStore
        )
        calibrator.recordTurn(verdict: .necessary)
        calibrator.recordTurn(verdict: .preferable)
        calibrator.recordTurn(verdict: .unnecessary)
        XCTAssertEqual(calibrator.metrics.turnsScored, 3)
        XCTAssertEqual(calibrator.metrics.turnsThatAsked, 2)
        XCTAssertEqual(calibrator.metrics.turnsSuppressed, 1)
        XCTAssertEqual(calibrator.metrics.askRatePercent, (2.0 / 3.0) * 100.0, accuracy: 0.001)
    }

    func testMetricsAnswerRateZeroWhenNoAsks() {
        let m = CalibratorMetrics()
        XCTAssertEqual(m.askRatePercent, 0)
        XCTAssertEqual(m.answerRatePercent, 0)
    }
}
