import Foundation

/// Transport type for MCP server communication.
enum PluginTransportType: String, Codable {
    case stdio   // JSON-RPC over stdin/stdout
    case sse     // Server-Sent Events over HTTP
}

/// Manifest for an installed MCP plugin.
struct PluginManifest: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let version: String
    let mcpPackageID: String
    let transportType: PluginTransportType
    var envVarKeys: [String]          // Required environment variable names (e.g. ["GITHUB_TOKEN"])
    var requiredPermissions: [String] // Tool categories the plugin needs
    var transportMode: MCPTransportMode // How to communicate with this server

    init(id: String, name: String, version: String = "1.0.0",
         mcpPackageID: String, transportType: PluginTransportType = .stdio,
         envVarKeys: [String] = [], requiredPermissions: [String] = [],
         transportMode: MCPTransportMode = .stdio) {
        self.id = id; self.name = name; self.version = version
        self.mcpPackageID = mcpPackageID; self.transportType = transportType
        self.envVarKeys = envVarKeys; self.requiredPermissions = requiredPermissions
        self.transportMode = transportMode
    }

    /// Create a manifest from a gallery entry.
    static func from(gallery: VMAppGallery.Entry) -> PluginManifest? {
        guard let pkg = gallery.mcpPackageID else { return nil }
        return PluginManifest(
            id: gallery.id,
            name: gallery.name,
            mcpPackageID: pkg
        )
    }
}

/// MCP tool definition received from a plugin during initialization.
struct MCPToolDef: Codable, Equatable {
    let name: String
    let description: String
    let inputSchema: [String: Any]?

    init(name: String, description: String, inputSchema: [String: Any]? = nil) {
        self.name = name; self.description = description; self.inputSchema = inputSchema
    }

    // Custom Codable since [String: Any] isn't directly Codable
    enum CodingKeys: String, CodingKey { case name, description, inputSchema }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decode(String.self, forKey: .description)
        if let data = try? c.decode(Data.self, forKey: .inputSchema) {
            inputSchema = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        } else {
            inputSchema = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(description, forKey: .description)
        if let schema = inputSchema, let data = try? JSONSerialization.data(withJSONObject: schema) {
            try c.encode(data, forKey: .inputSchema)
        }
    }

    static func == (lhs: MCPToolDef, rhs: MCPToolDef) -> Bool {
        lhs.name == rhs.name && lhs.description == rhs.description
    }
}

/// Represents a running MCP plugin session.
struct PluginSession {
    let pluginID: String
    let manifest: PluginManifest
    let process: Process
    let stdinPipe: Pipe
    let stdoutPipe: Pipe
    var tools: [MCPToolDef]
}
