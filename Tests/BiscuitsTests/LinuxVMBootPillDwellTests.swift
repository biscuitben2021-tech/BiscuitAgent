import XCTest
@testable import Biscuits

/// Phase 4 polish: a sub-second VM boot used to flash the
/// "Warming up agent environment…" pill so quickly the user reported never
/// seeing it. `VMState.pillShouldRemainVisible` adds a minimum dwell window
/// (`VMState.pillMinimumDwellSeconds`, currently 2.0s) so the pill stays
/// on screen long enough to perceive even when the underlying boot state
/// flips visible→non-visible within a few hundred milliseconds.
///
/// These tests exercise the dwell logic *without* booting a real VM — we
/// drive `VMState.linuxVMBootState` directly the way `LinuxVM.bootInBackground`
/// would, and assert the derived gate behaves correctly.
@MainActor
final class LinuxVMBootPillDwellTests: XCTestCase {

    private var state: VMState!

    override func setUp() async throws {
        try await super.setUp()
        state = VMState()
    }

    override func tearDown() async throws {
        state = nil
        try await super.tearDown()
    }

    // MARK: - Test 1: fast boot keeps pill visible for 2s

    /// A boot that resolves in 50ms must still render the pill for the
    /// full dwell window (~2s). We snapshot `pillShouldRemainVisible`
    /// across the window and assert it stays `true` throughout.
    func testFastBootKeepsPillVisibleForFullDwellWindow() async throws {
        // Sanity: brand-new VMState should have no pill activity.
        XCTAssertEqual(state.linuxVMBootState, .idle)
        XCTAssertFalse(state.pillShouldRemainVisible,
                       "Pill should not be visible before any boot has started.")
        XCTAssertNil(state.pillFirstVisibleAt)
        XCTAssertNil(state.pillLastStillVisibleAt)

        // Simulate `bootInBackground` flipping to `.booting`.
        state.linuxVMBootState = .booting
        XCTAssertTrue(state.pillShouldRemainVisible)
        XCTAssertNotNil(state.pillFirstVisibleAt,
                        "First-visible timestamp should be set on .booting.")
        let firstVisibleAt = state.pillFirstVisibleAt
        XCTAssertNotNil(state.pillLastStillVisibleAt)

        // Wait 50ms then flip to .ready — i.e. a sub-second boot.
        try await Task.sleep(nanoseconds: 50 * 1_000_000)
        state.linuxVMBootState = .ready

        // Right after the flip the underlying state is non-visible but
        // we're still inside the dwell hold. The gate must report true.
        XCTAssertFalse(state.linuxVMBootState.isVisible,
                       "Sanity: after .ready, the raw state is not visible.")
        XCTAssertTrue(state.pillShouldRemainVisible,
                      "Pill should remain visible inside the dwell window.")
        XCTAssertEqual(state.pillFirstVisibleAt, firstVisibleAt,
                       "First-visible timestamp must NOT reset on state changes.")

        // The display state should pin to .booting while we're holding —
        // pinning to .ready would render `EmptyView()`.
        XCTAssertEqual(state.pillDisplayState, .booting,
                       "While dwelling, pillDisplayState pins to .booting so the pill keeps rendering.")

        // Sample the gate a few times across the dwell window. Pick a
        // schedule that comfortably stays inside the 2s window even
        // accounting for the 50ms we already consumed.
        let samplePointsMillis: [UInt64] = [200, 500, 900, 1_400]
        let dwellStart = Date()
        for ms in samplePointsMillis {
            // Sleep until `dwellStart + ms`.
            let elapsedNow = Date().timeIntervalSince(dwellStart) * 1_000
            let toSleepMs = Double(ms) - elapsedNow
            if toSleepMs > 0 {
                try await Task.sleep(nanoseconds: UInt64(toSleepMs * 1_000_000))
            }
            XCTAssertTrue(state.pillShouldRemainVisible,
                          "Pill should still be visible at t+\(ms)ms inside the 2s dwell window.")
            XCTAssertEqual(state.pillDisplayState, .booting,
                           "Display state should still pin to .booting at t+\(ms)ms.")
        }

        // Now wait past the dwell expiry (2.0s from the first-visible
        // moment) plus a safety margin. After that the gate must collapse.
        let totalElapsed = Date().timeIntervalSince(firstVisibleAt!)
        let remainingToExpiry = VMState.pillMinimumDwellSeconds - totalElapsed
        let extraMs: UInt64 = 250  // safety margin past the boundary
        let sleepNs = UInt64(max(0, remainingToExpiry) * 1_000_000_000) + extraMs * 1_000_000
        try await Task.sleep(nanoseconds: sleepNs)

        XCTAssertFalse(state.pillShouldRemainVisible,
                       "Pill should be hidden after the dwell window fully expires.")
    }

