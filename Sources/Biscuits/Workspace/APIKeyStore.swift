// APIKeyStore.swift — Portable API config persisted next to the workspace.
// Location: Sources/Biscuits/Workspace/
//
// The user's complaint that drove this file: "the api key file should
// contain the api key and the model and I shouldn't need to reenter all
// of them." The Keychain-backed flow couldn't survive a workspace-folder
// move to a fresh machine, so users had to re-enter API key + model on
// every reinstall. This store fixes that.
//
// Wire format: a single plain JSON file at `<root>/.biscuits/api.json`
// (file mode 0600). When the user picks a workspace, `loadAndApply` copies
// provider, API key, model, and base URL into the live `BiscuitsSettings`
// before any UI prompt is shown — so a previously-set-up workspace adopts
// without re-entering credentials, even on a different Mac.
//
// On any change to those four fields in the live settings, `save` writes a
// fresh api.json so the workspace is always self-contained.
//
// Threading: pure value-in/value-out — no actor needed. File ops happen
// synchronously on whatever queue calls `load`/`save` (UI typically calls
// from the main actor; background-write callers can hop themselves).

import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum APIKeyStore {

    // MARK: - Wire shape

    /// On-disk schema. Keys are intentionally short and human-readable so
    /// users who peek at the file can hand-edit it without surprise.
    struct Snapshot: Codable, Equatable {
        var provider: String
        var apiKey: String
        var model: String
        var apiBaseURL: String

        /// Schema version. `1` is the only value today; bump when the shape
        /// changes so future readers can run a one-shot migration.
        var schema: Int = 1
    }

    // MARK: - Load

    /// Read `api.json` from `<workspace>/.biscuits/api.json`. Returns nil
    /// when the file is missing, malformed, or unreadable — silent fall-
    /// through is correct here because a missing config is the "fresh
    /// workspace" signal that triggers the API-setup wizard.
    @MainActor
    static func load(workspace: WorkspaceHandle) -> Snapshot? {
        let url = workspace.apiConfigURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            return snapshot
        } catch {
            BiscuitsLog.storage.warning(
                "APIKeyStore: api.json at \(url.path, privacy: .public) could not be decoded: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    /// Read api.json (if present) and copy its fields into `settings`. Only
    /// writes empty live fields by default — never silently overwrites an
    /// API key the user just typed in this session. Returns true when at
    /// least one field was hydrated.
    @MainActor
    @discardableResult
    static func loadAndApply(workspace: WorkspaceHandle,
                             into settings: inout BiscuitsSettings,
                             overrideExisting: Bool = false) -> Bool {
        guard let snapshot = load(workspace: workspace) else { return false }
        var changed = false

        if let provider = ModelProvider(rawValue: snapshot.provider) {
            if overrideExisting || settings.modelProvider == .none {
                if settings.modelProvider != provider {
                    settings.modelProvider = provider
                    changed = true
                }
            }
        }
        if overrideExisting || settings.apiKey.isEmpty {
            if settings.apiKey != snapshot.apiKey, !snapshot.apiKey.isEmpty {
                settings.apiKey = snapshot.apiKey
                changed = true
            }
        }
        if overrideExisting || settings.modelName.isEmpty {
            if settings.modelName != snapshot.model, !snapshot.model.isEmpty {
                settings.modelName = snapshot.model
                changed = true
            }
        }
        if overrideExisting || settings.apiBaseURL.isEmpty {
            if settings.apiBaseURL != snapshot.apiBaseURL, !snapshot.apiBaseURL.isEmpty {
                settings.apiBaseURL = snapshot.apiBaseURL
                changed = true
            }
        }

        if changed {
            BiscuitsLog.storage.info(
                "APIKeyStore: applied api.json (provider=\(snapshot.provider, privacy: .public), model=\(snapshot.model, privacy: .public))"
            )
        }
        return changed
    }

    // MARK: - Save

    /// Persist the current API config to `<workspace>/.biscuits/api.json`.
    /// Atomic write under a tight umask so the secret never lands on disk
    /// world-readable. Skips writing when there is nothing to persist
    /// (provider == .none AND empty key) — that state is the "fresh
    /// workspace, no setup yet" signal we don't want to materialise on disk.
    @MainActor
    @discardableResult
    static func save(workspace: WorkspaceHandle, settings: BiscuitsSettings) -> Bool {
        let snapshot = Snapshot(
            provider: settings.modelProvider.rawValue,
            apiKey: settings.apiKey,
            model: settings.modelName,
            apiBaseURL: settings.apiBaseURL
        )

        // Nothing to save — caller hasn't picked a provider yet.
        if snapshot.provider.isEmpty || snapshot.provider == ModelProvider.none.rawValue {
            return false
        }

        let url = workspace.apiConfigURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)

            // 0600 on the file. umask first so the atomic rename target is
            // also 0600 (atomic write writes to a temp + renames; the temp
            // honours the umask). setAttributes belt-and-braces in case the
            // temp landed in a different state.
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: url.path
            )
            return true
        } catch {
            BiscuitsLog.storage.error(
                "APIKeyStore: failed to write api.json at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }

    /// Convenience: returns true when api.json exists at the workspace
    /// root. Used by `FirstRunSetupView`'s restore-detection branch to
    /// know "this folder already has API config — just adopt and skip
    /// the API setup screen."
    @MainActor
    static func exists(workspace: WorkspaceHandle) -> Bool {
        FileManager.default.fileExists(atPath: workspace.apiConfigURL.path)
    }
}
