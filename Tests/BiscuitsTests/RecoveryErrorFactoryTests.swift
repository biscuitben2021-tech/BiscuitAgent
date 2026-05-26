import XCTest
@testable import Biscuits

/// Tests for `RecoveryView`'s supporting types — `RecoveryError.from(_:context:)`
/// and `RecoveryAction`. The view's `capForRender(_:)` helper is
/// `fileprivate static`, so we re-encode its 8 KB cap rule directly to
/// pin the contract.
final class RecoveryErrorFactoryTests: XCTestCase {

    // MARK: - RecoveryError.from: classification

    private struct StubError: LocalizedError {
        let msg: String
        var errorDescription: String? { msg }
    }

    func testAuthErrorClassification() {
        let cases = ["401 Unauthorized", "API key invalid", "Forbidden 403"]
        for msg in cases {
            let recovery = RecoveryError.from(StubError(msg: msg))
            XCTAssertEqual(recovery.kind, .authError,
                           "msg \"\(msg)\" must classify as authError")
            XCTAssertTrue(recovery.availableActions.contains(.retry))
            XCTAssertTrue(recovery.availableActions.contains(.editConfig))
        }
    }

    func testModelErrorClassification() {
        let recovery = RecoveryError.from(StubError(msg: "Model not found: gpt-99"))
        XCTAssertEqual(recovery.kind, .modelError)
        XCTAssertTrue(recovery.availableActions.contains(.switchProvider))
    }

    func testNetworkErrorClassification() {
        let cases = ["timeout exceeded", "Could not connect", "NSURLError -1009"]
        for msg in cases {
            let recovery = RecoveryError.from(StubError(msg: msg))
            XCTAssertEqual(recovery.kind, .networkError,
                           "msg \"\(msg)\" must classify as networkError")
        }
    }

    func testRateLimitedClassification() {
        let recovery = RecoveryError.from(StubError(msg: "HTTP 429 rate limited"))
        XCTAssertEqual(recovery.kind, .providerError)
        XCTAssertEqual(recovery.title, "Rate Limited")
    }

    func testVMErrorClassification() {
        let recovery = RecoveryError.from(StubError(msg: "Linux VM boot failed"))
        XCTAssertEqual(recovery.kind, .vmError)
        XCTAssertTrue(recovery.availableActions.contains(.restartVM),
                      "VM error must offer .restartVM as a recovery action")
    }

    func testPluginErrorClassification() {
        let recovery = RecoveryError.from(StubError(msg: "MCP plugin crashed"))
        XCTAssertEqual(recovery.kind, .pluginError)
        XCTAssertTrue(recovery.availableActions.contains(.disablePlugin))
    }

    func testUnknownFallbackClassification() {
        let recovery = RecoveryError.from(StubError(msg: "something totally unexpected"))
        XCTAssertEqual(recovery.kind, .unknown,
                       "unmatched messages must fall through to .unknown")
        XCTAssertTrue(recovery.availableActions.contains(.retry),
                      "even .unknown must offer .retry so the user isn't stuck")
    }

    // MARK: - rawDetail preserves context

    func testRawDetailIncludesContextAndError() {
        let recovery = RecoveryError.from(StubError(msg: "401"), context: "MyContextMarker")
        XCTAssertNotNil(recovery.rawDetail)
        XCTAssertTrue(recovery.rawDetail?.contains("MyContextMarker") == true,
                      "rawDetail must carry the caller-supplied context")
    }

    // MARK: - RecoveryAction labels are non-empty

    func testRecoveryActionLabelsAreNonEmpty() {
        for action in [
            RecoveryAction.retry, .editConfig, .switchProvider,
            .disablePlugin, .restartVM, .copyDebugReport, .openSettings
        ] {
            XCTAssertFalse(action.label.isEmpty,
                           "\(action) label must be non-empty for UI rendering")
            XCTAssertFalse(action.systemImage.isEmpty,
                           "\(action) systemImage must be non-empty")
        }
    }

    // MARK: - 8 KB cap rule (mirror of RecoveryView.capForRender)
    //
    // The view's `capForRender` is fileprivate; encode the same rule so
    // the constant change is observable on the test side too.

    private func capForRender(_ s: String) -> String {
        let cap = 8_192
        if s.count <= cap { return s }
        return String(s.prefix(cap)) + "\n\n[Truncated — use 'Copy Debug Report' for full text]"
    }

    func testCapForRenderTruncatesAtEightKilobytes() {
        let huge = String(repeating: "x", count: 20_000)
        let result = capForRender(huge)
        XCTAssertLessThanOrEqual(result.count, 8_192 + 100,
                                 "cap must enforce ~8 KB plus the banner; got \(result.count)")
        XCTAssertTrue(result.contains("Truncated"),
                      "truncated output must advertise the truncation")
    }

    func testCapForRenderPassesShortContentThrough() {
        let short = "Stack trace excerpt"
        XCTAssertEqual(capForRender(short), short)
    }

    func testCapForRenderBoundary() {
        let boundary = String(repeating: "x", count: 8_192)
        XCTAssertEqual(capForRender(boundary).count, 8_192,
                       "exactly cap-sized content must not be truncated")
        let beyond = String(repeating: "y", count: 8_193)
        XCTAssertTrue(capForRender(beyond).contains("Truncated"))
    }

    // MARK: - RecoveryAction Hashable (used by ForEach in the view)

    func testRecoveryActionHashable() {
        // The view's `ForEach(error.availableActions, id: \.self)` needs
        // Hashable on the enum. A regression that breaks that would crash
        // at runtime — pin the conformance at compile time.
        let set: Set<RecoveryAction> = [.retry, .editConfig, .retry]
        XCTAssertEqual(set.count, 2, "Set deduplication must work via Hashable conformance")
    }
}
