import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Manages the full plugin lifecycle: install, start, stop, uninstall.
/// Bridges MCP plugins into the Biscuits tool system.
@MainActor
final class PluginManager: ObservableObject {
    @Published private(set) var runningPlugins: [String: PluginToolBridge] = [:]
    @Published private(set) var installedManifests: [String: PluginManifest] = [:]
    @Published private(set) var connectionStates: [String: MCPConnectionState] = [:]

    let executor = PluginExecutor()
    private let appStore: VMAppStore
    private let toolRouter: AssistantToolRouter
    private let manifestDir: URL

    init(appStore: VMAppStore, toolRouter: AssistantToolRouter) {
        self.appStore = appStore
        self.toolRouter = toolRouter
        self.manifestDir = BiscuitsStorage.directory(named: "v2/Plugins")
        try? FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        migrateFlatLayout()
        loadManifests()
    }

    // MARK: - Capability folder layout
    //
    // Manifests live at `v2/Plugins/<capability>/<id>.json` so the agent
    // catalogue can scope to a single verb-named folder when intent
    // keywords match — same pattern `SkillStore` uses. Pre-existing flat
    // installs (`v2/Plugins/<id>.json` from older builds) are migrated on
    // first launch by `migrateFlatLayout`.

    /// Resolve the capability folder for a manifest from its name +
    /// package id. Centralised so install / connect / register all agree.
    private func capabilityFolder(for manifest: PluginManifest) -> String {
        CapabilityClassifier.classify(
            name: manifest.name,
            description: manifest.mcpPackageID,
            keywords: manifest.requiredPermissions
        ).rawValue
    }

    /// Build the on-disk URL for a manifest given its capability folder.
    /// Creates the folder if needed.
    private func manifestURL(for id: String, capability: String) -> URL {
        let dir = manifestDir.appendingPathComponent(capability, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(id).json")
    }

    /// Build the on-disk URL for a manifest, classifying it via the
    /// shared classifier. Convenience wrapper around `manifestURL(for:capability:)`.
    private func manifestURL(for manifest: PluginManifest) -> URL {
        manifestURL(for: manifest.id, capability: capabilityFolder(for: manifest))
    }

    /// Walk every capability subfolder + the legacy flat layout to find
    /// the manifest file for `pluginID`. Returns nil when no manifest
    /// exists on disk. Returns only the first match — use
    /// `allExistingManifestURLs(for:)` when callers must reason about
    /// duplicates created by a mid-migration reclassification.
    private func existingManifestURL(for pluginID: String) -> URL? {
        allExistingManifestURLs(for: pluginID).first
    }

    /// Walk every capability subfolder + the legacy flat layout and return
    /// EVERY manifest file matching `<pluginID>.json`. Used by `uninstall`
    /// (which must remove every stale copy so a half-migrated install
    /// can't leave a json behind) and by the install/connect/register
    /// paths (which must clean up the prior capability folder when
    /// classification drifts due to manifest metadata changes).
    private func allExistingManifestURLs(for pluginID: String) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        if let folders = try? fm.contentsOfDirectory(
            at: manifestDir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        ) {
            for folder in folders {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { continue }
                let candidate = folder.appendingPathComponent("\(pluginID).json")
                if fm.fileExists(atPath: candidate.path) { found.append(candidate) }
            }
        }
        let flat = manifestDir.appendingPathComponent("\(pluginID).json")
        if fm.fileExists(atPath: flat.path) { found.append(flat) }
        return found
    }

