import Foundation

/// Built-in agent tools for discovering and connecting MCP services mid-conversation.
/// The agent calls `request_mcp_connection` when it needs a service; the user approves via a native dialog.
/// The agent calls `list_mcp_connections` to see what's available and what's already connected.
@MainActor
final class MCPConnectionTool: VMAppToolProvider {
    let appID = "mcp_connections"
    let pluginManager: PluginManager
    weak var approvalDelegate: MCPApprovalDelegate?
    weak var emailProvider: EmailToolProvider?
    weak var settingsStore: BiscuitsSettingsStore?

    var providedToolNames: [String] {
        ["request_mcp_connection", "list_mcp_connections"]
    }

    init(pluginManager: PluginManager) {
        self.pluginManager = pluginManager
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(
                name: "request_mcp_connection",
                description: "Request connecting a new external service (e.g. GitHub, Slack, Linear). The user will see an approval dialog with the service name and your reason. Only call this when you need a service that isn't connected yet.",
                schema: h.schema(
                    properties: [
                        "service": h.stringProp("Service ID (e.g. 'github', 'slack', 'linear') or a search query"),
                        "reason": h.stringProp("Brief explanation of why you need this service for the current task"),
                    ],
                    required: ["service", "reason"]
                ),
                format: format
            ),
            h.tool(
                name: "list_mcp_connections",
                description: "List all MCP service connections — both currently connected services (with their tools) and available services that can be connected.",
                schema: h.schema(properties: [:]),
                format: format
            ),
        ]
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        switch call.name {
        case "request_mcp_connection":
            return await executeRequestConnection(call)
        case "list_mcp_connections":
            return await executeListConnections(call)
        default:
            return ToolResultPayload(toolCallID: call.id, content: "Unknown tool: \(call.name)", isError: true)
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "request_mcp_connection":
            let service = call.arguments["service"]?.stringValue ?? "unknown"
            return "Requesting MCP connection to \(service)"
        case "list_mcp_connections":
            return "Listing MCP connections"
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "list_mcp_connections"
    }

    // MARK: - request_mcp_connection

    private func executeRequestConnection(_ call: ToolCall) async -> ToolResultPayload {
        guard let serviceQuery = call.arguments["service"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing required parameter: service", isError: true)
        }
        let reason = call.arguments["reason"]?.stringValue ?? "Agent needs this service"

        // Look up the service
        let entry: MCPServiceEntry?
        if let exact = MCPServiceCatalog.find(serviceQuery) {
            entry = exact
        } else {
            let results = MCPServiceCatalog.search(serviceQuery)
            entry = results.first
        }

        guard let service = entry else {
            let available = MCPServiceCatalog.services.map { "\($0.id) (\($0.name))" }.joined(separator: ", ")
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Service '\(serviceQuery)' not found. Available services: \(available)",
                isError: true
            )
        }

        // Check if already connected
        if service.transportMode == .native && service.id == "email" {
            // Email: check if the email provider is configured
            if let ep = emailProvider, ep.config.isConfigured {
                let tools = ep.providedToolNames.joined(separator: ", ")
                return ToolResultPayload(
                    toolCallID: call.id,
                    content: "Email is already connected. Available tools: \(tools)"
                )
            }
        } else if pluginManager.isRunning(service.id) {
            let tools = pluginManager.connectedServiceInfo()
                .first(where: { $0.id == service.id })?.tools ?? []
            let toolList = tools.joined(separator: ", ")
            return ToolResultPayload(
                toolCallID: call.id,
                content: "\(service.name) is already connected. Available tools: \(toolList)"
            )
        }

