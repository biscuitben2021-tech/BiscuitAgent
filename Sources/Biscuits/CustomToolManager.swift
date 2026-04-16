import Foundation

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

    init(toolRouter: AssistantToolRouter) {
        self.toolRouter = toolRouter
        self.manifestDir = BiscuitsStorage.directory(named: "v2/CustomTools")
        try? FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        loadManifestsFromDisk()
        startAll()
    }

    // MARK: - Lifecycle

    /// Register a manifest's bridge with the router so its tools become callable.
    func start(_ manifest: CustomToolManifest) {
        let bridge = CustomHTTPToolBridge(manifest: manifest)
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
        try data.write(to: url, options: .atomic)

        manifests.append(manifest)
        manifests.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        start(manifest)
        return manifest
    }

    /// Download a manifest JSON from a URL but DO NOT install it. The two-step
    /// import flow uses this so the user can preview and review before
    /// committing. Schema validation runs here so errors surface in the preview.
    func downloadManifest(_ urlString: String) async throws -> CustomToolManifest {
        guard let url = URL(string: urlString.trimmedBiscuitsValue) else {
            throw CustomToolError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw CustomToolError.downloadFailed("HTTP \(http.statusCode)")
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
        KeychainHelper.shared.saveAPIKey(secret, for: "custom_tool_\(manifest.id)")
    }

    func loadAuthSecret(manifest: CustomToolManifest) -> String? {
        KeychainHelper.shared.loadAPIKey(for: "custom_tool_\(manifest.id)")
    }

    func deleteAuthSecret(manifest: CustomToolManifest) {
        KeychainHelper.shared.deleteAPIKey(for: "custom_tool_\(manifest.id)")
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
