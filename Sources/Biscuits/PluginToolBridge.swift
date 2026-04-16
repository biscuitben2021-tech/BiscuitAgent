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
        // Conservative: treat all plugin tools as non-read-only (require approval)
        false
    }
}