    // MARK: - Test 2: failure payload includes last 5 buffer lines

    /// The `.failed(_)` payload is rendered into the pill's `.help()`
    /// tooltip. Phase 4 polish: augment the message with the tail of the
    /// serial-console output buffer so the user sees what the VM was doing
    /// just before failure, not just a bare "VM boot timed out after 90s".
    func testFailedMessageIncludesLastBufferLines() {
        let fakeBuffer: [String] = [
            "[ 0.001] Linux version 6.1.0-arm64",
            "[ 0.123] EFI v2.70 initialised",
            "[ 0.456] Loading initramfs",
            "[ 0.789] Mounting cgroup hierarchy",
            "[ 1.000] EXT4-fs (vda): mounted filesystem",
            "[ 1.234] systemd[1]: Reached target Local File Systems.",
            "[ 1.345] OpenRC 0.55.1.20231007 is starting up Linux 6.1.0",
        ]
        let baseMessage = "VM boot timed out after 90s"

        let augmented = LinuxVM.augmentFailureWithBuffer(baseMessage, buffer: fakeBuffer)

        // The base message must be preserved verbatim at the head.
        XCTAssertTrue(augmented.hasPrefix(baseMessage),
                      "Augmented message should start with the base failure text.")
        // The "Last serial output:" header must appear so the user can
        // visually distinguish their original failure cause from the
        // diagnostic tail.
        XCTAssertTrue(augmented.contains("Last serial output:"),
                      "Augmented message should include a 'Last serial output:' header.")

        // Each of the LAST 5 buffer lines must appear in the output.
        let expectedTail = fakeBuffer.suffix(5)
        for line in expectedTail {
            XCTAssertTrue(augmented.contains(line),
                          "Augmented message should contain buffer line: \(line)")
        }

        // The 2 oldest lines must NOT appear (we only keep the last 5).
        let droppedHead = fakeBuffer.prefix(fakeBuffer.count - 5)
        for line in droppedHead {
            XCTAssertFalse(augmented.contains(line),
                           "Augmented message must NOT contain pre-tail line: \(line)")
        }
    }

    /// Edge case: an empty outputBuffer must NOT add an empty / pointless
    /// "Last serial output:" header. The failure message stays as-is so the
    /// user isn't misled into thinking the VM produced no output AT ALL when
    /// in reality we just haven't captured it (e.g. a pre-kernel failure).
    func testFailedMessageWithEmptyBufferIsUnchanged() {
        let baseMessage = "VM boot failed at EFI stage"
        let augmented = LinuxVM.augmentFailureWithBuffer(baseMessage, buffer: [])
        XCTAssertEqual(augmented, baseMessage,
                       "Empty buffer must leave the failure message unchanged — no spurious header.")
        XCTAssertFalse(augmented.contains("Last serial output:"))
    }

    /// Defence-in-depth: an attacker-controlled buffer line of 1 MB must
    /// be truncated to ~200 chars so the failure payload never blows past
    /// the pill's `.help()` 256-char cap (which applies on top, in
    /// `LinuxVMBootPill` itself). Without this cap a malicious binary
    /// could spam multi-megabyte console output and turn the diagnostic
    /// pill into a memory-pressure event.
    func testFailedMessageCapsPerLineLength() {
        let huge = String(repeating: "A", count: 10_000)
        let fakeBuffer = ["[ 0.001] short line", huge]
        let augmented = LinuxVM.augmentFailureWithBuffer("base", buffer: fakeBuffer)
        // Pulled apart so the test asserts the truncation directly.
        XCTAssertTrue(augmented.contains("short line"))
        XCTAssertFalse(augmented.contains(huge),
                       "Augmented message must not embed the full 10K-char line verbatim.")
        XCTAssertTrue(augmented.contains("…"),
                      "Truncated line should be marked with an ellipsis.")
    }
}
