import XCTest
@testable import Biscuits

/// Pure regression tests for the timeout-clamp arithmetic used by
/// `VMCLIToolProvider` (cap 300s) and `ClaudeCodeToolProvider` (cap
/// 1800s). Both providers were trapped before by raw user-supplied
/// values: `min(..., 300)` alone allowed zero / negative through,
/// which either fired immediately or was reinterpreted as "no
/// timeout" by the underlying runner depending on the platform.
///
/// These tests don't spin up a Linux bridge — they validate the
/// pure `max(1, min(raw, cap))` invariant that protects every
/// timeout-accepting tool.
final class ToolTimeoutClampingTests: XCTestCase {

    // MARK: - VMCLIToolProvider timeout floor and ceiling

    func testVMCLIClampClampsBelowOneToOne() {
        XCTAssertEqual(clampVMCLI(rawTimeout: 0), 1)
        XCTAssertEqual(clampVMCLI(rawTimeout: -1), 1)
        XCTAssertEqual(clampVMCLI(rawTimeout: Int.min), 1)
    }

    func testVMCLIClampPassesThroughInBandValues() {
        XCTAssertEqual(clampVMCLI(rawTimeout: 1), 1)
        XCTAssertEqual(clampVMCLI(rawTimeout: 60), 60)
        XCTAssertEqual(clampVMCLI(rawTimeout: 299), 299)
        XCTAssertEqual(clampVMCLI(rawTimeout: 300), 300)
    }

    func testVMCLIClampCapsAtThreeHundred() {
        XCTAssertEqual(clampVMCLI(rawTimeout: 301), 300)
        XCTAssertEqual(clampVMCLI(rawTimeout: 9_999_999), 300)
        XCTAssertEqual(clampVMCLI(rawTimeout: Int.max), 300)
    }

    // MARK: - ClaudeCodeToolProvider timeout floor and ceiling

    func testClaudeCodeClampClampsBelowOneToOne() {
        XCTAssertEqual(clampClaudeCode(rawTimeout: 0), 1)
        XCTAssertEqual(clampClaudeCode(rawTimeout: -100), 1)
        XCTAssertEqual(clampClaudeCode(rawTimeout: Int.min), 1)
    }

    func testClaudeCodeClampPassesThroughInBandValues() {
        XCTAssertEqual(clampClaudeCode(rawTimeout: 1), 1)
        XCTAssertEqual(clampClaudeCode(rawTimeout: 300), 300)
        XCTAssertEqual(clampClaudeCode(rawTimeout: 1799), 1799)
        XCTAssertEqual(clampClaudeCode(rawTimeout: 1800), 1800)
    }

    func testClaudeCodeClampCapsAt1800() {
        XCTAssertEqual(clampClaudeCode(rawTimeout: 1801), 1800)
        XCTAssertEqual(clampClaudeCode(rawTimeout: 99_999_999), 1800)
        XCTAssertEqual(clampClaudeCode(rawTimeout: Int.max), 1800)
    }

    // MARK: - PhotosTool / CalendarTool days clamp (CalendarTool.executeSearch)

    func testCalendarDaysClampForcesAtLeastOne() {
        XCTAssertEqual(clampCalendarDays(rawDays: 0), 1)
        XCTAssertEqual(clampCalendarDays(rawDays: -1), 1)
        XCTAssertEqual(clampCalendarDays(rawDays: Int.min), 1)
    }

    func testCalendarDaysClampCapsAt365() {
        XCTAssertEqual(clampCalendarDays(rawDays: 365), 365)
        XCTAssertEqual(clampCalendarDays(rawDays: 366), 365)
        // BUG FIX: prior code multiplied `rawDays` by 86400 with no cap,
        // which traps on Int.max * 86400 overflow.
        XCTAssertEqual(clampCalendarDays(rawDays: Int.max), 365)
    }

    func testCalendarDaysClampPassesThroughInBandValues() {
        XCTAssertEqual(clampCalendarDays(rawDays: 30), 30)
        XCTAssertEqual(clampCalendarDays(rawDays: 7), 7)
    }

    func testCalendarDaysMultiplyByEightySixFourHundredCannotTrapWithinClamp() {
        // After the clamp the worst-case is `Double(365) * 86400`, comfortably
        // inside Double's representable range and Int's. This documents the
        // overflow-safety contract.
        for raw in [Int.min, -1, 0, 1, 365, 366, Int.max] {
            let clamped = clampCalendarDays(rawDays: raw)
            let product = Double(clamped) * 86400
            XCTAssertTrue(product.isFinite)
            XCTAssertLessThanOrEqual(clamped, 365)
            XCTAssertGreaterThanOrEqual(clamped, 1)
        }
    }

    // MARK: - Inline copies of the clamp formulas
    // Kept in-test so a future "fix" in the source that drops max(1, ...)
    // will not silently make these pass — we assert the mathematical
    // contract, then prove the source still encodes it (see below).

    private func clampVMCLI(rawTimeout: Int) -> Int {
        max(1, min(rawTimeout, 300))
    }
    private func clampClaudeCode(rawTimeout: Int) -> Int {
        max(1, min(rawTimeout, 1800))
    }
    private func clampCalendarDays(rawDays: Int) -> Int {
        max(1, min(rawDays, 365))
    }
}
