// CredentialStore.swift — Drop-in replacement for `KeychainHelper`.
// Location: Sources/Biscuits/v2/
//
// Purpose:
//
//   The OS files plan (`OS files plan.md`) designates `<workspace>/Credentials/`
//   as the one place every user secret should live. Historically the v2 tree
//   used the macOS Keychain (via `KeychainHelper`) for provider API keys,
//   OAuth tokens, email passwords, plugin credentials, and misc app secrets.
//   That left TWO credential stores (Keychain AND the new `Credentials/`
//   folder) coexisting, which defeats the "workspace is the single source
//   of truth" design principle.
//
//   `CredentialStore` replaces `KeychainHelper` entirely. Every secret now
//   lives in `<workspace>/Credentials/<category>.enc`, encrypted with
//   `SettingsEncryption` (AES-256-GCM, master key under the workspace's
//   `.biscuits/master.key`).
//
// Public API parity:
//
//   The surface matches `KeychainHelper` so existing call sites can switch
//   with a one-word rename. Method shapes:
//
//     save(key:data:)    -> Bool
//     save(key:string:)  -> Bool
//     load(key:)         -> Data?
//     loadString(key:)   -> String?
//     delete(key:)       -> Bool
//     exists(key:)       -> Bool
//     saveAPIKey(_:for:)
//     loadAPIKey(for:)   -> String?
//     deleteAPIKey(for:)
//
//   `saveAPIKey`/`loadAPIKey`/`deleteAPIKey` still prefix the identifier
//   with `api_key_` so keys written by the old Keychain code are still
//   found after migration (migration rewrites them into the workspace
//   vault under the same key name).
//
// On-disk layout:
//
//   Keys are grouped into category blobs so the vault is human-auditable
//   and small-enough-to-encrypt-in-one-pass. The category is derived from
//   the key name prefix (see `categoryFor(_:)`):
//
//     <workspace>/Credentials/api_keys.enc        — provider + profile API keys
//     <workspace>/Credentials/oauth_tokens.enc    — OAuth bearer tokens
//     <workspace>/Credentials/email_passwords.enc — email auth
//     <workspace>/Credentials/plugin_creds.enc    — MCP plugin + custom-tool
//                                                   + gateway tokens
//     <workspace>/Credentials/misc.enc            — anything else
//
//   Each .enc file is the AES-256-GCM seal of a `[String: Data]` dict
//   serialized as JSON (values are Base64-encoded in the JSON to keep
//   the dict serializable for non-UTF-8 secrets).
//
// Lock semantics:
//
//   `CredentialStore` deliberately does NOT consult `CredentialsLock`. Per
//   the task spec:
//
//     > Credentials folder access must still go through `CredentialsLock.
//     > isUnlocked()` for user-facing credential ops. Internal app bootstrap
//     > (loading settings on launch) may read without a user unlock prompt
//     > — the lock is the PROMPT TRIGGER, not the encryption key.
//
//   `CredentialsApp` (agent-facing tool) and `CredentialsLock.readSecret`
//   continue to enforce the prompt flow. `CredentialStore` is for internal
//   bootstrap (settings load, OAuth refresh, email connect) that must not
//   block on a UI prompt — and that's consistent with how `KeychainHelper`
//   worked: quiet access without user interaction.
//
// Bootstrap ordering:
//
//   Before a workspace is adopted, `AgentOSPaths.isConfigured` is false.
//   We then fall back to `BiscuitsStorage.directory(named: "v2")/Credentials/`
//   in Application Support so the app still works during first-run setup.
//   After `adoptWorkspace(_:)`, the store resolves to the chosen workspace's
//   Credentials folder. A one-shot migration in `AppCoordinator.adoptWorkspace`
//   moves any pre-workspace vault into the workspace on first launch.
//
// Threading:
//
//   Disk access is wrapped in an `NSLock` — the singleton is touched from
//   many actors (main UI, @MainActor stores, background daemons). A lock is
//   simpler than an actor here because every public method is a quick file
//   round-trip with no async hops.

