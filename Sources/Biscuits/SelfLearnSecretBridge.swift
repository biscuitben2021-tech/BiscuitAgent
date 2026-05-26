// SelfLearnSecretBridge.swift — Indirection point for HTTP-tool secret reads.
// Location: Sources/Biscuits/v2/
//
// Killer Feature 1 — `self_learn` (see Killerfeature1.md §4.4).
//
// Why this file exists
// --------------------
// `CustomHTTPToolBridge` historically loaded auth secrets via a single
// hard-coded path: `CredentialStore.shared.loadAPIKey(for: "custom_tool_<id>")`
// — i.e. the macOS Keychain, populated by the user-driven Custom Tools
// settings panel. Self-learn-built tools (Killer Feature 1) need a second
// path: `<workspace>/Credentials/AgentTools/<id>/<keyName>.enc`, captured
// by the agent through the `self_learn_request_credential` flow and stored
// via `CredentialsLock.writeToolSecret`.
//
// Rather than fork the bridge with a giant `if manifest.secretSource ==
// .keychain { ... } else { ... }` block, the bridge asks this file: "give
// me the bearer token / API key for this manifest." This file switches on
// `manifest.secretSource` and routes to the right backing store. Adding a
// future source (OAuth refresh tokens, KMS-issued tokens, a team-shared
// secret broker) is then a one-line case addition here, with zero changes
// to the bridge.
//
// Threading
// ---------
// `@MainActor` because the workspace-backed read goes through
// `CredentialsLock`, which is `@MainActor`. The keychain read is non-
// isolated (NSLock-guarded inside `CredentialStore`) so it works from any
// context, but we hop to the main actor here for uniformity with the
// workspace path.
//
// Relationship to Phase A / Phase B
// ---------------------------------
// Phase A (this file lands) wires the indirection but does NOT yet route
// `CustomHTTPToolBridge` through it — the bridge keeps its existing
// keychain-only code path so all current custom tools continue to work
// untouched. Phase B replaces the bridge's auth-injection block with a
// `SelfLearnSecretBridge.fetchSecret(...)` call. Until Phase B lands,
// this file is dead code by design, intentionally callable in isolation
// for unit-test confidence before flipping the switch.

import Foundation

// MARK: - SecretSource

/// Where a `CustomToolManifest`'s auth secret lives. Codable so the
/// manifest persists round-trip on disk; Equatable so manifests compare
/// cleanly inside `CustomToolManager` change detection.
///
/// Default for any manifest decoded from disk without this field is
/// `.keychain` — see `CustomToolManifest.secretSource`'s default value.
/// That preserves byte-equivalent decode behavior for every existing
/// manifest written before this field existed.
enum SecretSource: Codable, Equatable {
    /// Legacy path — `CredentialStore.shared.loadAPIKey(for: "custom_tool_<id>")`.
    /// Used by every manifest installed via the user-driven Custom Tools
    /// settings panel.
    case keychain

    /// Self-learn path — `CredentialsLock.readToolSecret(toolID:keyName:)`,
    /// which decrypts `<workspace>/Credentials/AgentTools/<id>/<keyName>.enc`.
    /// `keyName` matches the `name` of the `SecretRequirement` declared
    /// during `self_learn_propose_tool` and captured during
    /// `self_learn_request_credential`.
    case workspaceAgentTools(keyName: String)
}

// MARK: - SelfLearnSecretBridge

/// Stateless indirection façade. Single static method routes a manifest to
/// the right secret store. Returns `nil` to mean "no secret available" so
/// the caller (`CustomHTTPToolBridge`) can fall through to a no-auth
/// request — that mirrors the legacy bridge behavior when the keychain
/// returns nil for an unconfigured tool.
@MainActor
enum SelfLearnSecretBridge {

    /// Fetch the auth secret for `manifest`, as a UTF-8 string suitable
    /// for direct insertion into an HTTP header value.
    ///
    /// - Parameters:
    ///   - manifest: The custom tool manifest the bridge is about to call.
    ///   - lock: The workspace `CredentialsLock` used to read self-learn
    ///     secrets. Pass `nil` if the host isn't fully booted yet (e.g.
    ///     the first-run setup wizard is still up); the function then
    ///     returns `nil` for any `.workspaceAgentTools` manifest. Legacy
    ///     `.keychain` manifests work without the lock.
    /// - Returns: The secret value, or `nil` if no secret is available
    ///   for any reason (unconfigured tool, missing file, decrypt
    ///   failure, lock not yet wired). Callers MUST treat `nil` as "send
    ///   the request without auth" rather than as an error — the upstream
    ///   API will then surface a 401/403 that the agent can act on.
    static func fetchSecret(
        for manifest: CustomToolManifest,
        lock: CredentialsLock?
    ) -> String? {
        switch manifest.secretSource {
        case .keychain:
            // Verbatim parity with the pre-Killer-Feature-1 bridge path.
            // The "custom_tool_" prefix is the legacy keychain identifier
            // already used by every existing manifest on disk; do NOT
            // change it without a migration.
            return CredentialStore.shared.loadAPIKey(for: "custom_tool_\(manifest.id)")

        case .workspaceAgentTools(let keyName):
            // Self-learn path. `readToolSecret` is unlock-free by design
            // (see CredentialsLock.swift docstring) — the value is
            // consumed inside the bridge as an HTTP header and never
            // reaches the agent's chat context, so the unlock prompt
            // would be pure UX cost with no security benefit.
            guard let lock else { return nil }
            guard let bytes = lock.readToolSecret(toolID: manifest.id, keyName: keyName) else {
                return nil
            }
            return String(data: bytes, encoding: .utf8)
        }
    }
}
