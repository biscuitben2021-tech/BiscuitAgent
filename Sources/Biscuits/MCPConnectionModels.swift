import Foundation

// MARK: - Transport & Auth Types

/// How we communicate with the MCP server.
enum MCPTransportMode: String, Codable {
    case stdio       // Local npx process via PluginExecutor (existing path)
    case remoteHTTP  // Anthropic API mcp_servers parameter (server-side routing)
    case native      // Built-in tool provider (no external server — e.g. email)
}

/// What credentials the service needs before connecting.
enum MCPAuthRequirement: String, Codable {
    case none     // No auth needed (sqlite, filesystem, memory)
    case apiKey   // User provides a token (GitHub PAT, Slack bot token, etc.)
    case oauth    // Full OAuth 2.1 flow via proxy (future)
}

// MARK: - Connection Status

enum MCPConnectionStatus: String, Codable {
    case disconnected
    case connecting
    case connected
    case error
}

// MARK: - Per-Tool Permission

enum MCPToolPermission: String, Codable {
    case allow  // Read-only ops — auto-approve
    case ask    // Write ops — show dialog
    case deny   // Destructive ops — always block
}

// MARK: - Service Catalog Entry

/// A service available for MCP connection. Static catalog shipped with the app.
struct MCPServiceEntry: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let summary: String
    let systemImage: String
    let category: VMAppCategory
    let mcpPackageID: String?
    let remoteURL: String?
    let transportMode: MCPTransportMode
    let authRequirement: MCPAuthRequirement
    let envVarKeys: [String]
}

// MARK: - Live Connection State

/// Tracks the runtime state of a connected (or connecting) MCP service.
struct MCPConnectionState: Identifiable {
    var id: String { serviceID }
    let serviceID: String
    var status: MCPConnectionStatus
    var connectedAt: Date?
    var toolCount: Int
    var lastError: String?
    var sessionApprovedTools: Set<String> = []
}

// MARK: - Approval Flow

/// Result of the user's response to the MCP connection approval dialog.
enum MCPApprovalResult {
    case approved(credentials: [String: String])
    case denied
    case cancelled
}

/// Delegate protocol for presenting the approval UI.
/// ChatViewModel conforms to this — the tool suspends until the user responds.
@MainActor protocol MCPApprovalDelegate: AnyObject {
    func requestApproval(for service: MCPServiceEntry, reason: String) async -> MCPApprovalResult
}

// MARK: - Service Catalog

/// Static catalog of MCP services the agent can request.
/// Extend this array to add new services — no other changes needed.
enum MCPServiceCatalog {
    static let services: [MCPServiceEntry] = [
        MCPServiceEntry(
            id: "github", name: "GitHub",
            summary: "Issues, PRs, code search, repository management",
            systemImage: "chevron.left.forwardslash.chevron.right",
            category: .development,
            mcpPackageID: "@modelcontextprotocol/server-github",
            remoteURL: "https://api.githubcopilot.com/mcp/",
            transportMode: .stdio,
            authRequirement: .apiKey,
            envVarKeys: ["GITHUB_PERSONAL_ACCESS_TOKEN"]
        ),
        MCPServiceEntry(
            id: "linear", name: "Linear",
            summary: "Create and manage issues, projects, and cycles",
            systemImage: "target",
            category: .development,
            mcpPackageID: nil,
            remoteURL: nil,
            transportMode: .stdio,
            authRequirement: .apiKey,
            envVarKeys: ["LINEAR_API_KEY"]
        ),
        MCPServiceEntry(
            id: "slack", name: "Slack",
            summary: "Send messages, search conversations, list channels",
            systemImage: "number",
            category: .communication,
            mcpPackageID: "@modelcontextprotocol/server-slack",
            remoteURL: nil,
            transportMode: .stdio,
            authRequirement: .apiKey,
            envVarKeys: ["SLACK_BOT_TOKEN"]
        ),
        MCPServiceEntry(
            id: "notion", name: "Notion",
            summary: "Read and edit Notion pages and databases",
            systemImage: "doc.richtext",
            category: .productivity,
            mcpPackageID: "@modelcontextprotocol/server-notion",
            remoteURL: nil,
            transportMode: .stdio,
            authRequirement: .apiKey,
            envVarKeys: ["NOTION_API_KEY"]
        ),
        MCPServiceEntry(
            id: "sqlite", name: "SQLite",
            summary: "Query local SQLite databases",
            systemImage: "cylinder",
            category: .development,
            mcpPackageID: "@modelcontextprotocol/server-sqlite",
            remoteURL: nil,
            transportMode: .stdio,
            authRequirement: .none,
            envVarKeys: []
        ),
        MCPServiceEntry(
            id: "filesystem", name: "Filesystem",
            summary: "Read and write files with access controls",
            systemImage: "folder",
            category: .utility,
            mcpPackageID: "@modelcontextprotocol/server-filesystem",
            remoteURL: nil,
            transportMode: .stdio,
            authRequirement: .none,
            envVarKeys: []
        ),
        MCPServiceEntry(
            id: "memory", name: "Memory",
            summary: "Persistent knowledge graph across sessions",
            systemImage: "brain",
            category: .utility,
            mcpPackageID: "@modelcontextprotocol/server-memory",
            remoteURL: nil,
            transportMode: .stdio,
            authRequirement: .none,
            envVarKeys: []
        ),
        MCPServiceEntry(
            id: "postgres", name: "PostgreSQL",
            summary: "Query PostgreSQL databases with read-only access",
            systemImage: "server.rack",
            category: .development,
            mcpPackageID: "@modelcontextprotocol/server-postgres",
            remoteURL: nil,
            transportMode: .stdio,
            authRequirement: .apiKey,
            envVarKeys: ["POSTGRES_CONNECTION_STRING"]
        ),
        MCPServiceEntry(
            id: "email", name: "Email",
            summary: "Send, read, search, and reply to emails via IMAP/SMTP",
            systemImage: "envelope",
            category: .communication,
            mcpPackageID: nil,
            remoteURL: nil,
            transportMode: .native,
            authRequirement: .apiKey,
            envVarKeys: ["EMAIL_ADDRESS", "EMAIL_PASSWORD", "EMAIL_PROVIDER"]
        ),
    ]

