import XCTest
@testable import Biscuits

/// Tests for ProcessKeepAlive — IOKit power assertion management.
/// Priority: HIGH. A leaked assertion prevents the Mac from sleeping indefinitely.
@MainActor
final class ProcessKeepAliveTests: XCTestCase {

    // MARK: - activate() creates assertion

    func testActivateCreatesAssertion() {
        let keepAlive = ProcessKeepAlive()
        XCTAssertFalse(keepAlive.isActive, "Should start inactive")
        XCTAssertNil(keepAlive.activeReason)

        keepAlive.activate(reason: "Test assertion")

        XCTAssertTrue(keepAlive.isActive, "Should be active after activate()")
        XCTAssertEqual(keepAlive.activeReason, "Test assertion")
        XCTAssertTrue(keepAlive.isHoldingAssertion,
                     "Should hold an IOKit assertion")

        // Clean up
        keepAlive.deactivate()
    }

    // MARK: - deactivate() releases assertion

    func testDeactivateReleasesAssertion() {
        let keepAlive = ProcessKeepAlive()

        keepAlive.activate(reason: "Will be released")
        XCTAssertTrue(keepAlive.isActive)
        XCTAssertTrue(keepAlive.isHoldingAssertion)

        keepAlive.deactivate()

        XCTAssertFalse(keepAlive.isActive, "Should be inactive after deactivate()")
        XCTAssertNil(keepAlive.activeReason, "Reason should be nil after deactivate()")
        XCTAssertFalse(keepAlive.isHoldingAssertion,
                      "Should not hold any IOKit assertion after deactivate()")

        // Deactivate when already inactive should be a no-op (no crash)
        keepAlive.deactivate()
        XCTAssertFalse(keepAlive.isActive,
                      "Double deactivate should not crash or change state")
    }

    // MARK: - Double activate is idempotent

    func testDoubleActivateIsIdempotent() {
        let keepAlive = ProcessKeepAlive()

        keepAlive.activate(reason: "First activation")
        XCTAssertTrue(keepAlive.isActive)
        XCTAssertEqual(keepAlive.activeReason, "First activation")

        // Second activate — should be a no-op (not create a second assertion)
        keepAlive.activate(reason: "Second activation")
        XCTAssertTrue(keepAlive.isActive,
                     "Should still be active after double activate")
        // The reason should NOT change on double-activate because the guard
        // returns early when already active
        XCTAssertEqual(keepAlive.activeReason, "First activation",
                      "Reason should not change on idempotent re-activate")
        XCTAssertTrue(keepAlive.isHoldingAssertion)

        // A single deactivate should release everything
        keepAlive.deactivate()
        XCTAssertFalse(keepAlive.isActive,
                      "Single deactivate should release even after double activate")
        XCTAssertFalse(keepAlive.isHoldingAssertion)
    }
}
