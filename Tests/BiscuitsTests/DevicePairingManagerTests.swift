import XCTest
import CryptoKit
@testable import Biscuits

/// Tests for DevicePairingManager — token hashing, validation, and security properties.
/// Priority: MEDIUM. Raw tokens on disk are a credential leak if the file is exfiltrated.
final class DevicePairingManagerTests: XCTestCase {

    // MARK: - Token Stored as Hash

    func testTokenStoredAsHash() throws {
        // When a PairedDevice is created, its tokenHash should be a SHA-256 hex digest,
        // and when encoded to JSON, the pairingToken field should be empty (not the raw token).
        let device = PairedDevice(name: "Test iPhone")

        // The raw token is available transiently
        XCTAssertFalse(device.pairingToken.isEmpty, "Raw token should be present immediately after init")

        // The hash should be a 64-character hex string (SHA-256 = 32 bytes = 64 hex chars)
        XCTAssertEqual(device.tokenHash.count, 64,
                      "Token hash should be 64 hex characters (SHA-256)")
        XCTAssertTrue(device.tokenHash.allSatisfy { $0.isHexDigit },
                     "Token hash should contain only hex characters")

        // When encoded, the pairingToken field should be empty
        let encoder = JSONEncoder()
        let data = try encoder.encode(device)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        XCTAssertEqual(json?["pairingToken"] as? String, "",
                      "Encoded pairingToken must be empty — raw token must NOT be persisted")
        XCTAssertEqual(json?["tokenHash"] as? String, device.tokenHash,
                      "Encoded tokenHash must match the original hash")
    }

    // MARK: - Valid Token Matches Hash

    func testValidTokenMatchesHash() {
        let device = PairedDevice(name: "Test Device")
        let rawToken = device.pairingToken

        // Compute hash the same way the manager does
        let expectedHash = PairedDevice.hashToken(rawToken)
        XCTAssertEqual(device.tokenHash, expectedHash,
                      "Token hash should match SHA-256 of raw token")

        // Verify the hash algorithm matches CryptoKit SHA256
        let digest = SHA256.hash(data: Data(rawToken.utf8))
        let manualHash = digest.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(device.tokenHash, manualHash,
                      "Hash should be SHA-256 hex digest via CryptoKit")
    }

    // MARK: - Invalid Token Rejects

    func testInvalidTokenRejects() {
        let device = PairedDevice(name: "Test Device")

        // A wrong token should produce a different hash
        let wrongToken = "completely_wrong_token_value"
        let wrongHash = PairedDevice.hashToken(wrongToken)
        XCTAssertNotEqual(wrongHash, device.tokenHash,
                         "Hash of a different token must not match")

        // Empty token should produce a hash that doesn't match any real token
        let emptyHash = PairedDevice.hashToken("")
        XCTAssertFalse(emptyHash.isEmpty, "Hash of empty string should still produce a digest")
        XCTAssertNotEqual(emptyHash, device.tokenHash,
                         "Hash of empty string must not match a real token's hash")

        // Slightly modified token (off by one character) should fail
        let rawToken = device.pairingToken
        let modifiedToken = rawToken + "x"
        let modifiedHash = PairedDevice.hashToken(modifiedToken)
        XCTAssertNotEqual(modifiedHash, device.tokenHash,
                         "Even a single character change must produce a different hash")
    }
}