import Foundation
import CryptoKit

/// Workspace-backed credential store. Replaces `KeychainHelper` for every
/// secret the app keeps. The public API is intentionally kept identical to
/// `KeychainHelper` so existing call sites switch via a rename.
final class CredentialStore {
    static let shared = CredentialStore()

    /// Protects disk I/O. Per-category blobs are written atomically so a
    /// crash cannot half-write a category, but two concurrent callers could
    /// otherwise clobber each other's updates to the same category.
    private let lock = NSLock()

    /// Back-compat prefix used for `saveAPIKey(_:for:)` style storage. Kept
    /// identical to `KeychainHelper` so a key written before the migration
    /// is still findable by the same identifier after migration.
    private static let apiKeyPrefix = "api_key_"

    private init() {}

    // MARK: - Public API (KeychainHelper parity)

    @discardableResult
    func save(key: String, data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let category = Self.categoryFor(key)
        // BUG FIX (C2-3, CRITICAL): distinguish "file missing" (safe to create
        // a fresh dict) from "file present but decrypt failed" (master-key
        // mismatch or corrupt ciphertext). Coercing decrypt-failure to `[:]`
        // then writing back destroys every sibling secret in the category.
        // Mirror the pattern used by `delete(key:)`.
        let url = urlFor(category)
        let categoryExists = FileManager.default.fileExists(atPath: url.path)
        guard let existingDict = readCategory(category) else {
            if categoryExists {
                // File on disk but decrypt failed — refuse the write so the
                // existing (opaque) blob is preserved for recovery.
                BiscuitsLog.storage.error("CredentialStore.save: refusing write for key '\(key)' — category '\(category.rawValue)' exists but could not be decrypted. Existing secrets preserved.")
                return false
            }
            // File genuinely absent — start a fresh dict.
            var dict: [String: Data] = [:]
            dict[key] = data
            return writeCategory(category, dict: dict)
        }
        var dict = existingDict
        dict[key] = data
        return writeCategory(category, dict: dict)
    }

    @discardableResult
    func save(key: String, string: String) -> Bool {
        guard let data = string.data(using: .utf8) else { return false }
        return save(key: key, data: data)
    }

    func load(key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let category = Self.categoryFor(key)
        return readCategory(category)?[key]
    }

