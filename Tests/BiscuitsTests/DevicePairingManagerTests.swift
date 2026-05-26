import XCTest
import CryptoKit
@testable import Biscuits

/// Tests for `DevicePairingManager`:
///
///  - `validatePIN` uses constant-time compare (`CryptoUtilities` —
///    we observe the result correctness here; the timing property is
///    pinned in `CryptoUtilitiesConstantTimeTests`).
///  - `isValidToken` accepts only tokens whose SHA-256 hash matches a
///    paired device's `tokenHash`. The raw token is never persisted.
///  - `PairedDevice.hashToken` is a stable SHA-256 hex digest.
///  - `pair(deviceName:)` regenerates the PIN so the same code can't be
///    reused (defense-in-depth).
///
/// We cannot peek at the on-disk file's permissions reliably from a unit
/// test because `DevicePairingManager` writes to a shared
/// `BiscuitsStorage.directory(named: "v2")` location; the 0600 atomic-
/// write path is pinned by the umask-wrap in `saveDevices()`. Instead we
/// observe the externally-visible contract: the raw `pairingToken` is
/// dropped from `PairedDevice` after a re-decode round-trip.
@MainActor
final class DevicePairingManagerTests: XCTestCase {

    private var manager: DevicePairingManager!

    override func setUp() async throws {
        try await super.setUp()
        manager = DevicePairingManager()
        // Unpair any persisted devices left over from a previous run so each
        // test starts with a clean slate. The manager loads from
        // BiscuitsStorage on init, which is shared across the test suite.
        for device in manager.pairedDevices {
            manager.unpair(deviceID: device.id)
        }
    }

    override func tearDown() async throws {
        // Clean up any pairings we created so we don't leak state between
        // test runs that share the BiscuitsStorage directory.
        if let m = manager {
            for device in m.pairedDevices {
                m.unpair(deviceID: device.id)
            }
        }
        manager = nil
        try await super.tearDown()
    }

    // MARK: - PIN

    func testValidatePINReturnsTrueForCurrentPIN() {
        let pin = manager.currentPIN
        XCTAssertTrue(manager.validatePIN(pin))
    }

    func testValidatePINReturnsFalseForWrongPIN() {
        // The PIN is 6 digits — flip a single character to a guaranteed
        // mismatch. Building from the actual current PIN avoids a 1-in-a-
        // million flake where the random PIN equals our guess.
        let pin = manager.currentPIN
        let mismatch: String = {
            guard let first = pin.first else { return "000000" }
            let nextDigit = (Int(String(first))! + 1) % 10
            return "\(nextDigit)" + pin.dropFirst()
        }()
        XCTAssertNotEqual(mismatch, pin, "Test setup must produce a different PIN")
        XCTAssertFalse(manager.validatePIN(mismatch))
    }

    func testValidatePINReturnsFalseForLengthMismatch() {
        XCTAssertFalse(manager.validatePIN(""))
        XCTAssertFalse(manager.validatePIN("1"))
        // A 7-digit value extending the real PIN would have bypassed the
        // length check before the constant-time fix; the fold guards it.
        XCTAssertFalse(manager.validatePIN(manager.currentPIN + "0"))
    }

    func testPairRegeneratesPIN() {
        let before = manager.currentPIN
        _ = manager.pair(deviceName: "Test iPhone")
        let after = manager.currentPIN
        XCTAssertNotEqual(before, after,
                          "Successful pairing must invalidate the used PIN.")
    }

    // MARK: - Token hashing

    func testHashTokenIsStableSHA256Hex() {
        let token = "abc-123-def-456"
        // Compute the expected SHA-256 hex digest using the same primitive
        // the production code uses.
        let expected = SHA256.hash(data: Data(token.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        XCTAssertEqual(PairedDevice.hashToken(token), expected)
        // Stable across calls.
        XCTAssertEqual(PairedDevice.hashToken(token), PairedDevice.hashToken(token))
    }

    func testIsValidTokenAcceptsTheTokenReturnedByPair() {
        let device = manager.pair(deviceName: "iPad")
        // The pair() return ALWAYS has a populated raw `pairingToken` —
        // this is the only moment we'll see it. Verify the manager
        // recognises it.
        XCTAssertFalse(device.pairingToken.isEmpty,
                       "pair() return must transiently include the raw token.")
        XCTAssertTrue(manager.isValidToken(device.pairingToken))
    }

    func testIsValidTokenRejectsUnknownToken() {
        _ = manager.pair(deviceName: "iPad")
        XCTAssertFalse(manager.isValidToken("not-a-real-token-aaaaaaaa"))
        XCTAssertFalse(manager.isValidToken(""))
    }

    func testIsValidTokenRejectsTheHashItself() {
        // Submitting the stored hash MUST NOT authenticate — the hash is
        // what's on disk, the wire credential is the raw token.
        let device = manager.pair(deviceName: "iPad")
        XCTAssertFalse(manager.isValidToken(device.tokenHash),
                       "Submitting the hash itself must not authenticate (defeats the purpose of hashing).")
    }

    func testUnpairRemovesTheDevice() {
        let device = manager.pair(deviceName: "iPad")
        XCTAssertTrue(manager.isValidToken(device.pairingToken))
        manager.unpair(deviceID: device.id)
        XCTAssertFalse(manager.isValidToken(device.pairingToken))
    }

    // MARK: - Persistence-side contract: raw token not encoded

    func testEncodedPairedDeviceDoesNotIncludeRawToken() throws {
        let device = manager.pair(deviceName: "iPhone X")
        let encoded = try JSONEncoder().encode(device)
        // The custom `encode(to:)` writes an empty string for pairingToken.
        // Round-trip through JSON and confirm.
        let raw = String(data: encoded, encoding: .utf8) ?? ""
        XCTAssertTrue(raw.contains("\"pairingToken\":\"\""),
                      "PairedDevice encoder MUST emit empty string for pairingToken; got: \(raw)")
        XCTAssertFalse(raw.contains(device.pairingToken),
                       "Raw token bytes must not survive the encoder.")

        // The decoded device retains the hash (so auth works on next load)
        // but has no raw token.
        let decoded = try JSONDecoder().decode(PairedDevice.self, from: encoded)
        XCTAssertEqual(decoded.tokenHash, device.tokenHash)
        XCTAssertTrue(decoded.pairingToken.isEmpty,
                      "Decoded device must NOT carry a raw token.")
    }
}
