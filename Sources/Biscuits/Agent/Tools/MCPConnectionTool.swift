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
        ["request_mcp_connection", "list_mcp_connections", "describe_mcp_tool", "call_mcp_tool"]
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
            h.tool(
                name: "describe_mcp_tool",
                description: "Describe a connected MCP tool's input schema and description. Use this before call_mcp_tool when you need the exact arguments for a tool that is not present as a direct tool definition.",
                schema: h.schema(
                    properties: [
                        "plugin_id": h.stringProp("Connected MCP plugin ID, e.g. 'web-research-mcp'"),
                        "tool_name": h.stringProp("Raw MCP tool name, e.g. 'web_fetch' (not the mcp__... prefixed name)")
                    ],
                    required: ["plugin_id", "tool_name"]
                ),
                format: format
            ),
            h.tool(
                name: "call_mcp_tool",
                description: "Call any tool from a connected MCP plugin by plugin_id and raw tool_name. This is the universal fallback when the direct mcp__<plugin>__<tool> definition is not visible because the provider has a tool-count limit. Prefer describe_mcp_tool first if unsure about arguments.",
                schema: h.schema(
                    properties: [
                        "plugin_id": h.stringProp("Connected MCP plugin ID, e.g. 'web-research-mcp'"),
                        "tool_name": h.stringProp("Raw MCP tool name, e.g. 'web_fetch' (not the mcp__... prefixed name)"),
                        "arguments": [
                            "type": "object",
                            "description": "JSON object of arguments for the MCP tool. Use {} when the tool takes no arguments.",
                            "additionalProperties": true
                        ],
                        "arguments_json": h.stringProp("Optional fallback: JSON object string for the arguments. Used only when 'arguments' is absent.")
                    ],
                    required: ["plugin_id", "tool_name"]
                ),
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
        case "describe_mcp_tool":
            return executeDescribeMCPTool(call)
        case "call_mcp_tool":
            return await executeCallMCPTool(call)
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
        case "describe_mcp_tool":
            return "Describing MCP tool \(call.arguments["tool_name"]?.stringValue ?? "unknown")"
        case "call_mcp_tool":
            return "Calling MCP tool \(call.arguments["plugin_id"]?.stringValue ?? "?")/\(call.arguments["tool_name"]?.stringValue ?? "?")"
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "list_mcp_connections" || toolName == "describe_mcp_tool"
    }

    /// Whole-token, two-sided check for whether an inner MCP tool name reads
    /// like a read-only operation. `call_mcp_tool` is the single matrix-gated
    /// surface where per-call `.confirm` escalation can't fire, so this is the
    /// ONLY thing standing between approve-once-then-pivot and confused-deputy
    /// mutation. The previous prefix/suffix substring match fell open for
    /// names like `view_modify_post`, `list_and_delete_secrets`,
    /// `get_or_set_token`, and `search_and_destroy` — a polite-verb prefix is
    /// not a security check. We now:
    ///   1. Tokenise on `_` (the MCP convention).
    ///   2. Reject outright if ANY token is in the mutating-verb deny list.
    ///   3. Require at least one token to be a recognised read verb.
    /// Names with no read verb at all (e.g. `foo_bar`) fall through to refused,
    /// pushing the agent back onto the direct `mcp__<plugin>__<tool>` route
    /// where `PluginToolBridge.reportsAuthoritativeMutationStatus` and the
    /// matrix's `mcp__*__*_<verb>` patterns do the gating per-call.
    private func isReadOnlyMCPToolName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        let tokens = lowered.split(separator: "_").map(String.init)
        guard !tokens.isEmpty else { return false }
        let readVerbs: Set<String> = [
            "read", "get", "list", "search", "view", "describe", "fetch",
            "inspect", "show", "status", "count", "summary", "info",
            "lookup", "query", "resolve", "diff", "ping", "health"
        ]
        // Deny list — any token that looks like it mutates remote state forces
        // refusal even if a read verb is also present (`get_or_destroy`,
        // `view_modify_post`, …).
        let mutatingVerbs: Set<String> = [
            "write", "create", "update", "delete", "remove", "destroy",
            "send", "post", "put", "patch", "modify", "set", "edit", "add",
            "insert", "drop", "clear", "reset", "publish", "execute", "exec",
            "run", "trigger", "fire", "kill", "stop", "start", "restart",
            "deploy", "rollback", "merge", "push", "fork", "close", "approve",
            "reject", "transfer", "pay", "charge", "refund", "cancel",
            "schedule", "subscribe", "unsubscribe", "invite", "kick", "ban",
            "mute", "promote", "demote", "grant", "revoke", "rename", "move",
            "copy", "upload"
        ]
        if tokens.contains(where: { mutatingVerbs.contains($0) }) {
            return false
        }
        return tokens.contains(where: { readVerbs.contains($0) })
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
                let rawTools = pluginManager.mcpTools(pluginID: svc.id)
                if rawTools.isEmpty {
                    for tool in svc.tools {
                        output += "  - `\(tool)`\n"
                    }
                } else {
                    for tool in rawTools {
                        output += "  - `\(tool.name)` — \(tool.description)\n"
                    }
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

    // MARK: - describe_mcp_tool / call_mcp_tool

    private func executeDescribeMCPTool(_ call: ToolCall) -> ToolResultPayload {
        guard let pluginID = call.arguments["plugin_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !pluginID.isEmpty else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing required parameter: plugin_id", isError: true)
        }
        guard let toolName = call.arguments["tool_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !toolName.isEmpty else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing required parameter: tool_name", isError: true)
        }
        guard let tool = pluginManager.mcpTool(pluginID: pluginID, toolName: toolName) else {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "No running MCP tool named '\(toolName)' on plugin '\(pluginID)'. Use list_mcp_connections to see connected tools.",
                isError: true
            )
        }

        let schemaText: String
        if let schema = tool.inputSchema,
           let data = try? JSONSerialization.data(withJSONObject: schema, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            schemaText = str
        } else {
            schemaText = "{}"
        }
        return ToolResultPayload(toolCallID: call.id, content: """
        MCP tool: \(pluginID)/\(tool.name)
        Description: \(tool.description)
        Input schema:
        \(schemaText)
        """)
    }

    private func executeCallMCPTool(_ call: ToolCall) async -> ToolResultPayload {
        guard let pluginID = call.arguments["plugin_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !pluginID.isEmpty else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing required parameter: plugin_id", isError: true)
        }
        guard let toolName = call.arguments["tool_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !toolName.isEmpty else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing required parameter: tool_name", isError: true)
        }
        guard pluginManager.isRunning(pluginID) else {
            return ToolResultPayload(toolCallID: call.id, content: "MCP plugin '\(pluginID)' is not running. Use request_mcp_connection or start the plugin first.", isError: true)
        }

        // SECURITY: `call_mcp_tool` is a single matrix-gated tool — once the
        // user approves it, the model could pivot to ANY inner MCP tool, including
        // mutating ones (`*_send`, `*_delete`, `*_write`, …). Direct `mcp__<id>__<tool>`
        // calls route through `PluginToolBridge` where the router escalates
        // mutations back to `.confirm` per-call. To prevent `call_mcp_tool` from
        // serving as a confused-deputy bypass of that escalation, we refuse to
        // dispatch inner mutations through this surface and tell the agent to
        // invoke the direct tool instead. Read-only suffixes (`_read`, `_list`,
        // `_search`, `_get`, …) are still allowed because the matrix would
        // resolve them to `.auto` anyway.
        if !isReadOnlyMCPToolName(toolName) {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Refused: call_mcp_tool cannot be used to invoke mutating MCP actions (tool name '\(toolName)' is not a recognised read-only verb). Call the direct tool 'mcp__\(pluginID)__\(toolName)' instead — it goes through per-call permission gating.",
                isError: true
            )
        }

        let args: [String: Any]
        if let object = call.arguments["arguments"]?.objectValue {
            args = object.mapValues { $0.jsonObject }
        } else if let json = call.arguments["arguments_json"]?.stringValue,
                  let data = json.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            args = parsed
        } else {
            args = [:]
        }

        do {
            let result = try await pluginManager.callMCPTool(pluginID: pluginID, toolName: toolName, arguments: args)
            return ToolResultPayload(toolCallID: call.id, content: result)
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "MCP tool error: \(error.localizedDescription)", isError: true)
        }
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
        CredentialStore.shared.saveAPIKey(password, for: "email_\(email)")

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
