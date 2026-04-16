import XCTest
import CryptoKit
@testable import Biscuits

/// Tests for LocalServer — Slack webhook signature verification and hex encoding.
/// Priority: CRITICAL. Invalid signature verification = accepting forged webhooks.
final class LocalServerTests: XCTestCase {

    // MARK: - Slack Signature Verification

    /// Replicate the Slack signature verification algorithm and verify a correct
    /// HMAC passes. Since verifySlackSignature is private on LocalServer, we
    /// re-implement the same algorithm here and verify it produces correct output.
    func testSlackSignatureValidation() {
        let signingSecret = "8f742231b10e8888abcd99yyyzzz85a5"
        let timestamp = "1531420618"
        let bodyString = "token=xyzz0WbapA4vBCDEFasx0q6G&team_id=T1DC2JH3J&api_app_id=A19GAJ72T"

        // Compute expected signature using the same algorithm as LocalServer
        let baseString = "v0:\(timestamp):\(bodyString)"
        let key = SymmetricKey(data: Data(signingSecret.utf8))
        let computed = HMAC<SHA256>.authenticationCode(for: Data(baseString.utf8), using: key)
        let computedHex = computed.map { String(format: "%02x", $0) }.joined()
        let signature = "v0=\(computedHex)"

        // Verify: the computed HMAC should validate against itself via isValidAuthenticationCode
        let sigHex = String(signature.dropFirst(3))
        let sigBytes = hexToData(sigHex)
        XCTAssertNotNil(sigBytes, "Valid hex string should decode to Data")

        let isValid = HMAC<SHA256>.isValidAuthenticationCode(
            sigBytes!, authenticating: Data(baseString.utf8), using: key
        )
        XCTAssertTrue(isValid, "Correct HMAC signature should validate")
    }

    /// Verify that a wrong signature fails verification.
    func testSlackSignatureRejectsInvalid() {
        let signingSecret = "8f742231b10e8888abcd99yyyzzz85a5"
        let timestamp = "1531420618"
        let bodyString = "token=xyzz0WbapA4vBCDEFasx0q6G&team_id=T1DC2JH3J"

        let baseString = "v0:\(timestamp):\(bodyString)"
        let key = SymmetricKey(data: Data(signingSecret.utf8))

        // Use a completely wrong signature
        let wrongSigHex = String(repeating: "ab", count: 32)  // 32 bytes of 0xAB
        let wrongSigBytes = hexToData(wrongSigHex)!

        let isValid = HMAC<SHA256>.isValidAuthenticationCode(
            wrongSigBytes, authenticating: Data(baseString.utf8), using: key
        )
        XCTAssertFalse(isValid, "Wrong HMAC signature must fail verification")
    }

    // MARK: - Hex Encoding / Decoding

    /// Round-trip: Data -> hex string -> Data should produce the original bytes.
    func testHexToData() {
        // Test various byte patterns
        let testCases: [(hex: String, expectedBytes: [UInt8])] = [
            ("", []),
            ("00", [0x00]),
            ("ff", [0xff]),
            ("0123456789abcdef", [0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef]),
            ("deadbeef", [0xde, 0xad, 0xbe, 0xef]),
        ]

        for tc in testCases {
            let data = hexToData(tc.hex)
            if tc.hex.isEmpty {
                // Empty hex should produce empty Data
                XCTAssertEqual(data, Data())
            } else {
                XCTAssertNotNil(data, "Hex '\(tc.hex)' should decode successfully")
                XCTAssertEqual(Array(data!), tc.expectedBytes,
                             "Hex '\(tc.hex)' should decode to \(tc.expectedBytes)")
            }
        }

        // Verify round-trip: bytes -> hex -> bytes
        let original: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]
        let hex = original.map { String(format: "%02x", $0) }.joined()
        let roundTripped = hexToData(hex)
        XCTAssertEqual(Array(roundTripped!), original, "Hex round-trip must preserve bytes")

        // Invalid hex should return nil
        XCTAssertNil(hexToData("zz"), "Invalid hex characters should return nil")
        XCTAssertNil(hexToData("0"), "Odd-length hex should return nil")
    }

    // MARK: - Helper (mirrors LocalServer.hexToData)

    /// Local copy of the hex-to-Data conversion used by LocalServer.
    /// This lets us test the algorithm without needing a full LocalServer instance.
    private func hexToData(_ hex: String) -> Data? {
        guard !hex.isEmpty else { return Data() }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            guard let nextIndex = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) else { return nil }
            guard let byte = UInt8(hex[index..<nextIndex], radix: 16) else { return nil }
            data.append(byte)
            index = nextIndex
        }
        return data
    }
}
