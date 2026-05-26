import XCTest
@testable import Biscuits

@MainActor
final class GroundingCheckerTests: XCTestCase {

    // MARK: - Empty / whitespace early-return

    func testEmptyMessageReturnsUnknownWithoutHittingExtractor() async {
        let checker = GroundingChecker()
        // No assistantService wired — even if the early-return for empty text
        // didn't fire, extractClaims would return [] and we'd land on
        // .unknown anyway. Asserting the explicit early branch here.
        let outcome = await checker.check(messageText: "")
        XCTAssertEqual(outcome.status, .unknown)
        XCTAssertTrue(outcome.results.isEmpty)
        XCTAssertNil(outcome.note)
    }

    func testWhitespaceOnlyMessageReturnsUnknown() async {
        let checker = GroundingChecker()
        let outcome = await checker.check(messageText: "   \n\t  \n")
        XCTAssertEqual(outcome.status, .unknown)
        XCTAssertTrue(outcome.results.isEmpty)
    }

    // MARK: - Input cap (32 KB) — recent fix

    /// The extractor input cap lives BEFORE the (nil) assistantService check
    /// would early-return, so this test exercises the same code path that
    /// truncates a pathological 10 MB message. We assert the call returns
    /// in bounded time without crashing — the cap prevents an unbounded
    /// `String.prefix` walk or token blow-up downstream.
    func testOversizedMessageDoesNotCrashAndYieldsUnknownWhenExtractorUnavailable() async {
        let checker = GroundingChecker()
        // 64 KB string — well past the 32 KB cap. The checker should
        // truncate internally and fall through to .unknown because no
        // assistantService is wired.
        let huge = String(repeating: "a", count: 64 * 1024)
        let started = Date()
        let outcome = await checker.check(messageText: huge)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(outcome.status, .unknown)
        XCTAssertTrue(outcome.results.isEmpty)
        // No network, no extractor — should be effectively instant.
        XCTAssertLessThan(elapsed, 1.0, "Bounded-input path should not stall on huge messages")
    }

    // MARK: - Self-heal hint

    func testSelfHealHintNamesPDFTool() {
        let hint = GroundingChecker.selfHealHint(
            forMissingPath: "/Documents/report.pdf",
            leaf: "report.pdf",
            ext: "pdf"
        )
        XCTAssertTrue(hint.contains("document_create_pdf"))
        XCTAssertTrue(hint.contains("/Documents/report.pdf"))
        XCTAssertTrue(hint.contains("report.pdf"))
        // The hint must steer the model away from the blocked shell tools.
        XCTAssertTrue(hint.contains("wkhtmltopdf"))
    }

    func testSelfHealHintNamesDocxTool() {
        let hint = GroundingChecker.selfHealHint(
            forMissingPath: "/x/y/spec.docx",
            leaf: "spec.docx",
            ext: "docx"
        )
        XCTAssertTrue(hint.contains("document_create_docx"))
    }

    func testSelfHealHintForMarkdownRoutesToTextTool() {
        let hint = GroundingChecker.selfHealHint(
            forMissingPath: "/tmp/notes.md",
            leaf: "notes.md",
            ext: "md"
        )
        XCTAssertTrue(hint.contains("document_create_text"))
    }

    func testSelfHealHintForUnknownExtensionFallsBackToFilesWrite() {
        let hint = GroundingChecker.selfHealHint(
            forMissingPath: "/tmp/blob.zzz",
            leaf: "blob.zzz",
            ext: "zzz"
        )
        XCTAssertTrue(hint.contains("files_write"))
        XCTAssertTrue(hint.contains("document_create_*"))
    }

    // MARK: - GroundingResult constructors

    func testVerifiedConstructorMarksResult() {
        let claim = GroundingClaim(
            kind: .filePath,
            path: "/x",
            line: nil,
            symbol: nil,
            url: nil,
            snippet: nil,
            detail: nil
        )
        let r = GroundingResult.verified(claim, "ok")
        XCTAssertEqual(r.status, .verified)
        XCTAssertNil(r.corrected)
        XCTAssertNil(r.selfHealHint)
    }

    func testCorrectedConstructorCarriesPaths() {
        let claim = GroundingClaim(
            kind: .filePath,
            path: "/wrong",
            line: nil,
            symbol: nil,
            url: nil,
            snippet: nil,
            detail: nil
        )
        let r = GroundingResult.corrected(
            claim,
            claimedPath: "/wrong",
            actualPath: "/right",
            "found at /right"
        )
        XCTAssertEqual(r.status, .verified)
        XCTAssertEqual(r.corrected?.claimed, "/wrong")
        XCTAssertEqual(r.corrected?.actual, "/right")
    }

    func testFailedConstructorCanCarrySelfHealHint() {
        let claim = GroundingClaim(
            kind: .filePath,
            path: "/missing.pdf",
            line: nil,
            symbol: nil,
            url: nil,
            snippet: nil,
            detail: nil
        )
        let r = GroundingResult.failed(claim, "missing", selfHealHint: "call document_create_pdf")
        XCTAssertEqual(r.status, .failed)
        XCTAssertEqual(r.selfHealHint, "call document_create_pdf")
    }
}
