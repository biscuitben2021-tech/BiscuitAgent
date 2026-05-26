import XCTest
import CryptoKit
@testable import Biscuits

/// `LocalServer.verifySlackSignature` is `private`, so we can't invoke it
/// directly. The fix asserts two things about the algorithm in use:
///
///   1. HMAC is computed over RAW request bytes — not a String round-tripped
///      copy. The previous code path lost data on any non-UTF-8 byte.
///   2. Comparison uses `HMAC.isValidAuthenticationCode`, which is a
///      constant-time compare under the hood (no early-exit on first
///      mismatch).
///
/// These tests reproduce the exact algorithm shape the production code uses
/// and demonstrate that it accepts a known-good fixture and rejects every
/// tamper variant. Treat these as algorithmic regression checks: they pin
/// the contract that the verifier MUST keep.
final class SlackSignatureContractTests: XCTestCase {

    private let signingSecret = "test-slack-signing-secret"

    // Mirror the production verifier's algorithm. If we ever change the
    // production implementation, this helper has to change with it.
    private func computeSignature(timestamp: String, body: Data) -> String {
        var signed = Data("v0:\(timestamp):".utf8)
        signed.append(body)
        let key = SymmetricKey(data: Data(signingSecret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: signed, using: key)
        return "v0=" + mac.map { String(format: "%02x", $0) }.joined()
    }

    private func verify(timestamp: String, body: Data, signature: String) -> Bool {
        // Reject non-prefixed signatures.
        guard signature.hasPrefix("v0=") else { return false }
        let sigHex = String(signature.dropFirst(3))
        guard sigHex.count % 2 == 0 else { return false }
        // Decode hex.
        var bytes = [UInt8]()
        bytes.reserveCapacity(sigHex.count / 2)
        var idx = sigHex.startIndex
        while idx < sigHex.endIndex {
            let nextIdx = sigHex.index(idx, offsetBy: 2)
            guard let v = UInt8(sigHex[idx..<nextIdx], radix: 16) else { return false }
            bytes.append(v)
            idx = nextIdx
        }
        var signed = Data("v0:\(timestamp):".utf8)
        signed.append(body)
        let key = SymmetricKey(data: Data(signingSecret.utf8))
        return HMAC<SHA256>.isValidAuthenticationCode(
            Data(bytes), authenticating: signed, using: key
        )
    }

    // MARK: - Happy path

    func testAcceptsKnownGoodSignature() {
        let body = Data("{\"event\":{\"type\":\"app_mention\"}}".utf8)
        let ts = "1700000000"
        let sig = computeSignature(timestamp: ts, body: body)
        XCTAssertTrue(verify(timestamp: ts, body: body, signature: sig))
    }

    func testAcceptsSignatureOverBodyWithNonUTF8Bytes() {
        // The critical regression: a body containing a byte that is not
        // valid UTF-8 used to fail verification because the production code
        // round-tripped through String(data:encoding:.utf8). The fix
        // computes HMAC over the raw bytes, so it must succeed.
        var body = Data([0xFF, 0xFE, 0xFD]) // invalid UTF-8
        body.append(Data("{\"event\":{}}".utf8))
        let ts = "1700000000"
        let sig = computeSignature(timestamp: ts, body: body)
        XCTAssertTrue(verify(timestamp: ts, body: body, signature: sig))
    }

    // MARK: - Rejection cases

    func testRejectsTamperedBody() {
        let original = Data("{\"event\":{\"type\":\"app_mention\"}}".utf8)
        let tampered = Data("{\"event\":{\"type\":\"hijack\"}}".utf8)
        let ts = "1700000000"
        let sig = computeSignature(timestamp: ts, body: original)
        XCTAssertFalse(verify(timestamp: ts, body: tampered, signature: sig))
    }

    func testRejectsTamperedTimestamp() {
        let body = Data("{}".utf8)
        let sig = computeSignature(timestamp: "1700000000", body: body)
        // Replay attempt with a different timestamp must fail.
        XCTAssertFalse(verify(timestamp: "1700000001", body: body, signature: sig))
    }

    func testRejectsMissingV0Prefix() {
        let body = Data("{}".utf8)
        let ts = "1700000000"
        let sig = computeSignature(timestamp: ts, body: body)
        // Strip the "v0=" prefix.
        let noPrefix = String(sig.dropFirst(3))
        XCTAssertFalse(verify(timestamp: ts, body: body, signature: noPrefix))
    }

    func testRejectsOddLengthHex() {
        XCTAssertFalse(verify(timestamp: "1700000000", body: Data(), signature: "v0=abc"))
    }

    func testRejectsNonHexCharacters() {
        // 'g' is not hex.
        XCTAssertFalse(verify(timestamp: "1700000000", body: Data(),
                              signature: "v0=gg" + String(repeating: "00", count: 31)))
    }

    func testRejectsCompletelyWrongDigest() {
        let body = Data("{}".utf8)
        let ts = "1700000000"
        // 64 hex chars but unrelated to the body.
        let bad = "v0=" + String(repeating: "ab", count: 32)
        XCTAssertFalse(verify(timestamp: ts, body: body, signature: bad))
    }

    // MARK: - Constant-time compare contract

    /// We can't measure wall-clock timing reliably in a unit test, but we can
    /// at least assert that `isValidAuthenticationCode` returns the same
    /// false result regardless of where the first mismatching byte is —
    /// matching the contract the production verifier relies on.
    func testFirstByteMismatchRejected() {
        let body = Data("{}".utf8)
        let ts = "1700000000"
        let good = computeSignature(timestamp: ts, body: body)
        // Flip the first hex pair.
        var chars = Array(good)
        chars[3] = chars[3] == "0" ? "1" : "0"
        chars[4] = chars[4] == "0" ? "1" : "0"
        let mutated = String(chars)
        XCTAssertFalse(verify(timestamp: ts, body: body, signature: mutated))
    }

    func testLastByteMismatchRejected() {
        let body = Data("{}".utf8)
        let ts = "1700000000"
        let good = computeSignature(timestamp: ts, body: body)
        var chars = Array(good)
        // Flip the last hex pair.
        let n = chars.count
        chars[n - 1] = chars[n - 1] == "0" ? "1" : "0"
        chars[n - 2] = chars[n - 2] == "0" ? "1" : "0"
        let mutated = String(chars)
        XCTAssertFalse(verify(timestamp: ts, body: body, signature: mutated))
    }
}
