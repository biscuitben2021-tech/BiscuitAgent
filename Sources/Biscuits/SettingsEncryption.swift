import Foundation
import CryptoKit
import Security

// MARK: - Settings Encryption
//
// Encrypts sensitive fields in settings.json at rest using AES-256-GCM
// (CryptoKit). The encryption key is a raw 32-byte blob persisted on disk
// at `<workspace>/.biscuits/master.key` with 0600 permissions. Before the
// workspace has been adopted, the key falls back to Application Support
// at `BiscuitsStorage.directory(named:"v2")/.master.key` so the app can
// still operate during first-run setup; `AppCoordinator.adoptWorkspace`
// migrates the key into the workspace on first adoption.
//
// Why on-disk and not Keychain?
//
//   The OS files plan makes `<workspace>/Credentials/` the single root of
//   trust for every user secret. Keeping the encryption key in a plaintext
//   file under the workspace keeps that "one folder = everything the agent
//   touches" invariant true. The security trade-off (a malicious local
//   process that can read the file can also read the ciphertext) is an
//   explicit user preference — see `OS files plan.md` and the task brief
//   that drove this change.
//
// What's encrypted:
//   - Email configuration (host, port, username — password lives in
//     `CredentialStore` under `api_key_email_<address>`)
//   - Special instructions (may contain proprietary prompts)
//   - API base URL (may contain internal endpoints)
//   - Google Client ID
//   - OpenAI Client ID
//
// What's NOT encrypted (needs to be readable for bootstrap):
//   - modelProvider, authMethod (needed to locate the right credential key)
//   - workspaceRootPath (circular — we'd need the workspace to decrypt it)
//   - assistantName (UI display)
//   - flags / thresholds / counters (non-sensitive)

/// Symmetric encryption helper for settings fields. Uses AES-256-GCM via CryptoKit
/// with a per-device master key persisted on disk (workspace-scoped when a
/// workspace is configured, Application Support fallback otherwise).
enum SettingsEncryption {

    /// Filename the master key is persisted under. Placed alongside the
    /// other hidden meta-state inside the workspace's `.biscuits/` folder.
    private static let keyFilename = "master.key"

    /// Legacy Keychain key used in pre-migration builds. Kept so existing
    /// installs can transparently migrate their master key from Keychain
    /// into the workspace file on first launch after this change.
    private static let legacyKeychainKey = "settings_encryption_master_key"

    /// Serialize first-call key generation so two concurrent callers don't
    /// both generate a new key, causing the second to overwrite the first
    /// and shred any ciphertext encrypted with it.
    private static let masterKeyLock = NSLock()

    // MARK: - Key Management

    /// Retrieve or generate the AES-256 master key. The key is 32 raw bytes
    /// written atomically with 0600 permissions. If the file doesn't exist
    /// yet a fresh key is generated and written.
    ///
    /// Resolution order:
    ///   1. On-disk file at `masterKeyURL()` (current source of truth)
    ///   2. Legacy Keychain entry from pre-migration builds — if found,
    ///      copied into the file and removed from Keychain
    ///   3. Generate a brand-new key and persist to the file
    ///
    /// The legacy-Keychain step is a one-shot migration: after the first
    /// successful read, the Keychain entry is deleted so subsequent launches
    /// take the fast disk path directly.
    static func masterKey() -> SymmetricKey {
        masterKeyLock.lock()
        defer { masterKeyLock.unlock() }
        let url = masterKeyURL()
        if let existing = try? Data(contentsOf: url), existing.count == 32 {
            return SymmetricKey(data: existing)
        }
        // Legacy migration: pre-change builds stored the master key in the
        // macOS Keychain under `settings_encryption_master_key`. If we find
        // it there, copy it to the file so existing encrypted blobs remain
        // decryptable, then scrub the Keychain entry.
        if let legacy = readLegacyKeychainMasterKey(), legacy.count == 32 {
            let persisted = persistMasterKey(legacy, to: url)
            // Only delete the Keychain entry AFTER confirming the disk
            // write succeeded. Otherwise we lose the only copy of the key
            // and all existing ciphertext becomes permanently unreadable.
            if persisted {
                deleteLegacyKeychainMasterKey()
            }
            return SymmetricKey(data: legacy)
        }
        let key = SymmetricKey(size: .bits256)
        let keyData = key.withUnsafeBytes { Data(Array($0)) }
        persistMasterKey(keyData, to: url)
        return key
    }

