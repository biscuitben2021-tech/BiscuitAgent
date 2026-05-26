import XCTest
@testable import Biscuits

/// Tests for `BrowserUseSession` tab-lifecycle invariants. Avoids any URL load
/// (which would require a live WKWebView navigation) by using the
/// `createTab(url: nil)` path — that path opens a blank tab and returns
/// immediately. Every assertion here exercises pure session state.
@MainActor
final class BrowserUseSessionLifecycleTests: XCTestCase {

    // MARK: - Empty session

    func testActiveTabThrowsBeforeAnyTabIsCreated() {
        let session = BrowserUseSession()
        XCTAssertThrowsError(try session.activeTab()) { error in
            guard let browserError = error as? BrowserUseError else {
                XCTFail("Expected BrowserUseError, got \(error)")
                return
            }
            if case .noActiveTab = browserError {
                // Expected.
            } else {
                XCTFail("Expected .noActiveTab, got \(browserError)")
            }
        }
    }

    func testActiveTabOrNilReturnsNilBeforeAnyTabIsCreated() {
        let session = BrowserUseSession()
        XCTAssertNil(session.activeTabOrNil())
    }

    func testTabInfosIsEmptyBeforeAnyTabIsCreated() {
        let session = BrowserUseSession()
        XCTAssertTrue(session.tabInfos().isEmpty)
        XCTAssertNil(session.activeTabId)
        XCTAssertTrue(session.tabOrder.isEmpty)
    }

    func testTabLookupForUnknownIdThrowsTabNotFound() {
        let session = BrowserUseSession()
        XCTAssertThrowsError(try session.tab(for: "nonexistent")) { error in
            guard let browserError = error as? BrowserUseError else {
                XCTFail("Expected BrowserUseError, got \(error)")
                return
            }
            if case .tabNotFound(let id) = browserError {
                XCTAssertEqual(id, "nonexistent")
            } else {
                XCTFail("Expected .tabNotFound, got \(browserError)")
            }
        }
    }

    func testTabOrNilReturnsNilForUnknownId() {
        let session = BrowserUseSession()
        XCTAssertNil(session.tabOrNil(for: "nonexistent"))
    }

    // MARK: - Create blank tab

    func testCreateBlankTabActivatesItAndAppendsToOrder() async throws {
        let session = BrowserUseSession()
        let id = try await session.createTab(url: nil)

        XCTAssertEqual(session.activeTabId, id)
        XCTAssertEqual(session.tabOrder, [id])

        let tab = try session.activeTab()
        XCTAssertEqual(tab.id, id)
        XCTAssertNil(tab.parentTabId)
    }

    func testCreateBlankTabSnapshotShowsUpInTabInfos() async throws {
        let session = BrowserUseSession()
        let id = try await session.createTab(url: nil)

        let infos = session.tabInfos()
        XCTAssertEqual(infos.count, 1)
        XCTAssertEqual(infos[0].tabId, id)
        XCTAssertNil(infos[0].parentTabId)
    }

    func testSnapshotTabInfosMirrorsSyncVersion() async throws {
        let session = BrowserUseSession()
        let id = try await session.createTab(url: nil)

        let sync = session.tabInfos()
        let async = await session.snapshotTabInfos()

        XCTAssertEqual(sync.count, 1)
        XCTAssertEqual(async.count, 1)
        XCTAssertEqual(sync[0].tabId, id)
        XCTAssertEqual(async[0].tabId, id)
    }

    // MARK: - Switch / close

    func testSwitchToActivatesTargetTab() async throws {
        let session = BrowserUseSession()
        let first = try await session.createTab(url: nil)
        let second = try await session.createTab(url: nil)

        XCTAssertEqual(session.activeTabId, second)
        try session.switchTo(tabId: first)
        XCTAssertEqual(session.activeTabId, first)
    }

    func testSwitchToUnknownTabThrowsTabNotFound() async throws {
        let session = BrowserUseSession()
        _ = try await session.createTab(url: nil)
        XCTAssertThrowsError(try session.switchTo(tabId: "bogus"))
    }

    func testCloseTabRemovesItFromOrderAndActivatesPrior() async throws {
        let session = BrowserUseSession()
        let first = try await session.createTab(url: nil)
        let second = try await session.createTab(url: nil)
        let third = try await session.createTab(url: nil)

        XCTAssertEqual(session.activeTabId, third)
        try session.closeTab(tabId: third)
        // After closing the active tab, the session activates the previous tab
        // in `tabOrder` (second).
        XCTAssertEqual(session.activeTabId, second)
        XCTAssertEqual(session.tabOrder, [first, second])
    }

