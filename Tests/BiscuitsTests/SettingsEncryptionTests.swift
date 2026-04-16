import XCTest
@testable import Biscuits

/// Tests for SettingsEncryption — AES-256-GCM encrypt/decrypt with Keychain-backed key.
/// Priority: MEDIUM. Broken encryption means sensitive settings are stored in cleartext.
final class SettingsEncryptionTests: XCTestCase {

    // MARK: - Encrypt then Decrypt round-trip

    func testEncryptDecryptRoundTrip() {
        let plaintext = "my-secret-api-endpoint.internal.company.com"

        let encrypted = SettingsEncryption.encrypt(plaintext)

        // The encrypted value must have the "ENC:" prefix
        XCTAssertTrue(encrypted.hasPrefix("ENC:"),
                     "Encrypted value must start with 'ENC:' prefix")
        XCTAssertNotEqual(encrypted, plaintext,
                         "Encrypted value must differ from plaintext")

        // Decrypt should return the original
        let decrypted = SettingsEncryption.decrypt(encrypted)
        XCTAssertEqual(decrypted, plaintext,
                      "Decrypted value must match original plaintext")

        // isEncrypted check
        XCTAssertTrue(SettingsEncryption.isEncrypted(encrypted))
        XCTAssertFalse(SettingsEncryption.isEncrypted(plaintext))

        // Empty string round-trip
        let emptyEncrypted = SettingsEncryption.encrypt("")
        XCTAssertEqual(emptyEncrypted, "", "Encrypting empty string should return empty")
    }

    // MARK: - Unencrypted value passes through

    func testUnencryptedValuePassesThrough() {
        // Values without the "ENC:" prefix should be returned as-is.
        // This is the backward-compatibility path for pre-encryption settings.
        let plainValues = [
            "smtp.gmail.com",
            "api.openai.com",
            "",
            "a-key-without-enc-prefix",
            "ENC",       // "ENC" without colon should pass through
            "ENCRYPTED", // Similar prefix but not "ENC:"
        ]

        for value in plainValues {
            let result = SettingsEncryption.decrypt(value)
            XCTAssertEqual(result, value,
                          "Value '\(value)' without 'ENC:' prefix should pass through unchanged")
        }
    }

    // MARK: - Different encryptions produce different ciphertext (randomness/nonce)

    func testDifferentKeysProduceDifferentCiphertext() {
        let plaintext = "the same secret value"

        // AES-GCM uses a random nonce, so encrypting the same plaintext twice
        // should produce different ciphertext.
        let encrypted1 = SettingsEncryption.encrypt(plaintext)
        let encrypted2 = SettingsEncryption.encrypt(plaintext)

        XCTAssertTrue(encrypted1.hasPrefix("ENC:"))
        XCTAssertTrue(encrypted2.hasPrefix("ENC:"))

        // The ciphertext portion (after "ENC:") should differ due to random nonces
        let cipher1 = String(encrypted1.dropFirst(4))
        let cipher2 = String(encrypted2.dropFirst(4))
        XCTAssertNotEqual(cipher1, cipher2,
                         "Two encryptions of the same plaintext must produce different ciphertext (random nonce)")

        // But both should decrypt to the same value
        XCTAssertEqual(SettingsEncryption.decrypt(encrypted1), plaintext)
        XCTAssertEqual(SettingsEncryption.decrypt(encrypted2), plaintext)
    }
}
