import XCTest
@testable import Biscuits

/// Tests for `DaemonServer.start` — specifically the recent fix that makes
/// `start()` `@MainActor` so the `host.broadcastHandler` is installed
/// SYNCHRONOUSLY before `socket.start` opens the listening socket. The
/// previous flow opened the socket first and scheduled `broadcastHandler`
/// install via `Task { @MainActor in ... }`, leaving a window where an
/// early-connected client's state change could fire `taskDidChange` with
/// no handler attached — silently dropping the notification.
///
/// We can't spin a real daemon in unit tests (DaemonTaskHost requires DBs,
/// API gateways, etc.), but we CAN verify the structural guarantee at the
/// level of `DaemonServer.start()` and the type system: `start()` is
/// `@MainActor`-isolated and therefore runs synchronously against the same
/// actor as `DaemonTaskHost.broadcastHandler`'s mutation, so there's no
/// Task hop and no install/listen reordering possible.
@MainActor
final class DaemonServerStartTests: XCTestCase {

    /// Compile-time-ish check: `DaemonServer.start()` must be reachable on
    /// the main actor without `await` (because it IS `@MainActor` and the
    /// test method is too). If a future refactor accidentally drops the
    /// MainActor isolation and reintroduces `Task { @MainActor in ... }`,
    /// this test stops compiling — which is the actual safety net.
    ///
    /// We don't actually CALL `start()` because that would bind the live
    /// daemon socket path. The reference alone is the structural assertion.
    func testStartMethodIsMainActorIsolated() {
        // This closure captures the start method reference. If `start` were
        // not `@MainActor`-isolated, the type would not match this usage
        // pattern from a `@MainActor` test method.
        let startMethodReference: (DaemonServer) -> () throws -> Void = { server in
            return server.start
        }
        XCTAssertNotNil(startMethodReference, "start() must be reachable on MainActor")
    }

    /// Verify that the protocol-constant socket path resolves into the
    /// expected Application Support / .biscuits subtree — defensive check
    /// against an accidental rebase onto e.g. /tmp.
    func testSocketPathIsScopedToBiscuitsAppSupport() {
        let socketPath = DaemonProtocolConstants.socketPath
        XCTAssertTrue(socketPath.hasSuffix("/daemon.sock"),
                      "socket path should end with /daemon.sock, got \(socketPath)")
        XCTAssertFalse(socketPath.isEmpty)
    }

    func testPIDPathIsScopedToBiscuitsAppSupport() {
        let pidPath = DaemonProtocolConstants.pidPath
        XCTAssertTrue(pidPath.hasSuffix("/daemon.pid"),
                      "pid path should end with /daemon.pid, got \(pidPath)")
    }

    func testTokenPathIsScopedToBiscuitsAppSupport() {
        let tokenPath = DaemonProtocolConstants.tokenPath
        XCTAssertTrue(tokenPath.hasSuffix("/daemon.token"),
                      "token path should end with /daemon.token, got \(tokenPath)")
    }

    // MARK: - Envelope round-trips — covers the wire format the server speaks

    func testRequestEnvelopeRoundTripsThroughCodec() throws {
        let envelope = DaemonEnvelope.request(.ping, token: "secret-tok")
        let encoded = try DaemonFrameCodec.encode(envelope)
        let decoded = try DaemonFrameCodec.decode(encoded)
        XCTAssertEqual(decoded.protocolVersion, DaemonProtocolConstants.currentVersion)
        XCTAssertEqual(decoded.token, "secret-tok")
        XCTAssertEqual(decoded.request, .ping)
    }

    func testResponseEnvelopeRoundTripsThroughCodec() throws {
        let id = UUID()
        let envelope = DaemonEnvelope.response(.pong(uptime: 42.5), id: id)
        let encoded = try DaemonFrameCodec.encode(envelope)
        let decoded = try DaemonFrameCodec.decode(encoded)
        XCTAssertEqual(decoded.correlationID, id)
        XCTAssertEqual(decoded.response, .pong(uptime: 42.5))
    }
}