    func testCloseUnknownTabThrowsTabNotFound() async throws {
        let session = BrowserUseSession()
        _ = try await session.createTab(url: nil)
        XCTAssertThrowsError(try session.closeTab(tabId: "missing"))
    }

    func testCloseLastTabClearsActiveTabId() async throws {
        let session = BrowserUseSession()
        let id = try await session.createTab(url: nil)
        try session.closeTab(tabId: id)
        XCTAssertNil(session.activeTabId)
        XCTAssertTrue(session.tabOrder.isEmpty)
        XCTAssertTrue(session.tabInfos().isEmpty)
    }

    func testCloseNonActiveTabKeepsActiveStable() async throws {
        let session = BrowserUseSession()
        let first = try await session.createTab(url: nil)
        let second = try await session.createTab(url: nil)
        XCTAssertEqual(session.activeTabId, second)
        try session.closeTab(tabId: first)
        // Closing the non-active tab should NOT change which tab is active.
        XCTAssertEqual(session.activeTabId, second)
        XCTAssertEqual(session.tabOrder, [second])
    }

    // MARK: - loadURL rejection paths

    func testLoadURLRejectsMalformedURL() async throws {
        let session = BrowserUseSession()
        _ = try await session.createTab(url: nil)
        let tab = try session.activeTab()
        do {
            try await session.loadURL("\u{0000}not a real url", in: tab)
            XCTFail("Expected loadURL to throw on malformed URL")
        } catch let error as BrowserUseError {
            if case .urlInvalid = error {
                // Expected.
            } else {
                XCTFail("Expected .urlInvalid, got \(error)")
            }
        } catch {
            XCTFail("Expected BrowserUseError, got \(error)")
        }
    }

    func testLoadURLRejectsBlockedSchemeAsUrlBlocked() async throws {
        let session = BrowserUseSession()
        _ = try await session.createTab(url: nil)
        let tab = try session.activeTab()
        do {
            // file:// is rejected by VMBrowserApp.validateURLForFetch — should
            // surface as .urlBlocked from the session layer.
            try await session.loadURL("file:///etc/passwd", in: tab)
            XCTFail("Expected loadURL to throw on blocked scheme")
        } catch let error as BrowserUseError {
            if case .urlBlocked = error {
                // Expected.
            } else {
                XCTFail("Expected .urlBlocked, got \(error)")
            }
        } catch {
            XCTFail("Expected BrowserUseError, got \(error)")
        }
    }

    // MARK: - runNavigation cancellation: stopLoading on every error path
    //
    // The shipping fix wraps every wait-group error in a catch that calls
    // `webView.stopLoading()` before rethrowing — previously only the
    // timeout branch stopped loading, which leaked an in-flight load when
    // the awaiting task was cancelled. The simplest observable consequence
    // is that an awaiting Task cancelled mid-wait throws CancellationError,
    // not a hang.

    func testRunNavigationPropagatesParentCancellation() async throws {
        let session = BrowserUseSession()
        _ = try await session.createTab(url: nil)
        let tab = try session.activeTab()

        let parent = Task { @MainActor in
            // Use a `start` closure that does not actually drive a real load —
            // an empty closure leaves the navigation hanging on its delegate
            // completion. The Task.cancel() below should make runNavigation
            // throw CancellationError (or a wrapped equivalent) rather than
            // hang.
            try await session.runNavigation(in: tab, start: { /* no-op */ })
        }
        // Cancel after a short delay so runNavigation has a chance to enter
        // the wait group.
        try await Task.sleep(nanoseconds: 50_000_000)
        parent.cancel()

        do {
            try await parent.value
            XCTFail("Expected cancelled runNavigation to throw")
        } catch is CancellationError {
            // Cancellation surfaced directly — expected after the fix that
            // catches the wait-group throw, calls stopLoading(), and rethrows.
        } catch let error as BrowserUseError {
            // The wait()-internal cancellation path may bubble up as a
            // BrowserUseError.navigationFailed (CancellationError wrapped by
            // the completion token's fail()). Both shapes are valid.
            if case .navigationFailed = error {
                // Acceptable.
            } else if case .timeout = error {
                XCTFail("Cancellation surfaced as .timeout — runNavigation didn't honor parent cancellation")
            } else {
                XCTFail("Unexpected BrowserUseError: \(error)")
            }
        }
    }
}
