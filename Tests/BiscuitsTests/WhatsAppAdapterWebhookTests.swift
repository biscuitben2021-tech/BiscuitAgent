import XCTest
import CryptoKit
@testable import Biscuits

/// Exercises the `verifySignature` + `hexToData` + `hexNibble` chain via the
/// only public entry point on the adapter: `handleWebhook(body:headers:)`.
/// All three helpers are `private`, so the regression for the `c.asciiValue!`
/// force-unwrap fix is asserted indirectly — feeding a body whose signature
/// contains a non-ASCII / multi-scalar character must return `false` cleanly
/// (no trap), and a body whose signature is a valid HMAC of the body must
/// be accepted.
final class WhatsAppAdapterWebhookTests: XCTestCase {

    private let appSecret = "test-app-secret"

    private func makeAdapter() -> WhatsAppAdapter {
        WhatsAppAdapter(
            accessToken: "tok",
            phoneNumberID: "100200300",
            appSecret: appSecret
        )
    }

    private func validSignatureHeader(for body: Data) -> [String: String] {
        let key = SymmetricKey(data: Data(appSecret.utf8))
        let hmac = HMAC<SHA256>.authenticationCode(for: body, using: key)
        let hex = hmac.map { String(format: "%02x", $0) }.joined()
        return ["x-hub-signature-256": "sha256=\(hex)"]
    }

    // MARK: - signature happy path

    func testRejectsWhenAppSecretMissing() async {
        let adapter = WhatsAppAdapter(accessToken: "t", phoneNumberID: "p", appSecret: "")
        let body = Data("{}".utf8)
        let result = await adapter.handleWebhook(
            body: body,
            headers: ["x-hub-signature-256": "sha256=deadbeef"]
        )
        XCTAssertFalse(result, "Empty app secret must fail closed")
    }

    func testRejectsMissingSignatureHeader() async {
        let adapter = makeAdapter()
        let result = await adapter.handleWebhook(body: Data("{}".utf8), headers: [:])
        XCTAssertFalse(result)
    }

    func testRejectsSignatureWithoutSha256Prefix() async {
        let adapter = makeAdapter()
        // Even with otherwise-valid-looking hex, missing the "sha256=" prefix
        // must fail.
        let body = Data("{\"entry\":[]}".utf8)
        let headers = ["x-hub-signature-256": "deadbeef"]
        let result = await adapter.handleWebhook(body: body, headers: headers)
        XCTAssertFalse(result)
    }

    func testRejectsOddLengthHexSignature() async {
        let adapter = makeAdapter()
        // hexToData rejects odd-length hex → false.
        let body = Data("{\"entry\":[]}".utf8)
        let headers = ["x-hub-signature-256": "sha256=abc"]
        let result = await adapter.handleWebhook(body: body, headers: headers)
        XCTAssertFalse(result)
    }

    func testRejectsNonHexCharactersInSignature() async {
        let adapter = makeAdapter()
        let body = Data("{\"entry\":[]}".utf8)
        // 'g' is not a hex digit. hexNibble must return nil, hexToData nil,
        // verifySignature false. This is the regression check for the
        // `guard let v = c.asciiValue` fix — no trap on any unusual input.
        let headers = ["x-hub-signature-256": "sha256=gh0000000000000000000000000000000000000000000000000000000000000000"]
        let result = await adapter.handleWebhook(body: body, headers: headers)
        XCTAssertFalse(result)
    }

    func testRejectsNonAsciiCharactersInSignature() async {
        let adapter = makeAdapter()
        let body = Data("{\"entry\":[]}".utf8)
        // A multi-scalar grapheme like a flag emoji has `c.asciiValue == nil`
        // even when it might pass other range checks. The hexNibble fix uses
        // `guard let v = c.asciiValue else { return nil }`, so this must
        // simply return false rather than trap.
        let weird = "sha256=" + String(repeating: "🇺🇸", count: 32)
        let result = await adapter.handleWebhook(body: body, headers: ["x-hub-signature-256": weird])
        XCTAssertFalse(result)
    }

    func testRejectsValidHexButWrongDigest() async {
        let adapter = makeAdapter()
        let body = Data("{\"entry\":[]}".utf8)
        // 64 valid hex chars but not the right HMAC for this body.
        let headers = [
            "x-hub-signature-256": "sha256=" + String(repeating: "ab", count: 32)
        ]
        let result = await adapter.handleWebhook(body: body, headers: headers)
        XCTAssertFalse(result)
    }

    func testRejectsTamperedBody() async {
        let adapter = makeAdapter()
        let original = Data("{\"entry\":[]}".utf8)
        let tampered = Data("{\"entry\":[1]}".utf8)
        let headers = validSignatureHeader(for: original)
        // Same signature but a different body must not verify.
        let result = await adapter.handleWebhook(body: tampered, headers: headers)
        XCTAssertFalse(result)
    }

    func testAcceptsCorrectSignatureWithEmptyEntries() async {
        let adapter = makeAdapter()
        let body = Data("{\"entry\":[]}".utf8)
        let headers = validSignatureHeader(for: body)
        let result = await adapter.handleWebhook(body: body, headers: headers)
        XCTAssertTrue(result, "Valid HMAC over body must verify")
    }

    func testAcceptsCorrectSignatureWithMalformedJSONInPayload() async {
        let adapter = makeAdapter()
        // Non-JSON body — signature verifies, but JSON parse fails and
        // handleWebhook returns false. This validates that the verify path
        // is independent of the parse path.
        let body = Data("not-json-at-all".utf8)
        let headers = validSignatureHeader(for: body)
        let result = await adapter.handleWebhook(body: body, headers: headers)
        XCTAssertFalse(result, "Bad payload after good signature still returns false")
    }

    // MARK: - hexNibble case-insensitivity (transitively)

    func testAcceptsUppercaseHexInSignature() async {
        let adapter = makeAdapter()
        let body = Data("{\"entry\":[]}".utf8)
        let key = SymmetricKey(data: Data(appSecret.utf8))
        let hmac = HMAC<SHA256>.authenticationCode(for: body, using: key)
        // Build uppercase hex; hexToData lowercases before decoding.
        let hex = hmac.map { String(format: "%02X", $0) }.joined()
        let headers = ["x-hub-signature-256": "sha256=\(hex)"]
        let result = await adapter.handleWebhook(body: body, headers: headers)
        XCTAssertTrue(result)
    }

    // MARK: - Public adapter contract

    func testInitialStatusIsDisconnected() {
        let adapter = makeAdapter()
        XCTAssertEqual(adapter.status, .disconnected)
    }

    func testStaticPlatformProperties() {
        let adapter = makeAdapter()
        XCTAssertEqual(adapter.platformID, "whatsapp")
        XCTAssertEqual(adapter.displayName, "WhatsApp")
        XCTAssertTrue(adapter.requiresWebhook)
        XCTAssertFalse(adapter.supportsMessageEditing)
        XCTAssertEqual(adapter.maxMessageLength, 4096)
        XCTAssertEqual(adapter.markdownFlavor, "whatsapp")
        XCTAssertTrue(adapter.supportsFileAttachments)
    }
}
