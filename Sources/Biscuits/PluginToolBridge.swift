import Foundation

/// Bridges a running MCP plugin's tools into the AssistantToolRouter.
/// Each installed plugin gets one PluginToolBridge instance that translates
/// between the Biscuits tool protocol and MCP JSON-RPC calls.
@MainActor
final class PluginToolBridge: VMAppToolProvider {
    let appID: String
    let pluginName: String
    private let executor: PluginExecutor
    private var tools: [MCPToolDef]

    var providedToolNames: [String] {
        tools.map { "mcp__\(appID)__\($0.name)" }
    }

    init(pluginID: String, pluginName: String, tools: [MCPToolDef], executor: PluginExecutor) {
        self.appID = pluginID
        self.pluginName = pluginName
        self.tools = tools
        self.executor = executor
    }

    func updateTools(_ newTools: [MCPToolDef]) {
        self.tools = newTools
    }

    func mcpTools() -> [MCPToolDef] {
        tools
    }

    func mcpTool(named name: String) -> MCPToolDef? {
        tools.first { $0.name == name }
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        tools.map { tool in
            let schema = tool.inputSchema ?? MCPToolHelper.schema(properties: [:], required: [])
            return MCPToolHelper.tool(
                name: "mcp__\(appID)__\(tool.name)",
                description: "[\(pluginName)] \(tool.description)",
                schema: schema,
                format: format
            )
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        // Strip the mcp__{pluginID}__ prefix to get the original MCP tool name
        let prefix = "mcp__\(appID)__"
        let mcpToolName = String(call.name.dropFirst(prefix.count))

        // Convert ToolValue arguments to plain [String: Any]. ToolValue.jsonObject
        // recursively unwraps nested arrays and objects, so structured plugin
        // input (header maps, patch lists, etc.) survives the bridge intact.
        var args: [String: Any] = [:]
        for (key, value) in call.arguments {
            args[key] = value.jsonObject
        }

        do {
            let result = try await executor.callTool(pluginID: appID, name: mcpToolName, arguments: args)
            return ToolResultPayload(toolCallID: call.id, content: result)
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Plugin error: \(error.localizedDescription)", isError: true)
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        "[\(pluginName)] \(call.name)"
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // Detect read-only intent from the raw MCP suffix (after `mcp__<id>__`).
        // The pattern-based matrix rules (`mcp__*__*_read`, `_list`, `_get`,
        // `_search`, `_view`) already collapse these to `.auto`; this method
        // is the SECOND-LINE check used by `AssistantToolRouter` to escalate
        // `.auto` back to `.confirm` when the suffix screams "mutation"
        // (`_send`, `_delete`, `_write`, `_create`, `_update`, `_post`, …).
        //
        // When the suffix is ambiguous (no recognised read OR write verb),
        // we fall through to `false` — i.e. "not provably read-only" — so
        // freedom-mode collapse can't downgrade an unknown-shape tool to
        // `.auto` without the router re-escalating it.
        let raw = Self.rawToolName(toolName, appID: appID)
        return Self.isReadOnlySuffix(raw)
    }

    /// Plugins author tool names — Biscuits can't trust them blindly. But
    /// `_send` / `_delete` / `_write` / `_create` / `_update` / `_destroy`
    /// suffixes are the de-facto MCP convention for mutating actions, and
    /// `_read` / `_get` / `_list` / `_search` / `_view` / `_describe` /
    /// `_fetch` are the convention for read-only ones.
    ///
    /// We unconditionally opt into the router's second-line escalation: any
    /// `mcp__*` tool whose suffix isn't a known read verb gets re-escalated
    /// from `.auto` back to `.confirm`. This is load-bearing under
    /// `agentWorkspaceFreedomMode` (default `true`), which collapses every
    /// `mcp__*` tool to `.auto` via `isWorkspaceScopedTool`. Without this
    /// opt-in, every `mcp__github__create_issue` / `mcp__slack__send_message`
    /// / `mcp__stripe__create_charge` would auto-execute after install.
    /// The matrix's `mcp__*__*_read` etc. patterns still pin reads at `.auto`
    /// because `isReadOnly` returns `true` for those suffixes — escalation
    /// won't fire.
    func reportsAuthoritativeMutationStatus(for toolName: String) -> Bool {
        true
    }

    private static func rawToolName(_ prefixed: String, appID: String) -> String {
        let prefix = "mcp__\(appID)__"
        if prefixed.hasPrefix(prefix) { return String(prefixed.dropFirst(prefix.count)) }
        return prefixed
    }

    private static func isReadOnlySuffix(_ name: String) -> Bool {
        let n = name.lowercased()
        let readVerbs = ["read", "get", "list", "search", "view", "describe", "fetch", "inspect", "show", "status", "count", "summary", "info", "lookup", "query", "resolve", "diff", "ping", "health"]
        for v in readVerbs {
            if n == v { return true }
            if n.hasSuffix("_\(v)") { return true }
            if n.hasPrefix("\(v)_") { return true }
        }
        return false
    }
}