        // For non-native services, check if service has a package to install
        if service.transportMode != .native && service.mcpPackageID == nil {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "\(service.name) does not have an MCP server package available yet.",
                isError: true
            )
        }

        // Request user approval
        guard let delegate = approvalDelegate else {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Cannot show approval dialog — no UI delegate available.",
                isError: true
            )
        }

        let result = await delegate.requestApproval(for: service, reason: reason)

        switch result {
        case .approved(let credentials):
            // Handle native services (email) differently — configure built-in provider
            if service.transportMode == .native && service.id == "email" {
                return await connectEmail(call: call, credentials: credentials)
            }

            do {
                try await pluginManager.connectService(service, credentials: credentials)

                let tools = pluginManager.connectedServiceInfo()
                    .first(where: { $0.id == service.id })?.tools ?? []
                let toolList = tools.joined(separator: ", ")
                return ToolResultPayload(
                    toolCallID: call.id,
                    content: "Connected to \(service.name). Available tools: \(toolList)"
                )
            } catch {
                return ToolResultPayload(
                    toolCallID: call.id,
                    content: "Failed to connect \(service.name): \(error.localizedDescription)",
                    isError: true
                )
            }

        case .denied:
            return ToolResultPayload(
                toolCallID: call.id,
                content: "User denied connection to \(service.name). Do not request this service again in this conversation."
            )

        case .cancelled:
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Connection request to \(service.name) was cancelled."
            )
        }
    }

    // MARK: - list_mcp_connections

    private func executeListConnections(_ call: ToolCall) async -> ToolResultPayload {
        let connected = pluginManager.connectedServiceInfo()
        let available = pluginManager.availableServiceInfo()

        var output = "## MCP Connections\n\n"

        // Check native services (email)
        var hasConnectedNative = false
        if let ep = emailProvider, ep.config.isConfigured {
            output += "### Connected\n"
            output += "- **Email** (email): \(ep.providedToolNames.count) tools [\(ep.config.username)]\n"
            for tool in ep.providedToolNames {
                output += "  - `\(tool)`\n"
            }
            hasConnectedNative = true
        }

        if connected.isEmpty && !hasConnectedNative {
            output += "### Connected: None\n\n"
        } else {
            if !hasConnectedNative { output += "### Connected\n" }
            for svc in connected {
                output += "- **\(svc.name)** (\(svc.id)): \(svc.tools.count) tools\n"
                for tool in svc.tools {
                    output += "  - `\(tool)`\n"
                }
            }
            output += "\n"
        }

        if available.isEmpty {
            output += "### Available: All services connected\n"
        } else {
            output += "### Available (not connected)\n"
            for svc in available {
                output += "- **\(svc.name)** (`\(svc.id)`): \(svc.summary)\n"
            }
            output += "\nUse `request_mcp_connection` with the service ID to connect.\n"
        }

        return ToolResultPayload(toolCallID: call.id, content: output)
    }

    // MARK: - Native Email Connection

    /// Configure the built-in EmailToolProvider with credentials from the approval dialog.
    private func connectEmail(call: ToolCall, credentials: [String: String]) async -> ToolResultPayload {
        guard let ep = emailProvider, let store = settingsStore else {
            return ToolResultPayload(toolCallID: call.id, content: "Email provider not available", isError: true)
        }

        let email = credentials["EMAIL_ADDRESS"] ?? ""
        let password = credentials["EMAIL_PASSWORD"] ?? ""
        let providerID = credentials["EMAIL_PROVIDER"] ?? "gmail"

        guard !email.isEmpty, !password.isEmpty else {
            return ToolResultPayload(toolCallID: call.id, content: "Email address and password are required.", isError: true)
        }

        // Resolve provider preset
        let preset = EmailProviderPreset(rawValue: providerID) ?? .gmail

        // For custom provider, expect IMAP/SMTP in credentials
        let config: EmailAccountConfig
        if preset == .custom {
            config = EmailAccountConfig(
                imapHost: credentials["IMAP_HOST"] ?? "",
                imapPort: Int(credentials["IMAP_PORT"] ?? "993") ?? 993,
                smtpHost: credentials["SMTP_HOST"] ?? "",
                smtpPort: Int(credentials["SMTP_PORT"] ?? "587") ?? 587,
                username: email,
                useTLS: true
            )
        } else {
            config = preset.makeConfig(email: email)
        }

        guard config.isConfigured else {
            return ToolResultPayload(toolCallID: call.id, content: "Incomplete email configuration. IMAP and SMTP hosts are required.", isError: true)
        }

        // Save password to Keychain
        KeychainHelper.shared.saveAPIKey(password, for: "email_\(email)")

        // Update the EmailToolProvider
        ep.updateConfig(config)

        // Persist to settings
        store.settings.emailConfig = config
        store.save()

        let tools = ep.providedToolNames.joined(separator: ", ")
        return ToolResultPayload(
            toolCallID: call.id,
            content: "Email connected as \(email) via \(preset.displayName). Available tools: \(tools)"
        )
    }
}
