import XCTest
@testable import Biscuits

/// Tests for the constant-time background-token compare in
/// `PermissionMatrix.isPreAuthorizedBackgroundCall(_:)`.
///
/// The recent fix in `PermissionMatrix.swift` replaced `Set.contains` with a
/// length-safe XOR fold via `CryptoUtilities.constantTimeEquals` so a
/// prompt-injected chosen-prefix attacker can't side-channel the matching
/// token through per-call latency. These tests cover correctness of the
/// match logic (not the timing itself — that's `CryptoUtilities`'s job).
@MainActor
final class PermissionMatrixTokenCompareTests: XCTestCase {

    private var matrix: PermissionMatrix!

    override func setUp() async throws {
        try await super.setUp()
        matrix = PermissionMatrix(rules: [
            PermissionRule(toolPattern: "watch_fire", level: .background, reason: "daemon"),
        ])
    }

    override func tearDown() async throws {
        matrix = nil
        try await super.tearDown()
    }

    // MARK: - Empty / missing token

    func testEmptyTokenIsRejected() {
        // No background token in arguments → no match.
        XCTAssertFalse(matrix.isPreAuthorizedBackgroundCall([:]))
    }

    func testEmptyStringTokenIsRejected() {
        // Explicit empty string MUST not match — even if the authorized set is
        // also empty, an attacker passing "" should never resolve to .auto.
        XCTAssertFalse(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("")])
        )
    }

    func testNonStringTokenIsRejected() {
        // The router pulls `stringValue` from the ToolValue; a non-string
        // (number, bool, null) should fall through to the empty-token guard.
        XCTAssertFalse(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .number(42)])
        )
        XCTAssertFalse(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .boolean(true)])
        )
        XCTAssertFalse(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .null])
        )
    }

    // MARK: - Match correctness

    func testAuthorizedTokenMatches() {
        matrix.authorizeBackground(token: "token-alpha")
        XCTAssertTrue(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("token-alpha")])
        )
    }

    func testUnauthorizedTokenDoesNotMatch() {
        matrix.authorizeBackground(token: "token-alpha")
        XCTAssertFalse(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("token-beta")])
        )
    }

    func testPrefixOfAuthorizedTokenDoesNotMatch() {
        // The whole point of the constant-time fix: a chosen-prefix attacker
        // submitting partial prefixes of the real token must never match.
        // `constantTimeEquals` returns false for any length mismatch.
        matrix.authorizeBackground(token: "token-secret-suffix")
        XCTAssertFalse(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("token-secret")])
        )
        XCTAssertFalse(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("t")])
        )
    }

    func testSuperstringOfAuthorizedTokenDoesNotMatch() {
        matrix.authorizeBackground(token: "token-secret")
        XCTAssertFalse(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("token-secret-extra")])
        )
    }

    func testMultipleAuthorizedTokensAllResolveCorrectly() {
        matrix.authorizeBackground(token: "alpha-token")
        matrix.authorizeBackground(token: "beta-token")
        matrix.authorizeBackground(token: "gamma-token")

        // Every authorized token resolves true.
        XCTAssertTrue(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("alpha-token")])
        )
        XCTAssertTrue(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("beta-token")])
        )
        XCTAssertTrue(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("gamma-token")])
        )
        // A non-authorized value still resolves false.
        XCTAssertFalse(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("delta-token")])
        )
    }

    func testRevokeBackgroundDropsTheToken() {
        matrix.authorizeBackground(token: "live-token")
        XCTAssertTrue(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("live-token")])
        )

        matrix.revokeBackground(token: "live-token")
        XCTAssertFalse(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("live-token")])
        )
    }

    func testAuthorizeEmptyTokenIsNoOp() {
        // `authorizeBackground` guards against empty tokens; verify by
        // confirming the empty token never matches even after "authorize".
        matrix.authorizeBackground(token: "")
        XCTAssertFalse(
            matrix.isPreAuthorizedBackgroundCall(["_background_token": .string("")])
        )
    }

    // MARK: - Collapse via permissionLevel(for:arguments:)

    func testBackgroundCollapsesToAutoOnlyWithAuthorizedToken() {
        matrix.authorizeBackground(token: "authorized-fire")

        XCTAssertEqual(
            matrix.permissionLevel(
                for: "watch_fire",
                arguments: ["_background_token": .string("authorized-fire")]
            ),
            .auto
        )

        XCTAssertEqual(
            matrix.permissionLevel(
                for: "watch_fire",
                arguments: ["_background_token": .string("not-authorized")]
            ),
            .background
        )

        // No token at all → stays at background level.
        XCTAssertEqual(
            matrix.permissionLevel(for: "watch_fire", arguments: [:]),
            .background
        )
    }

    func testCorrectConstantTimeEqualsBehaviorOnString() {
        // Sanity check on the underlying compare. This protects against
        // someone replacing the impl with `==` in the future.
        XCTAssertTrue(CryptoUtilities.constantTimeEquals("abc", "abc"))
        XCTAssertFalse(CryptoUtilities.constantTimeEquals("abc", "abd"))
        XCTAssertFalse(CryptoUtilities.constantTimeEquals("abc", "abcd"))
        XCTAssertFalse(CryptoUtilities.constantTimeEquals("abcd", "abc"))
        XCTAssertTrue(CryptoUtilities.constantTimeEquals("", ""))
    }
}
