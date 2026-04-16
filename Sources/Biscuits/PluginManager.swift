import Foundation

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
        loadManifests()
    }

    // MARK: - Install

    func install(galleryEntry: VMAppGallery.Entry) async throws {
        guard let manifest = PluginManifest.from(gallery: galleryEntry) else {
            throw PluginManagerError.noPackageID
        }

        // Save manifest to disk
        let manifestURL = manifestDir.appendingPathComponent("\(manifest.id).json")
        let data = try BiscuitsStorage.makeEncoder().encode(manifest)
        try data.write(to: manifestURL, options: .atomic)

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
            if let value = KeychainHelper.shared.loadAPIKey(for: "plugin_\(pluginID)_\(key)") {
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

        // Remove manifest file
        let manifestURL = manifestDir.appendingPathComponent("\(pluginID).json")
        try? FileManager.default.removeItem(at: manifestURL)

        installedManifests.removeValue(forKey: pluginID)
        appStore.setInstalled(false, appID: pluginID)

        BiscuitsLog.plugin.info("Uninstalled plugin '\(pluginID)'")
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
            KeychainHelper.shared.saveAPIKey(value, for: "plugin_\(entry.id)_\(key)")
        }

        // Build manifest from catalog entry
        let manifest = PluginManifest(
            id: entry.id,
            name: entry.name,
            mcpPackageID: entry.mcpPackageID!,
            envVarKeys: entry.envVarKeys,
            transportMode: entry.transportMode
        )

        // Save manifest so it persists across restarts
        let manifestURL = manifestDir.appendingPathComponent("\(manifest.id).json")
        let data = try BiscuitsStorage.makeEncoder().encode(manifest)
        try data.write(to: manifestURL, options: .atomic)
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
                if let value = KeychainHelper.shared.loadAPIKey(for: "plugin_\(entry.id)_\(key)") {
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
                token = KeychainHelper.shared.loadAPIKey(for: "plugin_\(id)_\(tokenKey)") ?? ""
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
        guard let files = try? FileManager.default.contentsOfDirectory(at: manifestDir, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let manifest = try? BiscuitsStorage.makeDecoder().decode(PluginManifest.self, from: data) {
                installedManifests[manifest.id] = manifest
            }
        }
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
