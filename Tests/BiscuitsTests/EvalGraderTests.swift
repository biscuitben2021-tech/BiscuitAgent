import XCTest
@testable import Biscuits

/// Tests for `EvalGrader.parseVerdict` — the JSON / regex fallback chain
/// that converts a model's reply into a `(score, verdict)` pair. The
/// grader's `grade()` entry point requires a real `AssistantService` and a
/// live model call, so it is not exercised here; we focus on the pure
/// parsing surface which carries the majority of the logic and all of the
/// edge-case risk.
@MainActor
final class EvalGraderTests: XCTestCase {

    private var tempDir: URL!
    private var grader: EvalGrader!

    override func setUpWithError() throws {
        // Pin BiscuitsSettingsStore's on-disk surface into a throwaway dir
        // so the test never touches the real Application Support folder.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EvalGraderTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        let router = AssistantToolRouter(settingsStore: settingsStore)
        let assistantService = AssistantService(settingsStore: settingsStore, toolRouter: router)
        grader = EvalGrader(assistantService: assistantService)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        grader = nil
    }

    // MARK: - JSON path

    func testParseVerdictReadsJSONScoreAndVerdict() {
        let raw = "{\"score\": 8, \"verdict\": \"meets the rubric\"}"
        let v = grader.parseVerdict(raw)
        XCTAssertNotNil(v)
        XCTAssertEqual(v?.score, 8.0)
        XCTAssertEqual(v?.verdict, "meets the rubric")
    }

    func testParseVerdictAcceptsFloatScore() {
        let raw = "{\"score\": 7.5, \"verdict\": \"borderline\"}"
        let v = grader.parseVerdict(raw)
        XCTAssertEqual(v?.score, 7.5)
        XCTAssertEqual(v?.verdict, "borderline")
    }

    func testParseVerdictStripsMarkdownFences() {
        let raw = """
        ```json
        {"score": 9, "verdict": "very good"}
        ```
        """
        let v = grader.parseVerdict(raw)
        XCTAssertEqual(v?.score, 9.0)
        XCTAssertEqual(v?.verdict, "very good")
    }

    func testParseVerdictClampsOutOfRangeScores() {
        // Defensive clamp lives at the bottom of parseVerdict — must hold
        // for both directions.
        let high = grader.parseVerdict("{\"score\": 99, \"verdict\": \"x\"}")
        XCTAssertEqual(high?.score, 10.0, "Scores above 10 must clamp to 10")
        let low = grader.parseVerdict("{\"score\": -5, \"verdict\": \"x\"}")
        XCTAssertEqual(low?.score, 0.0, "Scores below 0 must clamp to 0")
    }

    // MARK: - Regex fallback

    func testParseVerdictFallsBackToScoreLineRegex() {
        // The model ignored the JSON contract and replied in prose. The
        // grader must still recover a score from the line that mentions
        // "score".
        let raw = "Final score: 6\nReason: partial credit"
        let v = grader.parseVerdict(raw)
        XCTAssertEqual(v?.score, 6.0)
    }

    func testParseVerdictFallsBackToFirstNumberAnywhere() {
        // No line says "score" — last-resort fallback grabs the first
        // number it finds.
        let raw = "The answer is 4 out of 10 stars"
        let v = grader.parseVerdict(raw)
        XCTAssertEqual(v?.score, 4.0)
    }

    func testParseVerdictReturnsNilWhenNoNumberPresent() {
        let raw = "no numbers here at all, just words"
        XCTAssertNil(grader.parseVerdict(raw))
    }

    func testParseVerdictReturnsNilForEmptyString() {
        XCTAssertNil(grader.parseVerdict(""))
        XCTAssertNil(grader.parseVerdict("   "))
    }

    func testParseVerdictHandlesIntegerScoreFromNSNumber() {
        // JSONSerialization emits NSNumber for ints; the grader's score
        // extractor handles both Double and NSNumber.
        let raw = "{\"score\": 10, \"verdict\": \"perfect\"}"
        let v = grader.parseVerdict(raw)
        XCTAssertEqual(v?.score, 10.0)
    }
}
