import XCTest
@testable import Biscuits

/// Defensive-guard tests for `VMTerminalApp.activeSession` and the
/// backward-compatibility setters (`outputLines`, `workingDirectory`,
/// `commandHistory`, `historyIndex`).
///
/// The original code force-indexed `sessions[0]` and `sessions[activeSessionIndex]`,
/// which crashed if the array was ever empty (state restoration, future
/// API drift, post-mutation race). The fix:
///
///  - `activeSession` synthesizes an inert `TerminalSession` when the list
///    is empty so callers always see a non-nil value.
///  - `activeSessionIndex` returns `-1` for the empty case.
///  - Every setter on the four backward-compat accessors guards
///    `idx >= 0, idx < sessions.count` before assigning, so a stale
///    setter call on an empty session list is a no-op rather than a trap.
@MainActor
final class VMTerminalAppEmptySessionTests: XCTestCase {

    private var vmState: VMState!
    private var bridge: AgentOSBridge!
    private var app: VMTerminalApp!

    override func setUp() async throws {
        try await super.setUp()
        vmState = VMState()
        bridge = AgentOSBridge()
        app = VMTerminalApp(vmState: vmState, bridge: bridge)
    }

    override func tearDown() async throws {
        app = nil
        bridge = nil
        vmState = nil
        try await super.tearDown()
    }

    // MARK: - Init invariants

    func testInitCreatesExactlyOneSession() {
        XCTAssertEqual(app.sessions.count, 1,
                       "Init should always create a single starting session.")
        XCTAssertEqual(app.activeSessionID, app.sessions[0].id,
                       "activeSessionID must point at the initial session.")
    }

    // MARK: - Empty-sessions defensive guards

    func testActiveSessionSynthesizesInertWhenSessionsAreEmpty() {
        // Force-drain the published array to simulate a future API drift
        // / state restoration leaving the list empty. The previous
        // implementation crashed here; the fix synthesizes an inert
        // TerminalSession on the fly so callers see a stable value.
        app.sessions.removeAll()
        let active = app.activeSession  // must not trap
        XCTAssertEqual(active.outputLines.count, 0,
                       "Synthetic inert session must start with no output lines.")
        XCTAssertEqual(active.workingDirectory, "/root",
                       "Synthetic inert session default cwd should match TerminalSession default.")
    }

    func testOutputLinesSetterIsNoopWhenSessionsAreEmpty() {
        app.sessions.removeAll()
        // Bounds-guarded setter — must NOT trap on `sessions[-1] = …`.
        app.outputLines = [VMTerminalApp.TerminalLine(kind: .output, text: "should be dropped")]
        XCTAssertTrue(app.sessions.isEmpty,
                      "Setter must not magically resurrect the session list.")
        // And the synthetic activeSession still reports empty.
        XCTAssertEqual(app.activeSession.outputLines.count, 0,
                       "Synthetic active session must remain empty after the no-op setter.")
    }

    func testWorkingDirectorySetterIsNoopWhenSessionsAreEmpty() {
        app.sessions.removeAll()
        app.workingDirectory = "/tmp"
        XCTAssertTrue(app.sessions.isEmpty)
        // Still reads the synthetic default.
        XCTAssertEqual(app.activeSession.workingDirectory, "/root")
    }

    func testCommandHistorySetterIsNoopWhenSessionsAreEmpty() {
        app.sessions.removeAll()
        app.commandHistory = ["should-be-dropped"]
        XCTAssertTrue(app.sessions.isEmpty)
        XCTAssertEqual(app.activeSession.commandHistory.count, 0)
    }

    func testHistoryIndexSetterIsNoopWhenSessionsAreEmpty() {
        app.sessions.removeAll()
        app.historyIndex = 42
        XCTAssertTrue(app.sessions.isEmpty)
        XCTAssertEqual(app.activeSession.historyIndex, -1,
                       "Synthetic active session must keep the TerminalSession init default of -1.")
    }

    // MARK: - Non-empty session setter still works

    func testOutputLinesSetterStillUpdatesNonEmptyActiveSession() {
        // Sanity: the defensive guard must NOT regress the happy path.
        app.outputLines = [VMTerminalApp.TerminalLine(kind: .output, text: "hello")]
        XCTAssertEqual(app.activeSession.outputLines.count, 1)
        XCTAssertEqual(app.activeSession.outputLines.first?.text, "hello")
    }

    // MARK: - closeSession invariant

    func testCloseSessionRefusesToCloseTheLastTab() {
        // The fix's comment promises that `closeSession` refuses to close
        // the last tab. Verify the invariant: even after a close attempt
        // on the only session, the list still has one entry.
        let originalID = app.sessions[0].id
        app.closeSession(id: originalID)
        XCTAssertEqual(app.sessions.count, 1,
                       "closeSession must refuse to remove the last tab.")
        XCTAssertEqual(app.sessions[0].id, originalID,
                       "Refused close must leave the original session intact.")
    }
}
