import XCTest
@testable import Biscuits

/// Regression test for `VMState.enterTerminalFullscreen`. The prior
/// implementation captured the pre-fullscreen window states but never
/// mutated them, so background windows kept rendering and any click
/// bubbled through. The fix mutates each window to `.minimized` and
/// `isActive = false` so the terminal can take over the screen for real.
@MainActor
final class VMStateTerminalFullscreenTests: XCTestCase {

    private var state: VMState!

    override func setUp() async throws {
        try await super.setUp()
        state = VMState()
    }

    override func tearDown() async throws {
        state = nil
        try await super.tearDown()
    }

    /// Opening fullscreen MUST minimize every previously-open window and
    /// flip `isTerminalFullscreen` true.
    func testEnterTerminalFullscreenMinimizesAllOpenWindows() {
        // Open three real (registered) apps so `installedApps.first(where:)`
        // succeeds inside `openWindow`. Any of the built-in app IDs will do.
        for appID in ["terminal", "files", "browser"] {
            state.openWindow(appID: appID)
        }
        // Pre-conditions: at least one open window, none minimized yet.
        XCTAssertFalse(state.session.openWindows.isEmpty,
                       "Test prerequisite: expected at least one open window.")
        XCTAssertTrue(
            state.session.openWindows.contains(where: { $0.state != .minimized }),
            "Test prerequisite: at least one window should be non-minimized before fullscreen."
        )

        // Act.
        state.toggleTerminalFullscreen()

        // Post-conditions.
        XCTAssertTrue(state.isTerminalFullscreen,
                      "isTerminalFullscreen must be true after entering fullscreen.")
        for window in state.session.openWindows {
            XCTAssertEqual(window.state, .minimized,
                           "Every open window must be minimized when entering terminal fullscreen — got \(window.appID) in state \(window.state).")
            XCTAssertFalse(window.isActive,
                           "Every open window must be deactivated when entering terminal fullscreen — got \(window.appID) isActive.")
        }
    }

    /// Exiting fullscreen restores the window states that were captured on
    /// entry. The mutation on entry is permanent only inside the fullscreen
    /// scope — exiting must put windows back where the user had them.
    func testExitTerminalFullscreenRestoresPreviousWindowStates() {
        state.openWindow(appID: "files")
        let originalID = state.session.openWindows.first!.id
        // Force the window into a known state so we can verify restoration.
        if let idx = state.session.openWindows.firstIndex(where: { $0.id == originalID }) {
            state.session.openWindows[idx].state = .maximized
        }

        // Enter and exit.
        state.toggleTerminalFullscreen()  // enter — should mutate to minimized
        XCTAssertTrue(state.isTerminalFullscreen)
        XCTAssertEqual(state.session.openWindows.first?.state, .minimized)

        state.toggleTerminalFullscreen()  // exit — should restore .maximized
        XCTAssertFalse(state.isTerminalFullscreen)
        XCTAssertEqual(state.session.openWindows.first?.state, .maximized,
                       "Exiting fullscreen must restore the pre-entry window state (was .maximized).")
    }

    func testNoOpenWindowsStillTogglesCleanly() {
        // The fix must not regress when there are no windows to minimize.
        XCTAssertTrue(state.session.openWindows.isEmpty)
        state.toggleTerminalFullscreen()
        XCTAssertTrue(state.isTerminalFullscreen)
        state.toggleTerminalFullscreen()
        XCTAssertFalse(state.isTerminalFullscreen)
    }
}