    /// Read the pre-migration Keychain master-key entry directly via
    /// Security.framework, so this code keeps working after
    /// `KeychainHelper` is removed. Returns nil on any failure — the caller
    /// falls through to generating a fresh key.
    private static func readLegacyKeychainMasterKey() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.biscuits.app",
            kSecAttrAccount as String: legacyKeychainKey,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    /// Scrub the legacy Keychain master-key entry once it has been copied
    /// into the file. Idempotent — ignores errors so a stale read doesn't
    /// block the migration.
    private static func deleteLegacyKeychainMasterKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.biscuits.app",
            kSecAttrAccount as String: legacyKeychainKey,
        ]
        _ = SecItemDelete(query as CFDictionary)
    }

    /// Persist the raw key bytes at `url` with 0600 permissions. Creates the
    /// parent directory if needed. Logs and swallows errors — the caller
    /// fell through to key-generation anyway, so on failure we just lose the
    /// key across the next restart (worst case: encrypted fields become
    /// unreadable, which matches the pre-migration Keychain-miss behaviour).
    /// Returns `true` if the key was successfully persisted.
    @discardableResult
    private static func persistMasterKey(_ data: Data, to url: URL) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        do {
            try data.write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            BiscuitsLog.storage.error("SettingsEncryption: failed to persist master key: \(error.localizedDescription)")
            return false
        }
    }

    /// Resolve the on-disk URL for the master key. Public so
    /// `AppCoordinator.adoptWorkspace` can call `migrateMasterKey` to move
    /// the bootstrap key from Application Support into the workspace.
    static func masterKeyURL() -> URL {
        if AgentOSPaths.isConfigured {
            return AgentOSPaths.root
                .appendingPathComponent(".biscuits", isDirectory: true)
                .appendingPathComponent(keyFilename, isDirectory: false)
        }
        // Pre-workspace fallback. Leading dot so Finder hides it by default.
        return BiscuitsStorage.directory(named: "v2")
            .appendingPathComponent(".master.key", isDirectory: false)
    }

    /// One-shot migration: if a pre-workspace bootstrap master key exists in
    /// Application Support, copy it into the (now-configured) workspace's
    /// `.biscuits/master.key`. Called by `AppCoordinator.adoptWorkspace`
    /// AFTER `AgentOSPaths.setRoot` has been pumped so `masterKeyURL()`
    /// resolves to the workspace path.
    static func migrateMasterKey(from sourcePath: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourcePath.path) else { return }
        let destURL = masterKeyURL()
        if destURL.standardizedFileURL == sourcePath.standardizedFileURL { return }
        // Never clobber an existing workspace master key — if the workspace
        // already has one, it's the source of truth. Just delete the
        // bootstrap copy.
        if fm.fileExists(atPath: destURL.path) {
            try? fm.removeItem(at: sourcePath)
            return
        }
        do {
            try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: sourcePath, to: destURL)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destURL.path)
        } catch {
            // Cross-volume or permission denied — copy+delete fallback.
            if (try? fm.copyItem(at: sourcePath, to: destURL)) != nil {
                try? fm.removeItem(at: sourcePath)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destURL.path)
            }
        }
    }

    // MARK: - Encrypt / Decrypt

    /// Encrypt a string and return Base64-encoded ciphertext (nonce + ciphertext + tag).
    /// Returns the original string if encryption fails (defense-in-depth: never lose data).
    /// Idempotent: if the input is already "ENC:"-prefixed, pass it through unchanged
    /// so a re-save after a failed decrypt doesn't overwrite the original ciphertext
    /// (CRITICAL audit finding — see `decrypt` below).
    static func encrypt(_ plaintext: String) -> String {
        guard !plaintext.isEmpty else { return "" }
        if plaintext.hasPrefix("ENC:") { return plaintext }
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
    ///
    /// CRITICAL FIX: on decrypt failure (Base64 corrupt, wrong key, AEAD tag
    /// mismatch), RETURN THE ORIGINAL CIPHERTEXT — not `""`. Returning empty
    /// allowed a single transient failure to destroy the field permanently:
    /// the caller would then `save()` which would re-encrypt `""` and
    /// overwrite the only copy of the user's secret. The `encrypt` function
    /// is now idempotent on `ENC:` prefixes, so passing the ciphertext
    /// through unchanged round-trips safely.
    static func decrypt(_ ciphertext: String) -> String {
        guard ciphertext.hasPrefix("ENC:") else { return ciphertext }
        let encoded = String(ciphertext.dropFirst(4))
        guard let combined = Data(base64Encoded: encoded) else {
            BiscuitsLog.storage.error("SettingsEncryption: invalid Base64 in encrypted field — preserving ciphertext for recovery")
            return ciphertext
        }
        let key = masterKey()
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            let decrypted = try AES.GCM.open(box, using: key)
            return String(data: decrypted, encoding: .utf8) ?? ciphertext
        } catch {
            BiscuitsLog.storage.error("SettingsEncryption: decrypt failed (\(error.localizedDescription)) — preserving ciphertext for recovery")
            return ciphertext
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

// MARK: - SSHHostConfig Encryption Extension (tooladd4-22-4:16plan.md §2.4)

extension SSHHostConfig {
    /// Return a copy with sensitive fields encrypted for disk storage.
    /// Host / user / identityFile are all sensitive: they identify remote
    /// machines the agent can reach, what user to authenticate as, and the
    /// private-key filename. The port number is never considered sensitive.
    func encrypted() -> SSHHostConfig {
        var copy = self
        copy.host = SettingsEncryption.encrypt(host)
        copy.user = SettingsEncryption.encrypt(user)
        copy.identityFile = SettingsEncryption.encrypt(identityFile)
        return copy
    }

    /// Return a copy with encrypted fields decrypted for runtime use.
    func decrypted() -> SSHHostConfig {
        var copy = self
        copy.host = SettingsEncryption.decrypt(host)
        copy.user = SettingsEncryption.decrypt(user)
        copy.identityFile = SettingsEncryption.decrypt(identityFile)
        return copy
    }
}