    /// Remove any manifest file for `pluginID` that lives somewhere OTHER
    /// than `keepURL`. Called from install / connect / register paths so
    /// reclassifying the capability folder doesn't leave a stale json
    /// behind in the old folder. Best-effort — failures are logged.
    private func removeStaleManifests(for pluginID: String, keep keepURL: URL) {
        let fm = FileManager.default
        let keepPath = keepURL.standardizedFileURL.path
        for url in allExistingManifestURLs(for: pluginID) where url.standardizedFileURL.path != keepPath {
            do {
                try fm.removeItem(at: url)
                BiscuitsLog.plugin.info("PluginManager: removed stale manifest \(url.path, privacy: .public)")
            } catch {
                BiscuitsLog.plugin.warning("PluginManager: could not remove stale manifest \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// One-shot migration: any `<id>.json` found directly under
    /// `manifestDir` is moved into its classified capability subfolder.
    /// Idempotent — only fires when at least one flat manifest is found.
    private func migrateFlatLayout() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: manifestDir, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles
        ) else { return }

        for url in entries where url.pathExtension == "json" {
            // Only migrate regular files at the top level — capability
            // folders are directories and get skipped here.
            let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
            guard isFile else { continue }

            guard let data = try? Data(contentsOf: url),
                  let manifest = try? BiscuitsStorage.makeDecoder().decode(PluginManifest.self, from: data) else {
                // Unknown JSON at the top level — leave it alone.
                continue
            }

            let dest = manifestURL(for: manifest)
            // If we already wrote to the capability folder in a prior
            // partial migration, prefer the existing destination and
            // delete the stale flat copy.
            if fm.fileExists(atPath: dest.path) {
                try? fm.removeItem(at: url)
                continue
            }
            do {
                try fm.moveItem(at: url, to: dest)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
                BiscuitsLog.plugin.info("PluginManager: migrated \(manifest.id, privacy: .public) → \(dest.deletingLastPathComponent().lastPathComponent, privacy: .public)/")
            } catch {
                BiscuitsLog.plugin.warning("PluginManager: migrate failed for \(manifest.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Install

    func install(galleryEntry: VMAppGallery.Entry) async throws {
        guard let manifest = PluginManifest.from(gallery: galleryEntry) else {
            throw PluginManagerError.noPackageID
        }

        // Save manifest to disk. TOCTOU umask wrap (fix #138, drift from #91):
        // manifest enumerates MCP package ID + envVarKeys list — envVarKeys
        // names point at Keychain-stored credentials and the tuple (package,
        // env-key) is enough to let a local attacker enumerate what secrets
        // this user has paired with what services. Belt-and-suspenders 0600
        // birth on the atomic-write temp file.
        let mURL = manifestURL(for: manifest)
        let data = try BiscuitsStorage.makeEncoder().encode(manifest)
        do {
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: mURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: mURL.path)
        }
        // BUG FIX: clean up any stale copy from a different capability
        // folder (re-install with manifest metadata that reclassifies).
        removeStaleManifests(for: manifest.id, keep: mURL)

        installedManifests[manifest.id] = manifest

        // Register as installed in the app store
        let descriptor = VMAppDescriptor(
            id: manifest.id,
            name: manifest.name,
            systemImage: galleryEntry.systemImage,
            colorHex: "#6B7280",
            category: galleryEntry.category,
            isBuiltIn: false,
            isInstalled: true,
            defaultWindowSize: VMWindowFrame(x: 100, y: 100, width: 500, height: 400)
        )
        appStore.registerExternalApp(descriptor)
        appStore.setInstalled(true, appID: manifest.id)
    }

    // MARK: - Start

    func start(pluginID: String) async throws {
        guard let manifest = installedManifests[pluginID] else {
            throw PluginManagerError.notInstalled(pluginID)
        }

        // Resolve environment variables from Keychain
        var env: [String: String] = [:]
        for key in manifest.envVarKeys {
            if let value = CredentialStore.shared.loadAPIKey(for: "plugin_\(pluginID)_\(key)") {
                env[key] = value
            }
        }

        let session = try await executor.start(manifest: manifest, env: env)

        // Create tool bridge and register with the router
        let bridge = PluginToolBridge(
            pluginID: pluginID,
            pluginName: manifest.name,
            tools: session.tools,
            executor: executor
        )
        runningPlugins[pluginID] = bridge
        toolRouter.register(bridge)
        toolRouter.invalidateDefinitionCache()

        BiscuitsLog.plugin.info("Started plugin '\(manifest.name)' with \(session.tools.count) tools")
    }

    // MARK: - Stop

    func stop(pluginID: String) async {
        if runningPlugins[pluginID] != nil {
            toolRouter.unregister(appID: pluginID)
            runningPlugins.removeValue(forKey: pluginID)
            toolRouter.invalidateDefinitionCache()
        }
        await executor.stop(pluginID: pluginID)
        BiscuitsLog.plugin.info("Stopped plugin '\(pluginID)'")
    }

    // MARK: - Uninstall

    func uninstall(pluginID: String) async {
        await stop(pluginID: pluginID)

        // Remove EVERY manifest file for this id — walk both the capability
        // subfolder layout and the legacy flat path so a half-migrated
        // install or a reclassification mid-history can't leave a stale
        // json behind that resurrects on next launch.
        for mURL in allExistingManifestURLs(for: pluginID) {
            try? FileManager.default.removeItem(at: mURL)
        }

        installedManifests.removeValue(forKey: pluginID)
        appStore.setInstalled(false, appID: pluginID)

        BiscuitsLog.plugin.info("Uninstalled plugin '\(pluginID)'")
    }

    // MARK: - Bundled MCP Servers (first-run import)

    /// Register a MCP plugin that ships inside the .app bundle. Persists the
    /// manifest to `v2/Plugins/<id>.json` (TOCTOU umask-wrapped per fix #138),
    /// adds it to `installedManifests`, and registers a `VMAppDescriptor`
    /// against `appStore` so the app appears in the dock/launcher.
    ///
    /// Does NOT auto-start the plugin — bundled servers register as
    /// installed-but-dormant. Launch is deferred until the user explicitly
    /// invokes the plugin (or `startAllInstalled` is called) because the
    /// npm `node_modules` tree that `@modelcontextprotocol/sdk` resolves
    /// against is not necessarily present at first-run time.
    ///
    /// Idempotent: if a manifest with the same id is already on disk we
    /// replace it (the bundled source-of-truth always wins over any stale
    /// on-disk copy the user might have from a previous build). If the
    /// manifest is already in `installedManifests` we still re-persist so
    /// `bundledLocalPath` stays in sync with the current .app bundle path
    /// (bundle paths change between app-bundle relocations).
    func registerBundled(manifest: PluginManifest,
                         systemImage: String = "shippingbox",
                         category: VMAppCategory = .utility) throws {
        let mURL = manifestURL(for: manifest)
        let data = try BiscuitsStorage.makeEncoder().encode(manifest)
        do {
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: mURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: mURL.path)
        }
        // BUG FIX: clean up stale copy if classification drifted between
        // bundled-manifest revisions (envVarKeys / requiredPermissions changes).
        removeStaleManifests(for: manifest.id, keep: mURL)
        installedManifests[manifest.id] = manifest

        let descriptor = VMAppDescriptor(
            id: manifest.id,
            name: manifest.name,
            systemImage: systemImage,
            colorHex: "#6B7280",
            category: category,
            isBuiltIn: false,
            isInstalled: true,
            defaultWindowSize: VMWindowFrame(x: 100, y: 100, width: 500, height: 400)
        )
        appStore.registerExternalApp(descriptor)
        appStore.setInstalled(true, appID: manifest.id)
    }

    // MARK: - Auto-start

    func startAllInstalled() async {
        for (id, _) in installedManifests {
            if appStore.isInstalled(id) {
                do {
                    try await start(pluginID: id)
                } catch {
                    BiscuitsLog.plugin.error("Failed to auto-start plugin '\(id)': \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Dynamic MCP Connections

    /// Connect a service from the catalog. Called by MCPConnectionTool after user approves.
    func connectService(_ entry: MCPServiceEntry, credentials: [String: String]) async throws {
        guard entry.mcpPackageID != nil else {
            throw PluginManagerError.noPackageID
        }

        connectionStates[entry.id] = MCPConnectionState(
            serviceID: entry.id, status: .connecting, toolCount: 0
        )

        // Store credentials in Keychain (using saveAPIKey to match existing loadAPIKey pattern)
        for (key, value) in credentials {
            CredentialStore.shared.saveAPIKey(value, for: "plugin_\(entry.id)_\(key)")
        }

        // Build manifest from catalog entry
        let manifest = PluginManifest(
            id: entry.id,
            name: entry.name,
            mcpPackageID: entry.mcpPackageID!,
            envVarKeys: entry.envVarKeys,
            transportMode: entry.transportMode
        )

        // Save manifest so it persists across restarts. TOCTOU umask wrap
        // (fix #138 sibling): connectService path hits the same atomic-write
        // defect as install().
        let mURL = manifestURL(for: manifest)
        let data = try BiscuitsStorage.makeEncoder().encode(manifest)
        do {
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: mURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: mURL.path)
        }
        // BUG FIX: connectService rebuilds the manifest from the catalog
        // entry on every call; an entry with empty requiredPermissions can
        // classify into a different capability folder than a previous
        // install. Remove the stale copy so we don't double-load on next launch.
        removeStaleManifests(for: manifest.id, keep: mURL)
        installedManifests[manifest.id] = manifest

        // Register in app store
        let descriptor = VMAppDescriptor(
            id: entry.id,
            name: entry.name,
            systemImage: entry.systemImage,
            colorHex: "#6B7280",
            category: entry.category,
            isBuiltIn: false,
            isInstalled: true,
            defaultWindowSize: VMWindowFrame(x: 100, y: 100, width: 500, height: 400)
        )
        appStore.registerExternalApp(descriptor)
        appStore.setInstalled(true, appID: entry.id)

        do {
            // Resolve env vars from Keychain
            var env: [String: String] = [:]
            for key in entry.envVarKeys {
                if let value = CredentialStore.shared.loadAPIKey(for: "plugin_\(entry.id)_\(key)") {
                    env[key] = value
                } else if let value = credentials[key] {
                    env[key] = value
                }
            }

            let session = try await executor.start(manifest: manifest, env: env)

            let bridge = PluginToolBridge(
                pluginID: entry.id,
                pluginName: entry.name,
                tools: session.tools,
                executor: executor
            )
            runningPlugins[entry.id] = bridge
            toolRouter.register(bridge)
            toolRouter.invalidateDefinitionCache()

            connectionStates[entry.id] = MCPConnectionState(
                serviceID: entry.id, status: .connected,
                connectedAt: Date(), toolCount: session.tools.count
            )

            BiscuitsLog.plugin.info("Connected MCP service '\(entry.name)' with \(session.tools.count) tools")
        } catch {
            connectionStates[entry.id] = MCPConnectionState(
                serviceID: entry.id, status: .error,
                toolCount: 0, lastError: error.localizedDescription
            )
            throw error
        }
    }

    /// Disconnect a service. Tools are removed from the router immediately.
    func disconnectService(_ serviceID: String) async {
        await stop(pluginID: serviceID)
        connectionStates[serviceID] = MCPConnectionState(
            serviceID: serviceID, status: .disconnected, toolCount: 0
        )
    }

    /// Returns info about currently connected services and their tools.
    func connectedServiceInfo() -> [(id: String, name: String, tools: [String])] {
        runningPlugins.compactMap { (id, bridge) in
            let entry = MCPServiceCatalog.find(id)
            let name = entry?.name ?? bridge.pluginName
            return (id: id, name: name, tools: bridge.providedToolNames)
        }
    }

    /// Returns the raw MCP tool definitions for a running plugin, without the
    /// `mcp__<plugin>__` prefix Biscuits adds for direct tool exposure.
    func mcpTools(pluginID: String) -> [MCPToolDef] {
        runningPlugins[pluginID]?.mcpTools() ?? []
    }

    /// Find one raw MCP tool definition from a running plugin.
    func mcpTool(pluginID: String, toolName: String) -> MCPToolDef? {
        runningPlugins[pluginID]?.mcpTool(named: toolName)
    }

    /// Generic fallback call path used by `call_mcp_tool`. This gives the
    /// agent access to every connected MCP tool even when provider tool limits
    /// force the model request to include only a small catalog subset.
    func callMCPTool(pluginID: String, toolName: String, arguments: [String: Any]) async throws -> String {
        guard runningPlugins[pluginID]?.mcpTool(named: toolName) != nil else {
            throw PluginExecutor.PluginError.rpcError("MCP tool '\(toolName)' is not available on running plugin '\(pluginID)'")
        }
        return try await executor.callTool(pluginID: pluginID, name: toolName, arguments: arguments)
    }

    /// Returns catalog services that are not currently connected.
    func availableServiceInfo() -> [(id: String, name: String, summary: String)] {
        MCPServiceCatalog.services
            .filter { connectionStates[$0.id]?.status != .connected && runningPlugins[$0.id] == nil }
            .map { (id: $0.id, name: $0.name, summary: $0.summary) }
    }

    /// Returns remote HTTP servers that are connected (for Anthropic mcp_servers parameter).
    func connectedRemoteServers() -> [(name: String, url: String, token: String)] {
        runningPlugins.keys.compactMap { id -> (name: String, url: String, token: String)? in
            guard let entry = MCPServiceCatalog.find(id),
                  entry.transportMode == .remoteHTTP,
                  let url = entry.remoteURL else { return nil }
            // Get token from Keychain — only look up if an env key name is defined
            let token: String
            if let tokenKey = entry.envVarKeys.first, !tokenKey.isEmpty {
                token = CredentialStore.shared.loadAPIKey(for: "plugin_\(id)_\(tokenKey)") ?? ""
            } else {
                token = ""
            }
            return (name: entry.name, url: url, token: token)
        }
    }

    // MARK: - Queries

    func isRunning(_ pluginID: String) -> Bool {
        runningPlugins[pluginID] != nil
    }

    func toolCount(for pluginID: String) -> Int {
        runningPlugins[pluginID]?.providedToolNames.count ?? 0
    }

    // MARK: - Private

    private func loadManifests() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: manifestDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: .skipsHiddenFiles
        ) else { return }

        for entry in entries {
            let resourceValues = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if resourceValues?.isDirectory == true {
                // Capability subfolder — walk its contents.
                guard let manifests = try? fm.contentsOfDirectory(
                    at: entry, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
                ) else { continue }
                for file in manifests where file.pathExtension == "json" {
                    decodeAndStore(manifestAt: file)
                }
            } else if resourceValues?.isRegularFile == true, entry.pathExtension == "json" {
                // Legacy flat manifest — `migrateFlatLayout` should have
                // moved this already, but if migration failed (locked
                // file, permission blip) the manifest is still loadable.
                decodeAndStore(manifestAt: entry)
            }
        }
    }

    private func decodeAndStore(manifestAt url: URL) {
        guard let data = try? Data(contentsOf: url),
              let manifest = try? BiscuitsStorage.makeDecoder().decode(PluginManifest.self, from: data) else { return }
        installedManifests[manifest.id] = manifest
    }
}

enum PluginManagerError: LocalizedError {
    case noPackageID, notInstalled(String), alreadyRunning(String)
    var errorDescription: String? {
        switch self {
        case .noPackageID: return "Gallery entry has no MCP package ID"
        case .notInstalled(let id): return "Plugin '\(id)' is not installed"
        case .alreadyRunning(let id): return "Plugin '\(id)' is already running"
        }
    }
}
