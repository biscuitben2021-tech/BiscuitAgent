import XCTest
@testable import Biscuits

/// Tests for `BiscuitsDaemon`'s PID-file lifecycle. The recent fix replaced
/// `FileManager.default.removeItem` in the SIGTERM/SIGINT handler with a
/// direct `unlink(2)` call because `removeItem` is NOT async-signal-safe
/// (it can take Foundation locks and hit malloc paths that deadlock or
/// corrupt state when invoked from a signal handler). We cannot fire a real
/// signal from a unit test (we'd kill the test process), but we CAN verify
/// the deletion semantics that `unlink` provides — and we can verify the
/// `readPIDFile` round-trip and the absent-file case so the GUI's "is the
/// daemon running" probe behaves predictably.
final class BiscuitsDaemonPIDFileTests: XCTestCase {

    private var pidPath: String!
    private var hadPriorPIDFile: Bool = false
    private var priorPIDFileContents: Data?

    override func setUpWithError() throws {
        try super.setUpWithError()
        pidPath = DaemonProtocolConstants.pidPath
        // Snapshot a real daemon's PID file if one happens to exist on the
        // dev box so we don't trash it.
        let url = URL(fileURLWithPath: pidPath)
        if FileManager.default.fileExists(atPath: pidPath) {
            hadPriorPIDFile = true
            priorPIDFileContents = try? Data(contentsOf: url)
        }
    }

    override func tearDownWithError() throws {
        // Restore the pre-test state. If a real daemon was running we put
        // its PID file back; otherwise we leave the slot clean.
        try? FileManager.default.removeItem(atPath: pidPath)
        if hadPriorPIDFile, let data = priorPIDFileContents {
            try? data.write(to: URL(fileURLWithPath: pidPath))
        }
        try super.tearDownWithError()
    }

    // MARK: - readPIDFile semantics

    func testReadPIDFileReturnsNilWhenFileIsAbsent() {
        // Ensure clean slate.
        try? FileManager.default.removeItem(atPath: pidPath)
        XCTAssertNil(BiscuitsDaemon.readPIDFile())
    }

    func testReadPIDFileParsesValidPID() throws {
        // Write a stand-in PID file the way `writePIDFile` does (newline
        // suffix, utf-8). This is the format the handler-side `unlink` is
        // operating against, so we test the read path through the same
        // shape.
        let pidString = "12345\n"
        try pidString.write(
            toFile: pidPath,
            atomically: true,
            encoding: .utf8
        )

        let parsed = BiscuitsDaemon.readPIDFile()
        XCTAssertEqual(parsed, 12345)
    }

    func testReadPIDFileToleratesTrailingWhitespace() throws {
        try "9999  \n\n".write(toFile: pidPath, atomically: true, encoding: .utf8)
        XCTAssertEqual(BiscuitsDaemon.readPIDFile(), 9999)
    }

    func testReadPIDFileReturnsNilOnGarbageContents() throws {
        try "not-a-number".write(toFile: pidPath, atomically: true, encoding: .utf8)
        XCTAssertNil(BiscuitsDaemon.readPIDFile())
    }

    // MARK: - unlink(2) semantics — what the signal handler relies on

    func testUnlinkRemovesAnExistingPIDFile() throws {
        try "999\n".write(toFile: pidPath, atomically: true, encoding: .utf8)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pidPath))

        // This is exactly the call the signal handler makes. We invoke it
        // directly to prove the deletion semantics it depends on actually
        // hold for the real PID-file path on this filesystem.
        let result = unlink(pidPath)
        XCTAssertEqual(result, 0, "unlink should succeed when the file exists")
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidPath))
    }

    func testUnlinkOnMissingFileIsHandledGracefully() {
        // Ensure absent.
        try? FileManager.default.removeItem(atPath: pidPath)
        // unlink on a missing path returns -1 with errno ENOENT — NOT a
        // crash. The signal handler ignores the return code (it's about to
        // `_exit` anyway) so this is the failure mode we're documenting:
        // unlink reports the absence, never traps.
        let result = unlink(pidPath)
        if result == -1 {
            XCTAssertEqual(errno, ENOENT, "Expected ENOENT for missing pid path")
        }
        // Either way: no crash, and the file is still absent.
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidPath))
    }
}
