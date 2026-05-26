import XCTest
@testable import Biscuits

/// Tests for the `BrowserUseProfile` value type's defaults and override
/// behaviour. The defaults are load-bearing — the SBPL profile budget for the
/// browser-use stack is sized against the default 1280x800 viewport and the
/// 30s navigation timeout.
final class BrowserUseProfileTests: XCTestCase {

    func testDefaultProfileViewportAndTimeouts() {
        let p = BrowserUseProfile.defaultProfile
        XCTAssertEqual(p.viewportWidth, 1280)
        XCTAssertEqual(p.viewportHeight, 800)
        XCTAssertEqual(p.defaultTimeoutSeconds, 30)
        XCTAssertEqual(p.navigationTimeoutSeconds, 30)
    }

    func testDefaultProfileUploadAndDownloadFlags() {
        let p = BrowserUseProfile.defaultProfile
        XCTAssertTrue(p.allowFileUploads)
        // acceptDownloads MUST stay false — the comment on the field calls
        // out that flipping it on routes downloads around VMFilesApp.
        XCTAssertFalse(p.acceptDownloads)
    }

    func testDefaultUserAgentMentionsSafari() {
        let p = BrowserUseProfile.defaultProfile
        XCTAssertTrue(p.userAgent.contains("Safari"))
        XCTAssertTrue(p.userAgent.contains("Macintosh"))
    }

    func testCustomProfileOverridesPropagate() {
        let p = BrowserUseProfile(
            userAgent: "test-ua",
            viewportWidth: 100,
            viewportHeight: 200,
            defaultTimeoutSeconds: 1,
            navigationTimeoutSeconds: 2,
            allowFileUploads: false,
            acceptDownloads: true
        )
        XCTAssertEqual(p.userAgent, "test-ua")
        XCTAssertEqual(p.viewportWidth, 100)
        XCTAssertEqual(p.viewportHeight, 200)
        XCTAssertEqual(p.defaultTimeoutSeconds, 1)
        XCTAssertEqual(p.navigationTimeoutSeconds, 2)
        XCTAssertFalse(p.allowFileUploads)
        XCTAssertTrue(p.acceptDownloads)
    }
}
