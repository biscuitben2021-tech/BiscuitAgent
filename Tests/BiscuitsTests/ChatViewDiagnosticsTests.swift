import XCTest
@testable import Biscuits

/// Tests for `ChatViewDiagnostics` — the instrumentation that fingerprints
/// the "blank white chat pane" bug class. Covers:
///   - Mount/unmount lines appended to `~/Library/Logs/Biscuits/chatview.log`.
///   - `startWatchdog()` idempotency (no duplicate timers).
///   - Watchdog writes a `STALL` line when the main runloop is blocked
///     for >1.0 s. Uses a literal `Thread.sleep` on the MainActor — ugly,
///     but deterministic so the test doesn't flake under load.
///   - `signposter` is accessible without crash (smoke test — signposts
///     are only useful under Instruments).
///
/// The log lives at a real host path because production uses
/// `FileManager.homeDirectoryForCurrentUser`. We cannot redirect it to a
/// temp dir without changing production code, so every test cleans up the
/// log in `tearDown` and serialises on `MainActor` to avoid interleaving.
@MainActor
final class ChatViewDiagnosticsTests: XCTestCase {

    // Resolve the production log URL the same way `ChatViewDiagnostics` does.
    private var logURL: URL {
        FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Biscuits/chatview.log",
                                    isDirectory: false)
    }

    override func setUp() async throws {
        try await super.setUp()
        // Make sure any prior test's log is out of the way so we can assert
        // specifically on the lines WE appended.
        try? FileManager.default.removeItem(at: logURL)
        // Reset the watchdog; the static timer state persists across test
        // methods within a single process.
        ChatViewDiagnostics.stopWatchdog()
    }

    override func tearDown() async throws {
        ChatViewDiagnostics.stopWatchdog()
        try? FileManager.default.removeItem(at: logURL)
        try await super.tearDown()
    }

    // MARK: - Mount / unmount

    func testRecordMountWritesToLog() throws {
        ChatViewDiagnostics.recordMount()
        let contents = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("MOUNT"),
                      "log must contain MOUNT line, got: \(contents)")
        XCTAssertTrue(contents.contains("ChatView.body onAppear"),
                      "log must carry the call-site hint")
    }

    func testRecordUnmountWritesToLog() throws {
        // recordMount also starts the watchdog; we want a clean file with
        // just the UNMOUNT line here to assert its presence distinctly.
        ChatViewDiagnostics.recordMount()
        try? FileManager.default.removeItem(at: logURL)
        ChatViewDiagnostics.recordUnmount()
        let contents = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("UNMOUNT"),
                      "log must contain UNMOUNT line, got: \(contents)")
    }

    // MARK: - Watchdog idempotency

    func testStartWatchdogIsIdempotent() throws {
        // Call twice in rapid succession. If the second call spawned a
        // duplicate timer, the WATCHDOG start line would appear twice.
        ChatViewDiagnostics.startWatchdog()
        ChatViewDiagnostics.startWatchdog()
        let contents = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        let starts = contents.components(separatedBy: "WATCHDOG start").count - 1
        XCTAssertEqual(starts, 1,
                       "idempotent: expected exactly one WATCHDOG start, got \(starts)")
    }

    // MARK: - Signposter smoke

    func testSignposterAccessible() {
        // The signposter is a `let` — dereferencing it must not crash.
        // Assigning into `_` keeps the compiler from warning on an unused
        // property access.
        _ = ChatViewDiagnostics.signposter
    }

    // MARK: - Stall detection
    //
    // The watchdog ticks every 500 ms. To trigger a STALL line we block the
    // main thread for >1.0 s; 1.2 s gives a margin that survives CI load.
    // Then we wait for another tick cycle so the watchdog's next firing
    // has a chance to detect the gap and append the STALL line.

    func testWatchdogDetectsMainThreadStall() async throws {
        ChatViewDiagnostics.startWatchdog()
        // Give the first tick a chance to fire so lastTick is fresh.
        try await Task.sleep(nanoseconds: 600_000_000)
        // Block the main thread; the watchdog's Task-on-MainActor closure
        // cannot run until this returns.
        Thread.sleep(forTimeInterval: 1.2)
        // Wait for one more full tick cycle (500 ms + slack) so the closure
        // observes the ≥1.0 s gap and writes the STALL line.
        try await Task.sleep(nanoseconds: 800_000_000)

        let contents = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        XCTAssertTrue(contents.contains("STALL"),
                      "expected STALL line after blocking main thread for 1.2s, log:\n\(contents)")
    }
}
