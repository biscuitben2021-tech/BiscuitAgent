import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Manages user-installed HTTP tool manifests. Mirrors `PluginManager` but for
/// HTTP-backed tools instead of npm-spawned MCP servers — same lifecycle
/// (install / start / stop / uninstall) but no subprocess.
@MainActor
final class CustomToolManager: ObservableObject {
    @Published private(set) var manifests: [CustomToolManifest] = []
    @Published private(set) var bridges: [String: CustomHTTPToolBridge] = [:]
    @Published var lastError: String?

    private let toolRouter: AssistantToolRouter
    private let manifestDir: URL

    /// Workspace credentials vault, used by self-learn-built tools (Killer
    /// Feature 1) so `CustomHTTPToolBridge` can read auth secrets from
    /// `<workspace>/Credentials/AgentTools/<id>/<keyName>.enc` instead of
    /// the macOS Keychain. Optional + weak so existing call sites that
    /// don't yet pass a lock continue to compile (the lock is created
    /// later in `AppCoordinator.adoptWorkspace`, after this manager is
    /// constructed in `IntegrationsBootstrap`). Legacy `.keychain`
    /// manifests work without it.
    private weak var credentialsLock: CredentialsLock?

    init(toolRouter: AssistantToolRouter, credentialsLock: CredentialsLock? = nil) {
        self.toolRouter = toolRouter
        self.credentialsLock = credentialsLock
        self.manifestDir = BiscuitsStorage.directory(named: "v2/CustomTools")
        try? FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        loadManifestsFromDisk()
        startAll()
    }

    /// Wire the credentials lock after construction. Called by
    /// `AppCoordinator` (in Phase E wiring) once both subsystems exist —
    /// `CustomToolManager` is built in step 8 of the coordinator init,
    /// while `CredentialsLock` is created in step 14 after the workspace
    /// is loaded, so the manager has to receive the lock retroactively.
    /// Re-applies the lock to every currently-registered bridge so any
    /// already-installed self-learn tools pick up the new lock reference
    /// without needing a stop+start cycle.
    func setCredentialsLock(_ lock: CredentialsLock) {
        self.credentialsLock = lock
        for bridge in bridges.values {
            bridge.credentialsLock = lock
        }
    }

    // MARK: - Lifecycle

    /// Register a manifest's bridge with the router so its tools become callable.
    func start(_ manifest: CustomToolManifest) {
        let bridge = CustomHTTPToolBridge(manifest: manifest)
        // Pass the workspace credentials vault to the bridge BEFORE
        // registering it. Self-learn-built manifests (Killer Feature 1)
        // declare `secretSource = .workspaceAgentTools(...)` and the
        // bridge's auth-injection block routes through
        // `SelfLearnSecretBridge.fetchSecret`, which needs `lock` to read
        // `<workspace>/Credentials/AgentTools/<id>/<key>.enc`. Legacy
        // `.keychain` manifests ignore the lock — the bridge's
        // `SelfLearnSecretBridge` arm for `.keychain` reads via
        // `CredentialStore.shared.loadAPIKey` regardless.
        bridge.credentialsLock = credentialsLock
        bridges[manifest.id] = bridge
        toolRouter.register(bridge)
        toolRouter.invalidateDefinitionCache()
        BiscuitsLog.plugin.info("Started custom tool '\(manifest.name)' with \(manifest.tools.count) action(s)")
    }

    func stop(_ manifestID: String) {
        guard let bridge = bridges[manifestID] else { return }
        toolRouter.unregister(appID: bridge.appID)
        bridges.removeValue(forKey: manifestID)
        toolRouter.invalidateDefinitionCache()
    }

    func startAll() {
        for m in manifests { start(m) }
    }

    // MARK: - Install

    /// Install a manifest from an in-memory model: validates, persists, and
    /// registers the bridge. Used by both `importFromURL` and the create form.
    @discardableResult
    func install(_ manifest: CustomToolManifest) throws -> CustomToolManifest {
        if let err = CustomToolManifest.validate(manifest) {
            throw CustomToolError.invalidManifest(err)
        }

        // Refuse to silently overwrite — caller must uninstall first.
        if manifests.contains(where: { $0.id == manifest.id }) {
            throw CustomToolError.alreadyInstalled(manifest.id)
        }

        let url = manifestDir.appendingPathComponent("\(manifest.id).json")
        let data = try BiscuitsStorage.makeEncoder().encode(manifest)
        // TOCTOU guard (drift from fix #91 pattern): `CustomToolManifest` encodes
        // auth header templates and static query params that users occasionally
        // hardcode credentials into despite the `saveAuthSecret` Keychain path
        // existing. The default atomic-write births the file 0644 during the
        // rename→open window. Narrow to 0600 via umask wrap + defer restore;
        // belt-and-suspenders setAttributes covers any pre-existing file
        // overwrite path (e.g. upgradeInstall below).
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        manifests.append(manifest)
        manifests.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        start(manifest)
        return manifest
    }