    /// Find a service by exact ID match.
    static func find(_ id: String) -> MCPServiceEntry? {
        services.first { $0.id == id }
    }

    /// Fuzzy search by name or summary.
    static func search(_ query: String) -> [MCPServiceEntry] {
        let q = query.lowercased()
        return services.filter {
            $0.name.lowercased().contains(q) ||
            $0.summary.lowercased().contains(q) ||
            $0.id.lowercased().contains(q)
        }
    }
}

// MARK: - Email Provider Presets

/// Pre-configured IMAP/SMTP settings for common email providers.
/// User only needs to enter their email address and app password.
enum EmailProviderPreset: String, CaseIterable, Identifiable {
    case gmail, outlook, yahoo, icloud, custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gmail: return "Gmail"
        case .outlook: return "Outlook / Hotmail"
        case .yahoo: return "Yahoo Mail"
        case .icloud: return "iCloud Mail"
        case .custom: return "Custom (IMAP/SMTP)"
        }
    }

    var imapHost: String {
        switch self {
        case .gmail: return "imap.gmail.com"
        case .outlook: return "outlook.office365.com"
        case .yahoo: return "imap.mail.yahoo.com"
        case .icloud: return "imap.mail.me.com"
        case .custom: return ""
        }
    }

    var imapPort: Int { 993 }

    var smtpHost: String {
        switch self {
        case .gmail: return "smtp.gmail.com"
        case .outlook: return "smtp.office365.com"
        case .yahoo: return "smtp.mail.yahoo.com"
        case .icloud: return "smtp.mail.me.com"
        case .custom: return ""
        }
    }

    var smtpPort: Int {
        switch self {
        case .outlook: return 587
        default: return 465
        }
    }

    var hint: String {
        switch self {
        case .gmail: return "Gmail requires an App Password (your regular password won't work). Click the button below to generate one — it only takes 30 seconds."
        case .outlook: return "⚠️ Sending emails from Outlook/Office365 is not yet supported (requires STARTTLS on port 587). Reading emails will work."
        case .yahoo: return "Yahoo requires an App Password (your regular password won't work). Click the button below to generate one."
        case .icloud: return "iCloud requires an App-Specific Password (your regular Apple ID password won't work). Click the button below to generate one."
        case .custom: return "Enter your IMAP and SMTP server details. Use port 465 for SMTPS (implicit TLS) — port 587 STARTTLS is not yet supported."
        }
    }

    /// URL where users can generate an app password for this provider.
    /// nil for providers that don't need one (Outlook uses normal auth, Custom is self-hosted).
    var appPasswordURL: URL? {
        switch self {
        case .gmail: return URL(string: "https://myaccount.google.com/apppasswords")
        case .yahoo: return URL(string: "https://login.yahoo.com/account/security")
        case .icloud: return URL(string: "https://appleid.apple.com/account/manage")
        case .outlook, .custom: return nil
        }
    }

    /// Whether this provider requires an app password rather than the regular account password.
    var requiresAppPassword: Bool { appPasswordURL != nil }

    /// Step-by-step instructions for generating an app password.
    var appPasswordSteps: [String] {
        switch self {
        case .gmail:
            return [
                "1. Click \"Open App Passwords\" below (signs you in to Google)",
                "2. Name it \"Biscuits\" and click \"Create\"",
                "3. Copy the 16-character password Google shows you",
                "4. Paste it into the Password field above"
            ]
        case .yahoo:
            return [
                "1. Click \"Open Yahoo Security\" below",
                "2. Go to \"Generate app password\" → Name it \"Biscuits\"",
                "3. Copy the password Yahoo shows you",
                "4. Paste it into the Password field above"
            ]
        case .icloud:
            return [
                "1. Click \"Open Apple ID\" below and sign in",
                "2. Go to \"Sign-In and Security\" → \"App-Specific Passwords\"",
                "3. Generate one named \"Biscuits\" and copy it",
                "4. Paste it into the Password field above"
            ]
        default: return []
        }
    }

    /// Build an EmailAccountConfig from the preset + user credentials.
    func makeConfig(email: String) -> EmailAccountConfig {
        EmailAccountConfig(
            imapHost: imapHost,
            imapPort: imapPort,
            smtpHost: smtpHost,
            smtpPort: smtpPort,
            username: email,
            useTLS: true
        )
    }
}
