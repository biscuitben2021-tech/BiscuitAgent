import Foundation
import CryptoKit

// MARK: - Settings Encryption
//
// Encrypts sensitive fields in settings.json at rest using AES-256-GCM
// (CryptoKit). The encryption key is derived from a master secret stored
// in the macOS Keychain, so the ciphertext is meaningless without the
// Keychain entry — which in turn is locked to this device and user login.
//
// What's encrypted:
//   - Email configuration (host, port, username — password already lives in Keychain)
//   - Special instructions (may contain proprietary prompts)
//   - API base URL (may contain internal endpoints)
//   - Google Client ID
//
// What's NOT encrypted (needs to be readable for bootstrap):
//   - modelProvider, authMethod (needed to locate the right Keychain key)
//   - assistantName (UI display)
//   - flags / thresholds / counters (non-sensitive)

/// Symmetric encryption helper for settings fields. Uses AES-256-GCM via CryptoKit
/// with a per-device master key stored in the Keychain.
enum SettingsEncryption {

    private static let keychainKey = "settings_encryption_master_key"

    // MARK: - Key Management

    /// Retrieve or generate the AES-256 master key from the Keychain.
    /// The key is stored as raw 32 bytes under `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`
    /// so it never leaves the device or syncs to iCloud Keychain.
    static func masterKey() -> SymmetricKey {
        if let existingData = KeychainHelper.shared.load(key: keychainKey),
           existingData.count == 32 {
            return SymmetricKey(data: existingData)
        }
        // Generate a fresh 256-bit key
        let key = SymmetricKey(size: .bits256)
        let keyData = key.withUnsafeBytes { Data(Array($0)) }
        KeychainHelper.shared.save(key: keychainKey, data: keyData)
        return key
    }

    // MARK: - Encrypt / Decrypt

    /// Encrypt a string and return Base64-encoded ciphertext (nonce + ciphertext + tag).
    /// Returns the original string if encryption fails (defense-in-depth: never lose data).
    static func encrypt(_ plaintext: String) -> String {
        guard !plaintext.isEmpty else { return "" }
        let key = masterKey()
        guard let data = plaintext.data(using: .utf8) else { return plaintext }
        do {
            let sealed = try AES.GCM.seal(data, using: key)
            guard let combined = sealed.combined else { return plaintext }
            return "ENC:" + combined.base64EncodedString()
        } catch {
            BiscuitsLog.storage.warning("SettingsEncryption: encrypt failed — \(error.localizedDescription)")
            return plaintext
        }
    }

    /// Decrypt a Base64-encoded ciphertext prefixed with "ENC:".
    /// If the value is not encrypted (no prefix), returns it as-is for backward
    /// compatibility with pre-encryption settings files.
    static func decrypt(_ ciphertext: String) -> String {
        guard ciphertext.hasPrefix("ENC:") else { return ciphertext }
        let encoded = String(ciphertext.dropFirst(4))
        guard let combined = Data(base64Encoded: encoded) else {
            BiscuitsLog.storage.warning("SettingsEncryption: invalid Base64 in encrypted field")
            return ""
        }
        let key = masterKey()
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            let decrypted = try AES.GCM.open(box, using: key)
            return String(data: decrypted, encoding: .utf8) ?? ""
        } catch {
            BiscuitsLog.storage.warning("SettingsEncryption: decrypt failed — \(error.localizedDescription)")
            return ""
        }
    }

    /// True if the value is already in encrypted form.
    static func isEncrypted(_ value: String) -> Bool {
        value.hasPrefix("ENC:")
    }
}

// MARK: - EmailAccountConfig Encryption Extension

extension EmailAccountConfig {
    /// Return a copy with sensitive fields encrypted for disk storage.
    func encrypted() -> EmailAccountConfig {
        var copy = self
        copy.imapHost = SettingsEncryption.encrypt(imapHost)
        copy.smtpHost = SettingsEncryption.encrypt(smtpHost)
        copy.username = SettingsEncryption.encrypt(username)
        return copy
    }

    /// Return a copy with encrypted fields decrypted for runtime use.
    func decrypted() -> EmailAccountConfig {
        var copy = self
        copy.imapHost = SettingsEncryption.decrypt(imapHost)
        copy.smtpHost = SettingsEncryption.decrypt(smtpHost)
        copy.username = SettingsEncryption.decrypt(username)
        return copy
    }
}