    /// Download a manifest JSON from a URL but DO NOT install it. The two-step
    /// import flow uses this so the user can preview and review before
    /// committing. Schema validation runs here so errors surface in the preview.
    ///
    /// Routes through `SSRFGuardedFetcher.fetch` rather than URLSession even
    /// though this entry point is settings-UI-driven (the user pastes a URL
    /// in the Custom Tools sheet, not the agent). Rationale: a user pasting
    /// a malicious URL is not common but it's the EXACT shape DNS rebinding
    /// attacks against this kind of preview-then-install flow rely on. The
    /// 1 MB cap is generous for a manifest (real ones are <10 KB) and small
    /// enough to bound memory if a hostile server tries to feed back a
    /// gigabyte of garbage.
    func downloadManifest(_ urlString: String) async throws -> CustomToolManifest {
        guard let url = URL(string: urlString.trimmedBiscuitsValue) else {
            throw CustomToolError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await SSRFGuardedFetcher.fetch(
                request: request,
                maxBytes: 1 * 1_048_576,
                timeout: 15
            )
        } catch let e as SSRFGuardedFetcher.FetchError {
            // Surface the SSRF rejection or transport failure as a
            // CustomToolError so the settings preview UI can render a
            // clean message.
            throw CustomToolError.downloadFailed(e.localizedDescription)
        }
        if !(200..<300).contains(response.statusCode) {
            throw CustomToolError.downloadFailed("HTTP \(response.statusCode)")
        }

        var manifest: CustomToolManifest
        do {
            manifest = try BiscuitsStorage.makeDecoder().decode(CustomToolManifest.self, from: data)
        } catch {
            throw CustomToolError.decodeFailed(error.localizedDescription)
        }

        // Stamp the source URL so the preview UI can show where it came from
        manifest.sourceURL = urlString

        if let err = CustomToolManifest.validate(manifest) {
            throw CustomToolError.invalidManifest(err)
        }
        return manifest
    }

    /// Download and install in a single step. Kept for callers (e.g. tests,
    /// scripts) that don't want the preview hop.
    @discardableResult
    func importFromURL(_ urlString: String) async throws -> CustomToolManifest {
        let manifest = try await downloadManifest(urlString)
        return try install(manifest)
    }

    // MARK: - Auth secrets

    /// Save an auth secret in the Keychain. The secret is keyed by the
    /// manifest id, never embedded in the JSON file.
    func saveAuthSecret(_ secret: String, manifest: CustomToolManifest) {
        guard !secret.trimmedBiscuitsValue.isEmpty else { return }
        CredentialStore.shared.saveAPIKey(secret, for: "custom_tool_\(manifest.id)")
    }

    func loadAuthSecret(manifest: CustomToolManifest) -> String? {
        CredentialStore.shared.loadAPIKey(for: "custom_tool_\(manifest.id)")
    }

    func deleteAuthSecret(manifest: CustomToolManifest) {
        CredentialStore.shared.deleteAPIKey(for: "custom_tool_\(manifest.id)")
    }

    // MARK: - Uninstall

    func uninstall(_ manifestID: String) {
        stop(manifestID)
        if let manifest = manifests.first(where: { $0.id == manifestID }) {
            deleteAuthSecret(manifest: manifest)
        }
        let url = manifestDir.appendingPathComponent("\(manifestID).json")
        try? FileManager.default.removeItem(at: url)
        manifests.removeAll { $0.id == manifestID }
        BiscuitsLog.plugin.info("Uninstalled custom tool '\(manifestID)'")
    }

    // MARK: - Disk loading

    private func loadManifestsFromDisk() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: manifestDir, includingPropertiesForKeys: nil) else { return }
        var loaded: [CustomToolManifest] = []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let m = try? BiscuitsStorage.makeDecoder().decode(CustomToolManifest.self, from: data) else {
                BiscuitsLog.plugin.error("Failed to decode custom tool manifest at \(file.lastPathComponent)")
                continue
            }
            loaded.append(m)
        }
        manifests = loaded.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - Helpers

    func toolCount(_ manifestID: String) -> Int {
        manifests.first { $0.id == manifestID }?.tools.count ?? 0
    }

    func isInstalled(_ manifestID: String) -> Bool {
        manifests.contains { $0.id == manifestID }
    }
}

// MARK: - Errors

enum CustomToolError: LocalizedError {
    case invalidURL
    case downloadFailed(String)
    case decodeFailed(String)
    case invalidManifest(String)
    case alreadyInstalled(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "That doesn't look like a valid URL."
        case .downloadFailed(let s): return "Download failed: \(s)"
        case .decodeFailed(let s): return "Could not parse manifest JSON: \(s)"
        case .invalidManifest(let s): return s
        case .alreadyInstalled(let id): return "A tool with id '\(id)' is already installed. Uninstall it first."
        }
    }
}