    func loadString(key: String) -> String? {
        guard let data = load(key: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func delete(key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let category = Self.categoryFor(key)
        // Distinguish "file missing" (legitimate not-found, success) from
        // "file present but unreadable" (decrypt failure — do NOT lie to the
        // caller by reporting success). `readCategory` collapses both into
        // `nil`, so we pre-check file existence before trusting that signal.
        let url = urlFor(category)
        let categoryExists = FileManager.default.fileExists(atPath: url.path)
        guard let readDict = readCategory(category) else {
            if categoryExists {
                // File on disk but decrypt failed — master key mismatch or
                // corrupt ciphertext. Caller deserves to know the delete did
                // not actually remove anything.
                return false
            }
            // File genuinely absent — treat as success, matching KeychainHelper
            // semantics.
            return true
        }
        var dict = readDict
        guard dict.removeValue(forKey: key) != nil else {
            // Decrypted successfully; key just wasn't in the dict.
            return true
        }
        return writeCategory(category, dict: dict)
    }

    func exists(key: String) -> Bool {
        load(key: key) != nil
    }

    // MARK: - API-key convenience (KeychainHelper parity)

    func saveAPIKey(_ apiKey: String, for provider: String) {
        save(key: Self.apiKeyPrefix + provider, string: apiKey)
    }

    func loadAPIKey(for provider: String) -> String? {
        loadString(key: Self.apiKeyPrefix + provider)
    }

    func deleteAPIKey(for provider: String) {
        delete(key: Self.apiKeyPrefix + provider)
    }

    // MARK: - Enumeration (used by migration)

    /// Return every key currently stored across every category. Callers are
    /// the migration path and diagnostic dumps — normal reads should go
    /// through `load(key:)` on a known identifier.
    func allKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        var out: [String] = []
        for category in Category.allCases {
            if let dict = readCategory(category) {
                out.append(contentsOf: dict.keys)
            }
        }
        return out
    }

    // MARK: - Category routing

    enum Category: String, CaseIterable {
        case apiKeys = "api_keys"
        case oauthTokens = "oauth_tokens"
        case emailPasswords = "email_passwords"
        case pluginCreds = "plugin_creds"
        case misc = "misc"
    }

    /// Map a raw key name to the category file it lives in. The routing is
    /// intentionally conservative — known prefixes go to their dedicated
    /// blob, everything else falls to `misc.enc`. The key string itself is
    /// preserved inside the blob, so a category rename would be a simple
    /// in-place data migration if ever needed.
    static func categoryFor(_ key: String) -> Category {
        // OAuth tokens — `KeychainHelper.saveToken` writes keys of the form
        // `oauth_token_<provider>`.
        if key.hasPrefix("oauth_token_") { return .oauthTokens }
        // OAuth access-token probe used by HealthCheckService — `oauth_<provider>`.
        if key.hasPrefix("api_key_oauth_") || key.hasPrefix("oauth_") { return .oauthTokens }
        // Email passwords — stored under `api_key_email_<address>` via the
        // `KeychainHelper.saveAPIKey(_:for:"email_<address>")` pattern.
        if key.hasPrefix("api_key_email_") { return .emailPasswords }
        // Plugin / custom-tool / gateway credentials — all `api_key_<prefix>`.
        if key.hasPrefix("api_key_plugin_") { return .pluginCreds }
        if key.hasPrefix("api_key_custom_tool_") { return .pluginCreds }
        if key.hasPrefix("api_key_gateway_") { return .pluginCreds }
        // Provider + profile API keys land in the main `api_keys.enc` blob.
        if key.hasPrefix("api_key_") { return .apiKeys }
        // Anything else (Claude Code `AgentOSClaudeCodeAnthropicAPIKey`,
        // settings encryption boot key fallback, etc.).
        return .misc
    }

    // MARK: - Disk I/O (private)

    /// The vault directory — preferred workspace path when a workspace is
    /// adopted, Application Support fallback otherwise. Resolved on every
    /// call so a mid-session `adoptWorkspace` picks up automatically.
    private var vaultDirectory: URL {
        let fm = FileManager.default
        let base: URL
        if AgentOSPaths.isConfigured {
            base = AgentOSPaths.root.appendingPathComponent("Credentials", isDirectory: true)
        } else {
            // Pre-workspace: stash in Application Support so the app still
            // works during first-run setup. `AppCoordinator.adoptWorkspace`
            // migrates the contents into the workspace on first adoption.
            base = BiscuitsStorage.directory(named: "v2")
                .appendingPathComponent("Credentials", isDirectory: true)
        }
        // BUG FIX (C2-8, HIGH): create the vault directory with 0700 (owner-
        // only access) rather than the default umask. The .enc files inside
        // are already 0600, but the directory itself was world-listable at
        // default umask, leaking category names and presence of secrets to
        // other local users. Belt-and-suspenders: also tighten permissions
        // on pre-existing directories that may have been created with the
        // looser default.
        try? fm.createDirectory(
            at: base,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.path)
        return base
    }

    /// URL for a specific category blob. `<vault>/<category>.enc`.
    private func urlFor(_ category: Category) -> URL {
        vaultDirectory.appendingPathComponent("\(category.rawValue).enc", isDirectory: false)
    }

    /// Decrypt and parse a category blob. Returns `nil` if the file doesn't
    /// exist, can't be decrypted, or doesn't decode as JSON.
    private func readCategory(_ category: Category) -> [String: Data]? {
        let url = urlFor(category)
        guard let ciphertext = try? Data(contentsOf: url) else {
            return nil
        }
        let key = SettingsEncryption.masterKey()
        do {
            let box = try AES.GCM.SealedBox(combined: ciphertext)
            let plaintext = try AES.GCM.open(box, using: key)
            // JSON dict of [key: Base64(value-bytes)]. Values are Base64 so
            // arbitrary binary secrets (oauth token blobs, etc.) survive the
            // JSON round-trip.
            guard let obj = try JSONSerialization.jsonObject(with: plaintext) as? [String: String] else {
                return nil
            }
            var out: [String: Data] = [:]
            for (k, v) in obj {
                if let d = Data(base64Encoded: v) {
                    out[k] = d
                }
            }
            return out
        } catch {
            BiscuitsLog.storage.warning("CredentialStore: failed to decrypt \(category.rawValue): \(error.localizedDescription)")
            return nil
        }
    }

    /// Encrypt and atomically write a category blob. Returns false on any
    /// failure — caller logs; we never throw since the KeychainHelper API
    /// never threw either.
    private func writeCategory(_ category: Category, dict: [String: Data]) -> Bool {
        let url = urlFor(category)
        if dict.isEmpty {
            // Remove the empty file so a deleted-everything state leaves no
            // stale ciphertext on disk.
            try? FileManager.default.removeItem(at: url)
            return true
        }
        // Serialize as [key: Base64(value)] so binary secrets are preserved.
        var encoded: [String: String] = [:]
        for (k, v) in dict {
            encoded[k] = v.base64EncodedString()
        }
        guard let plaintext = try? JSONSerialization.data(withJSONObject: encoded, options: [.sortedKeys]) else {
            return false
        }
        let key = SettingsEncryption.masterKey()
        do {
            let sealed = try AES.GCM.seal(plaintext, using: key)
            guard let combined = sealed.combined else { return false }
            // BUG FIX (audit 15, HIGH): wrap the atomic write with
            // umask(0o077) so the temp file is created 0600 directly
            // rather than briefly living at 0644 between the atomic
            // rename and the subsequent `setAttributes`. This file holds
            // the encrypted credentials vault — any read window is an
            // unnecessary attack surface. Matches fix #91's posture.
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try combined.write(to: url, options: .atomic)
            // Tighten permissions — 0600 owner-rw only. Retained as
            // belt-and-suspenders in case the file pre-existed with
            // looser permissions.
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
            return true
        } catch {
            BiscuitsLog.storage.error("CredentialStore: failed to write \(category.rawValue): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Vault relocation (used by AppCoordinator.adoptWorkspace)

    /// Move the entire on-disk vault from a source directory to the current
    /// vault directory. Called exactly once by `adoptWorkspace` so any
    /// secrets written during pre-workspace first-run setup land inside the
    /// chosen workspace. No-op if the source doesn't exist or the
    /// destination is the same as the source.
    func relocateVault(from sourceDir: URL) {
        lock.lock()
        defer { lock.unlock() }
        let destDir = vaultDirectory
        if sourceDir.standardizedFileURL == destDir.standardizedFileURL { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceDir.path) else { return }
        try? fm.createDirectory(at: destDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for category in Category.allCases {
            let src = sourceDir.appendingPathComponent("\(category.rawValue).enc", isDirectory: false)
            let dst = destDir.appendingPathComponent("\(category.rawValue).enc", isDirectory: false)
            guard fm.fileExists(atPath: src.path) else { continue }
            // If the destination already exists, keep it (it's the post-
            // adoption truth) and delete the source instead.
            if fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: src)
                continue
            }
            do {
                try fm.moveItem(at: src, to: dst)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
            } catch {
                // Cross-volume move, permission denied, etc. Fall back to
                // copy + best-effort delete so at least the data arrives.
                if (try? fm.copyItem(at: src, to: dst)) != nil {
                    try? fm.removeItem(at: src)
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
                }
            }
        }
    }
}
