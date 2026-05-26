import XCTest
import Darwin
@testable import Biscuits

/// Tests for `UnixSocketConnection` — the framed reader/writer used by both
/// `DaemonServer` and `DaemonClient`.
///
/// Recent bug fixes covered here:
///   - `readExactly(0)` zero-byte short-circuit (no force-unwrap of a nil
///     `baseAddress`).
///   - `writeAll(Data())` empty-data short-circuit (same force-unwrap guard).
///   - `peerClosed` surfaces from a clean EOF before any frame data.
///
/// We avoid binding to a real Unix socket path (which conflicts with
/// concurrent test runs and the live daemon's socket node). Instead we use
/// `socketpair(2)` to create a connected pair of file descriptors — same
/// semantics, no filesystem interaction.
final class UnixSocketTransportTests: XCTestCase {

    /// Make a connected pair of SOCK_STREAM unix domain sockets. Returns
    /// `(serverFD, clientFD)`. Closing the connection closes the fd.
    private func makeSocketPair() throws -> (Int32, Int32) {
        var fds: [Int32] = [-1, -1]
        let r = fds.withUnsafeMutableBufferPointer { buf in
            socketpair(AF_UNIX, SOCK_STREAM, 0, buf.baseAddress)
        }
        if r != 0 {
            throw NSError(
                domain: "UnixSocketTransportTests",
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))]
            )
        }
        return (fds[0], fds[1])
    }

    // MARK: - readExactly zero-byte short-circuit

    func testReadExactlyZeroBytesReturnsEmptyDataWithoutTouchingTheSocket() throws {
        let (a, _) = try makeSocketPair()
        let conn = UnixSocketConnection(fd: a)
        defer { conn.close() }

        // No bytes written; this must NOT block and must NOT crash.
        // Before the fix, `Data(count: 0).withUnsafeMutableBytes { ... }`
        // produced a nil `baseAddress`, and the force-unwrap inside the
        // function trapped at `bindMemory(...).baseAddress!`. The fix
        // early-returns at count==0.
        let result = try conn.readExactly(0)
        XCTAssertEqual(result, Data())
        XCTAssertEqual(result.count, 0)
    }

    // MARK: - writeAll empty-data short-circuit

    func testWriteAllEmptyDataReturnsImmediately() throws {
        let (a, _) = try makeSocketPair()
        let conn = UnixSocketConnection(fd: a)
        defer { conn.close() }

        // Must NOT crash on empty input. Before the fix, `Data().withUnsafeBytes`
        // had a nil base pointer and the force-unwrap trapped.
        XCTAssertNoThrow(try conn.writeAll(Data()))
    }

    // MARK: - Frame round-trip — proves writeAll/readExactly compose

    func testFrameRoundTripThroughSocketPair() throws {
        let (a, b) = try makeSocketPair()
        let writer = UnixSocketConnection(fd: a)
        let reader = UnixSocketConnection(fd: b)
        defer { writer.close(); reader.close() }

        let payload = "hello, daemon".data(using: .utf8)!
        try writer.writeFrame(payload)
        let got = try reader.readFrame()
        XCTAssertEqual(got, payload)
    }

    func testEmptyFrameRoundTripDoesNotCrash() throws {
        let (a, b) = try makeSocketPair()
        let writer = UnixSocketConnection(fd: a)
        let reader = UnixSocketConnection(fd: b)
        defer { writer.close(); reader.close() }

        // A 4-byte length prefix of zero, payload omitted. The reader's
        // `readFrame` early-returns at length==0 — proves the zero-length
        // path doesn't reach the (formerly unsafe) `readExactly` body.
        try writer.writeFrame(Data())
        let got = try reader.readFrame()
        XCTAssertEqual(got, Data())
    }

    // MARK: - Peer close surfaces as peerClosed

    func testReadExactlyOnClosedPeerThrowsPeerClosed() throws {
        let (a, b) = try makeSocketPair()
        let reader = UnixSocketConnection(fd: a)
        defer { reader.close() }

        // Close the other side cleanly with NO data written. The reader's
        // first read() should return 0 (EOF), which the wrapper translates
        // to `UnixSocketError.peerClosed`.
        Darwin.close(b)

        XCTAssertThrowsError(try reader.readExactly(4)) { error in
            guard let sockErr = error as? UnixSocketError,
                  case .peerClosed = sockErr else {
                XCTFail("Expected .peerClosed, got \(error)")
                return
            }
        }
    }

    // MARK: - Double-close safety

    func testDoubleCloseIsHarmless() throws {
        let (a, _) = try makeSocketPair()
        let conn = UnixSocketConnection(fd: a)
        XCTAssertFalse(conn.isClosed)
        conn.close()
        XCTAssertTrue(conn.isClosed)
        // Second close must not crash and the flag stays true.
        conn.close()
        XCTAssertTrue(conn.isClosed)
    }
}
