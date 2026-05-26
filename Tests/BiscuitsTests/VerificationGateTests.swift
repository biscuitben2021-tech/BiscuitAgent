import XCTest
@testable import Biscuits

@MainActor
final class VerificationGateTests: XCTestCase {

    // MARK: - Claim cap (32) — recent fix

    /// `runClaims` must cap input at 32. Each command runner has a 60s
    /// timeout and each URL fetch a 15s deadline; an LLM submitting 100
    /// claims would serialize for minutes and could DoS the gate. With no
    /// LinuxBridge wired each claim resolves to a fast "bridge unavailable"
    /// failure, so we can submit 64 and check only 32 results come back.
    func testRunClaimsCapsAt32() async {
        let gate = VerificationGate()
        let claims: [Claim] = (0..<64).map { .fileExists(path: "/x/\($0)") }
        let v = await gate.runClaims(claims)
        XCTAssertEqual(v.results.count, 32, "Claim count must be capped at 32")
    }

    func testRunClaimsBelowCapRunsAll() async {
        let gate = VerificationGate()
        let claims: [Claim] = (0..<5).map { .fileExists(path: "/x/\($0)") }
        let v = await gate.runClaims(claims)
        XCTAssertEqual(v.results.count, 5)
    }

    func testEmptyClaimsYieldsOverallFail() async {
        // overallPass requires non-empty results AND all passed. An empty
        // claim list means the agent provided nothing to verify — must
        // not collapse to a vacuous overallPass=true.
        let gate = VerificationGate()
        let v = await gate.runClaims([])
        XCTAssertFalse(v.overallPass)
        XCTAssertTrue(v.results.isEmpty)
    }

    // MARK: - Error mapping when bridge is missing

    func testFileExistsWithoutBridgeFailsClosed() async {
        let gate = VerificationGate()
        let v = await gate.runClaims([.fileExists(path: "/tmp/x")])
        XCTAssertEqual(v.results.count, 1)
        XCTAssertFalse(v.results[0].passed)
        XCTAssertEqual(v.results[0].actual, "linux bridge unavailable")
        XCTAssertFalse(v.overallPass)
    }

    func testFileContainsWithoutBridgeFailsClosed() async {
        let gate = VerificationGate()
        let v = await gate.runClaims([.fileContains(path: "/x", substring: "y")])
        XCTAssertFalse(v.results[0].passed)
        XCTAssertEqual(v.results[0].actual, "linux bridge unavailable")
    }

    func testCommandSucceedsWithoutBridgeFailsClosed() async {
        let gate = VerificationGate()
        let v = await gate.runClaims([.commandSucceeds(cmd: "true")])
        XCTAssertFalse(v.results[0].passed)
        XCTAssertEqual(v.results[0].actual, "linux bridge unavailable")
    }

    func testTestPassesWithoutBridgeFailsClosed() async {
        let gate = VerificationGate()
        let v = await gate.runClaims([.testPasses(testName: "anything")])
        XCTAssertFalse(v.results[0].passed)
        XCTAssertEqual(v.results[0].actual, "linux bridge unavailable")
    }

    // MARK: - URL claim parsing (no SSRF exposure when input is invalid)

    func testURLReturnsRejectsInvalidURL() async {
        let gate = VerificationGate()
        let v = await gate.runClaims([
            .urlReturns(url: "", statusCode: 200)
        ])
        // Empty URL → invalid → fast fail, no network egress.
        XCTAssertFalse(v.results[0].passed)
        XCTAssertEqual(v.results[0].actual, "invalid url")
    }

    // MARK: - Session lifecycle

    func testBeginAndEndSessionResetsActiveSession() {
        let gate = VerificationGate()
        XCTAssertNil(gate.activeSession)
        gate.beginSession(scope: .chatTurn, conversationID: UUID())
        XCTAssertNotNil(gate.activeSession)
        gate.endSession()
        XCTAssertNil(gate.activeSession)
    }

    func testRunClaimsRecordsIntoActiveSession() async {
        let gate = VerificationGate()
        gate.beginSession(scope: .chatTurn, conversationID: nil)
        _ = await gate.runClaims([.fileExists(path: "/x")])
        XCTAssertEqual(gate.activeSession?.attemptCount, 1)
        XCTAssertNotNil(gate.activeSession?.lastResult)
        XCTAssertFalse(gate.activeSession?.hasPassingResult ?? true)
    }

    // MARK: - Decoder

    func testDecodeClaimFileExists() {
        let result = VerifyCompletionTool.decodeClaim([
            "type": .string("fileExists"),
            "path": .string("/tmp/a.txt")
        ])
        if case .success(let claim) = result {
            XCTAssertEqual(claim, .fileExists(path: "/tmp/a.txt"))
        } else {
            XCTFail("expected success")
        }
    }

    func testDecodeClaimFileExistsRejectsEmptyPath() {
        let result = VerifyCompletionTool.decodeClaim([
            "type": .string("fileExists"),
            "path": .string("")
        ])
        if case .failure(let msg) = result {
            XCTAssertTrue(msg.contains("non-empty 'path'"))
        } else {
            XCTFail("expected failure")
        }
    }

