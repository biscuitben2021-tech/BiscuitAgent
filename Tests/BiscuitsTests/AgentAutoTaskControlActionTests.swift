import XCTest
@testable import Biscuits

/// Tests for `AgentAutoTaskControlAction` and the supporting Phase 2 helper
/// types (`AgentAutoToolKind`).
///
/// These are pure value-type tests — no loop, no AutonomousAgentLoop, no
/// I/O. They guard the user-facing display strings + SF Symbols against
/// silent regressions.
final class AgentAutoTaskControlActionTests: XCTestCase {

    // MARK: - displayName

    func testDisplayNamesAreUserFacing() {
        XCTAssertEqual(AgentAutoTaskControlAction.pause.displayName, "Pause")
        XCTAssertEqual(AgentAutoTaskControlAction.resume.displayName, "Resume")
        XCTAssertEqual(AgentAutoTaskControlAction.cancel.displayName, "Cancel")
        XCTAssertEqual(AgentAutoTaskControlAction.kill.displayName, "Kill")
        XCTAssertEqual(AgentAutoTaskControlAction.rerun.displayName, "Rerun")
        XCTAssertEqual(AgentAutoTaskControlAction.rollback.displayName, "Rollback")
    }

    // MARK: - systemImage

    func testEveryActionHasSFSymbol() {
        for action in [AgentAutoTaskControlAction.pause, .resume, .cancel,
                       .kill, .rerun, .rollback] {
            XCTAssertFalse(action.systemImage.isEmpty,
                           "\(action) needs an SF Symbol for the UI button")
        }
    }

    func testSystemImageMappings() {
        XCTAssertEqual(AgentAutoTaskControlAction.pause.systemImage, "pause.fill")
        XCTAssertEqual(AgentAutoTaskControlAction.resume.systemImage, "play.fill")
        XCTAssertEqual(AgentAutoTaskControlAction.cancel.systemImage, "stop.fill")
        XCTAssertEqual(AgentAutoTaskControlAction.kill.systemImage, "xmark.octagon.fill")
        XCTAssertEqual(AgentAutoTaskControlAction.rerun.systemImage, "arrow.clockwise")
        XCTAssertEqual(AgentAutoTaskControlAction.rollback.systemImage, "arrow.uturn.backward")
    }

    // MARK: - rawValue identity (used as audit log key)

    func testRawValueMatchesEnumName() {
        // The action's rawValue is what AssistantToolRouter writes into the
        // `action` metadata key on the `taskControl` audit event. A rename
        // here would silently break the activity panel's filter.
        XCTAssertEqual(AgentAutoTaskControlAction.pause.rawValue, "pause")
        XCTAssertEqual(AgentAutoTaskControlAction.resume.rawValue, "resume")
        XCTAssertEqual(AgentAutoTaskControlAction.cancel.rawValue, "cancel")
        XCTAssertEqual(AgentAutoTaskControlAction.kill.rawValue, "kill")
        XCTAssertEqual(AgentAutoTaskControlAction.rerun.rawValue, "rerun")
        XCTAssertEqual(AgentAutoTaskControlAction.rollback.rawValue, "rollback")
    }
}
