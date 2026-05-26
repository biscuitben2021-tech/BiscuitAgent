import XCTest
@testable import Biscuits

/// Tests for `BrowserUseError`. Every case must produce a non-empty
/// `errorDescription` — the controller surfaces these strings as
/// `ToolResult.content` when `isError: true`, so an empty description
/// would leave the agent with no actionable feedback.
final class BrowserUseErrorTests: XCTestCase {

    func testEveryErrorCaseHasNonEmptyDescription() {
        let cases: [BrowserUseError] = [
            .notInitialized,
            .noActiveTab,
            .tabNotFound("abc"),
            .invalidIndex(42),
            .domNotReady,
            .urlBlocked("https://internal/"),
            .urlInvalid("not a url"),
            .navigationFailed("dns"),
            .javascriptFailed("syntax"),
            .screenshotFailed("oom"),
            .uploadFailed("not supported"),
            .timeout("readyState")
        ]
        for error in cases {
            XCTAssertNotNil(error.errorDescription)
            XCTAssertFalse(error.errorDescription?.isEmpty ?? true,
                           "Error case had empty errorDescription: \(error)")
        }
    }

    func testTabNotFoundIncludesTabId() {
        let e = BrowserUseError.tabNotFound("tab-xyz")
        XCTAssertTrue(e.errorDescription?.contains("tab-xyz") ?? false)
    }

    func testInvalidIndexIncludesIndexAndHint() {
        let e = BrowserUseError.invalidIndex(7)
        XCTAssertTrue(e.errorDescription?.contains("7") ?? false)
        // The doc-comment on the case calls out browseruse_get_dom as the
        // recovery path; verify it's surfaced in the user-facing text so the
        // LLM is prompted to refresh its index map.
        XCTAssertTrue(e.errorDescription?.contains("browseruse_get_dom") ?? false)
    }

    func testTimeoutDescriptionIncludesWhat() {
        let e = BrowserUseError.timeout("navigation")
        XCTAssertTrue(e.errorDescription?.contains("navigation") ?? false)
    }

    func testUrlBlockedIncludesURL() {
        let e = BrowserUseError.urlBlocked("https://169.254.169.254/")
        XCTAssertTrue(e.errorDescription?.contains("169.254.169.254") ?? false)
    }
}
