import Foundation

// MARK: - Manifest

/// JSON-serialisable description of a user-installed HTTP tool. Lives on disk
/// at `BiscuitsStorage/v2/CustomTools/<id>.json` and is loaded at startup so
/// the agent can call user-defined endpoints just like built-in tools.
struct CustomToolManifest: Codable, Identifiable, Equatable {
    var id: String                       // slug — used as folder name and prefix
    var name: String                     // human-readable name
    var description: String              // shown in settings
    var version: String                  // semver string
    var kind: Kind                       // currently only `.http`
    var endpoint: String                 // base URL — actions append paths
    var auth: CustomToolAuth
    var tools: [CustomToolAction]
    var createdAt: Date
    var sourceURL: String?               // populated when imported from a URL

    /// Where to look up the auth secret. Defaults to `.keychain` so every
    /// existing manifest on disk decodes unchanged (Swift `Codable`
    /// synthesises decoding-with-default for any property that has a
    /// default value). User-driven manifests installed via the Custom
    /// Tools settings panel continue to read from `CredentialStore.shared`
    /// under `custom_tool_<id>`. Self-learn-built manifests (Killer
    /// Feature 1) set this to `.workspaceAgentTools(keyName:)` so the
    /// bridge reads from `<workspace>/Credentials/AgentTools/<id>/<key>.enc`
    /// via `CredentialsLock.readToolSecret` instead.
    var secretSource: SecretSource = .keychain

    enum Kind: String, Codable, Equatable { case http }

    init(
        id: String,
        name: String,
        description: String,
        version: String = "1.0.0",
        kind: Kind = .http,
        endpoint: String,
        auth: CustomToolAuth = CustomToolAuth(type: .none),
        tools: [CustomToolAction],
        createdAt: Date = Date(),
        sourceURL: String? = nil,
        secretSource: SecretSource = .keychain
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.version = version
        self.kind = kind
        self.endpoint = endpoint
        self.auth = auth
        self.tools = tools
        self.createdAt = createdAt
        self.sourceURL = sourceURL
        self.secretSource = secretSource
    }

    /// Returns a user-facing validation error, or nil if the manifest is OK.
    static func validate(_ manifest: CustomToolManifest) -> String? {
        if manifest.id.trimmedBiscuitsValue.isEmpty { return "Manifest is missing an id" }
        if manifest.name.trimmedBiscuitsValue.isEmpty { return "Manifest is missing a name" }
        if URL(string: manifest.endpoint) == nil { return "Endpoint must be a valid URL" }
        if manifest.tools.isEmpty { return "Manifest must define at least one tool" }
        for tool in manifest.tools {
            if tool.name.trimmedBiscuitsValue.isEmpty { return "Tool action is missing a name" }
            if !Self.isValidIdentifier(tool.name) {
                return "Tool action name '\(tool.name)' must be alphanumeric/underscore"
            }
            if tool.description.trimmedBiscuitsValue.isEmpty {
                return "Tool action '\(tool.name)' is missing a description"
            }
        }
        if !Self.isValidIdentifier(manifest.id) {
            return "Manifest id '\(manifest.id)' must be alphanumeric/dash/underscore"
        }
        switch manifest.auth.type {
        case .none: break
        case .apiKey, .bearer:
            if (manifest.auth.header ?? "").trimmedBiscuitsValue.isEmpty
                && manifest.auth.type == .apiKey {
                return "API key auth requires a header name"
            }
        }
        return nil
    }

    private static func isValidIdentifier(_ s: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        return !s.isEmpty && s.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Tool name as exposed to the LLM — same `custom__<id>__<action>` shape
    /// as the existing `mcp__<id>__<tool>` convention so the permission matrix
    /// glob rules cover both transparently.
    static func qualifiedName(manifestID: String, actionName: String) -> String {
        "custom__\(manifestID)__\(actionName)"
    }
}

// MARK: - Action

/// One callable action inside a manifest. Maps 1:1 to a tool call. Each action
/// gets its own JSON Schema built from `parameters`.
struct CustomToolAction: Codable, Equatable {
    var name: String                     // becomes the tool name suffix
    var description: String              // shown to the model
    var method: HTTPMethod               // GET / POST / PUT / DELETE / PATCH
    var pathTemplate: String?            // appended to manifest.endpoint
    var parameters: [CustomToolParameter]

    enum HTTPMethod: String, Codable, CaseIterable, Identifiable {
        case GET, POST, PUT, DELETE, PATCH
        var id: String { rawValue }
        var isReadOnly: Bool { self == .GET }
    }

    init(
        name: String,
        description: String,
        method: HTTPMethod = .GET,
        pathTemplate: String? = nil,
        parameters: [CustomToolParameter] = []
    ) {
        self.name = name
        self.description = description
        self.method = method
        self.pathTemplate = pathTemplate
        self.parameters = parameters
    }
}

// MARK: - Parameter

/// One typed parameter for an action. Translated into JSON Schema by the
/// bridge so the LLM gets a proper input shape.
struct CustomToolParameter: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var type: ParamType
    var description: String
    var required: Bool

    enum ParamType: String, Codable, CaseIterable, Identifiable {
        case string, number, boolean
        var id: String { rawValue }
    }

    init(id: UUID = UUID(), name: String, type: ParamType, description: String, required: Bool) {
        self.id = id
        self.name = name
        self.type = type
        self.description = description
        self.required = required
    }
}

// MARK: - Auth

/// How to authenticate against the endpoint. Secrets never live in the JSON
/// manifest — they go into the Keychain under `custom_tool_<id>` and the
/// bridge fetches them at execute time.
struct CustomToolAuth: Codable, Equatable {
    var type: AuthType
    var header: String?                  // header name for `apiKey` (e.g. "X-API-Key")

    enum AuthType: String, Codable, CaseIterable, Identifiable {
        case none, apiKey, bearer
        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .none: return "None"
            case .apiKey: return "API Key Header"
            case .bearer: return "Bearer Token"
            }
        }
    }

    init(type: AuthType = .none, header: String? = nil) {
        self.type = type
        self.header = header
    }
}
