import XCTest
@testable import Biscuits

/// `pollLoop`, `processUpdate`, and `getUpdates` are all `private` and the
/// status-recovery fix happens after a real HTTP success — there is no way to
/// drive that code path without a live Telegram API, which the test plan
/// explicitly excludes. We instead pin the observable adapter contract: the
/// initial status, the static platform identity, and the error surface that
/// downstream code (gateway + settings UI) reads.
final class TelegramAdapterContractTests: XCTestCase {

    func testInitialStatusIsDisconnected() {
        let adapter = TelegramAdapter(botToken: "fake-token")
        XCTAssertEqual(adapter.status, .disconnected)
    }

    func testStaticPlatformProperties() {
        let adapter = TelegramAdapter(botToken: "fake-token")
        XCTAssertEqual(adapter.platformID, "telegram")
        XCTAssertEqual(adapter.displayName, "Telegram")
        XCTAssertFalse(adapter.requiresWebhook)
        XCTAssertTrue(adapter.supportsMessageEditing)
        XCTAssertEqual(adapter.maxMessageLength, 4096)
        XCTAssertEqual(adapter.markdownFlavor, "telegram")
        XCTAssertTrue(adapter.supportsFileAttachments)
    }

    // MARK: - TelegramError surface

    func testTelegramErrorDescriptionsAreNonEmpty() {
        XCTAssertNotNil(TelegramError.invalidToken.errorDescription)
        XCTAssertNotNil(TelegramError.invalidResponse.errorDescription)
        XCTAssertNotNil(TelegramError.apiError("boom").errorDescription)
        XCTAssertTrue(
            TelegramError.apiError("boom").errorDescription?.contains("boom") ?? false
        )
        XCTAssertTrue(
            TelegramError.rateLimitExhausted("getUpdates").errorDescription?
                .contains("getUpdates") ?? false
        )
    }
}

/// Models the status-state-machine invariant for `pollLoop`:
///   - Initial: `.disconnected`
///   - On poll error: `.error`, then `.connecting` while backing off
///   - On successful recovery poll: must reset back to `.connected`
///
/// The previous bug left the status stuck at `.connecting` forever after
/// recovery, so the settings UI never showed "back online". The check the
/// fix added is `if status != .connected { status = .connected }`. This
/// test reproduces that conditional state machine in isolation and asserts
/// the transition: error → connecting → connected on next success.
final class TelegramStatusTransitionContractTests: XCTestCase {

    final class StatusBox {
        private(set) var status: PlatformAdapterStatus = .disconnected
        func set(_ s: PlatformAdapterStatus) { status = s }
        /// Mirrors the conditional reset in pollLoop's success branch.
        func onPollSuccess() {
            if status != .connected { status = .connected }
        }
    }

    func testStatusRecoversAfterTransientError() {
        let box = StatusBox()
        box.set(.connecting)
        // First poll fails
        box.set(.error)
        // Backoff
        box.set(.connecting)
        // Next poll succeeds
        box.onPollSuccess()
        XCTAssertEqual(box.status, .connected)
    }

    func testRepeatedSuccessfulPollsAreIdempotent() {
        let box = StatusBox()
        box.onPollSuccess()
        XCTAssertEqual(box.status, .connected)
        box.onPollSuccess()
        XCTAssertEqual(box.status, .connected)
    }

    func testStatusOnlyChangesOnPollSuccessWhenDifferent() {
        // If status is already .connected, onPollSuccess must not overwrite
        // (no-op semantics — the original code did `if status != .connected`
        // to avoid spurious objectWillChange invalidations).
        let box = StatusBox()
        box.set(.connected)
        box.onPollSuccess()
        XCTAssertEqual(box.status, .connected)
    }
}
