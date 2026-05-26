// KeychainMigration.swift — One-shot drain of legacy Keychain items into
// the workspace `Credentials/` vault.
// Location: Sources/Biscuits/v2/
//
// Purpose:
//
//   Pre-migration builds stored every user secret (provider API keys,
//   OAuth tokens, email passwords, plugin credentials, etc.) in the macOS
//   Keychain under service `com.biscuits.app`. After the
//   `KeychainHelper → CredentialStore` refactor, those secrets live in
//   encrypted blobs under `<workspace>/Credentials/`.
//
//   On the first launch after the refactor, existing installs still have
//   all their secrets in the Keychain. This helper walks every known key
//   prefix, copies any values it finds into the `CredentialStore`, and
//   deletes the Keychain entries. After a single pass the Keychain is
//   empty and subsequent reads go straight to the vault.
//
// Design choices:
//
//   - Self-contained. Talks to Security.framework directly instead of
//     `KeychainHelper` so this file keeps working after `KeychainHelper`
//     is removed.
//
//   - Enumerates all `com.biscuits.app`-service items in one go rather
//     than checking every named key individually. This covers obscure
//     keys (plugin/custom-tool/gateway ones whose names aren't known at
//     compile time) without needing a registry.
//
//   - Idempotent. After the first successful drain there's nothing left
//     to migrate, so re-running is a no-op.
//
//   - Doesn't touch the SettingsEncryption master-key entry (handled
//     separately by `SettingsEncryption.masterKey()` so the read-before-
//     delete order is tight).

import Foundation
import Security

enum KeychainMigration {

    /// Run the drain. Reads every `com.biscuits.app` Keychain item, mirrors
    /// it into `CredentialStore.shared`, and deletes the Keychain item. The
    /// caller is responsible for calling this at a point where the
    /// destination vault resolves to the desired location — normally once
    /// per launch from `AppCoordinator`, either in init (for already-adopted
    /// workspaces) or at the bottom of `adoptWorkspace` (for first-run
    /// installs that picked a workspace in this session).
    ///
    /// `reason` is logged for operator visibility. Returns the number of
    /// items moved, so callers can log "migrated N items" without double-
    /// querying the Keychain.
    @discardableResult
    static func drainKeychainIntoCredentialStore(reason: String) -> Int {
        let items = readAllAppItems()
        guard !items.isEmpty else { return 0 }

        // Partition out the settings-encryption master key. It has to stay
        // reachable via `SettingsEncryption.masterKey()` (which does its own
        // read-before-delete on that specific entry). Draining it here would
        // race with that lookup on cold start.
        let masterKeyAccount = "settings_encryption_master_key"

        var moved = 0
        for (account, data) in items where account != masterKeyAccount {
            // Write into the credential store under the same key name so
            // existing `KeychainHelper.load(key: X)` call sites find their
            // values at `CredentialStore.load(key: X)` after the rename.
            if CredentialStore.shared.save(key: account, data: data) {
                deleteItem(account: account)
                moved += 1
            }
        }

        if moved > 0 {
            BiscuitsLog.storage.info("KeychainMigration: drained \(moved) item(s) into Credentials vault (reason: \(reason))")
        }
        return moved
    }

    // MARK: - Private

    /// Read every generic-password Keychain item under the app's service
    /// name. Returns a dictionary of `account → value`.
    private static func readAllAppItems() -> [String: Data] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.biscuits.app",
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let array = result as? [[String: Any]] else {
            return [:]
        }
        var out: [String: Data] = [:]
        for entry in array {
            guard let account = entry[kSecAttrAccount as String] as? String,
                  let data = entry[kSecValueData as String] as? Data else {
                continue
            }
            out[account] = data
        }
        return out
    }

    /// Delete a single `com.biscuits.app` keychain entry by account name.
    /// Idempotent — ignores "not found" and any other delete error.
    private static func deleteItem(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.biscuits.app",
            kSecAttrAccount as String: account,
        ]
        _ = SecItemDelete(query as CFDictionary)
    }
}