    func testDecodeClaimFileContainsRequiresBothFields() {
        let result = VerifyCompletionTool.decodeClaim([
            "type": .string("fileContains"),
            "path": .string("/x"),
            "substring": .string("")
        ])
        if case .failure(let msg) = result {
            XCTAssertTrue(msg.contains("substring"))
        } else {
            XCTFail("expected failure for empty substring")
        }
    }

    func testDecodeClaimURLReturnsAcceptsSnakeCaseAndDefault() {
        let snake = VerifyCompletionTool.decodeClaim([
            "type": .string("urlReturns"),
            "url": .string("https://example.com"),
            "status_code": .number(404)
        ])
        if case .success(let claim) = snake {
            XCTAssertEqual(claim, .urlReturns(url: "https://example.com", statusCode: 404))
        } else {
            XCTFail("expected snake_case statusCode to decode")
        }

        // Default 200 when statusCode missing
        let defaulted = VerifyCompletionTool.decodeClaim([
            "type": .string("urlReturns"),
            "url": .string("https://example.com")
        ])
        if case .success(let claim) = defaulted {
            XCTAssertEqual(claim, .urlReturns(url: "https://example.com", statusCode: 200))
        } else {
            XCTFail("expected default statusCode=200")
        }
    }

    func testDecodeClaimUnknownTypeFails() {
        let result = VerifyCompletionTool.decodeClaim([
            "type": .string("garbage")
        ])
        if case .failure(let msg) = result {
            XCTAssertTrue(msg.contains("unknown claim type"))
        } else {
            XCTFail("expected failure for unknown type")
        }
    }

    func testDecodeClaimMissingTypeFails() {
        let result = VerifyCompletionTool.decodeClaim([:])
        if case .failure(let msg) = result {
            XCTAssertTrue(msg.contains("type"))
        } else {
            XCTFail("expected failure for missing type")
        }
    }

    // MARK: - Report formatting + retry prompt

    func testFormatReportRendersPassedAndFailed() {
        let verification = Verification(
            artifactsExist: ["/a": true, "/b": false],
            testsRun: [],
            acceptanceChecks: [],
            overallPass: false,
            results: [
                ClaimResult(claim: .fileExists(path: "/a"), passed: true, actual: "exists", detail: nil),
                ClaimResult(claim: .fileExists(path: "/b"), passed: false, actual: "not found", detail: "ENOENT")
            ]
        )
        let report = VerifyCompletionTool.formatReport(verification)
        XCTAssertTrue(report.contains("Verification FAILED"))
        XCTAssertTrue(report.contains("/a"))
        XCTAssertTrue(report.contains("/b"))
        XCTAssertTrue(report.contains("ENOENT"))
        XCTAssertTrue(report.contains("overallPass=false"))
    }

    func testBuildFailurePromptEnumeratesFailedClaims() {
        let verification = Verification(
            artifactsExist: [:],
            testsRun: [],
            acceptanceChecks: [],
            overallPass: false,
            results: [
                ClaimResult(claim: .fileExists(path: "/x"), passed: false, actual: "not found", detail: nil),
                ClaimResult(claim: .commandSucceeds(cmd: "ls"), passed: true, actual: "exit 0", detail: nil)
            ]
        )
        let prompt = VerificationGate.buildFailurePrompt(verification)
        XCTAssertTrue(prompt.contains("verify_completion failed"))
        XCTAssertTrue(prompt.contains("1 of 2"))
        XCTAssertTrue(prompt.contains("/x"))
        // Passed claims should NOT be enumerated in the retry prompt.
        XCTAssertFalse(prompt.contains("ls"))
    }

    func testBuildMissingVerificationPromptEnumeratesClaimShapes() {
        let prompt = VerificationGate.buildMissingVerificationPrompt()
        XCTAssertTrue(prompt.contains("fileExists"))
        XCTAssertTrue(prompt.contains("fileContains"))
        XCTAssertTrue(prompt.contains("commandSucceeds"))
        XCTAssertTrue(prompt.contains("urlReturns"))
        XCTAssertTrue(prompt.contains("testPasses"))
    }

    // MARK: - Claim equality + descriptions

    func testClaimDescriptionTruncatesLongStrings() {
        let huge = String(repeating: "x", count: 500)
        let claim = Claim.commandSucceeds(cmd: huge)
        let desc = claim.description
        // Should truncate to 80 chars + ellipsis.
        XCTAssertLessThan(desc.count, 100)
        XCTAssertTrue(desc.contains("…"))
    }

    func testClaimTypeLabels() {
        XCTAssertEqual(Claim.fileExists(path: "/x").typeLabel, "fileExists")
        XCTAssertEqual(Claim.fileContains(path: "/x", substring: "y").typeLabel, "fileContains")
        XCTAssertEqual(Claim.commandSucceeds(cmd: "ls").typeLabel, "commandSucceeds")
        XCTAssertEqual(Claim.urlReturns(url: "u", statusCode: 200).typeLabel, "urlReturns")
        XCTAssertEqual(Claim.testPasses(testName: "t").typeLabel, "testPasses")
    }
}
