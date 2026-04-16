import Foundation

// MARK: - Tool Cache Invalidate Tool
// Lets the agent force a fresh dispatch on a cached read tool when it knows
// external state has changed in a way the auto-invalidator can't detect —
// e.g. after a long-running terminal command writes a file the agent didn't
// touch through `files_write`, or after a remote API the cache can't see has
// updated. Most of the time the per-turn / TTL policies and the automatic
// `files_write -> files_read` invalidator are enough; this tool is the escape
// hatch.

final class ToolCacheInvalidateTool: AgentToolProvider {
    let appID = "tool_cache"
    let providedToolNames = ["tool_cache_invalidate"]
    let toolVersion = "1.0.0"

    /// Reference to the same cache the router consults. Held weak so a router
    /// teardown doesn't keep the cache alive — the cache itself is owned by
    /// `AssistantToolRouter`.
    private weak var router: AssistantToolRouter?

    init(router: AssistantToolRouter) {
        self.router = router
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let schema = MCPToolHelper.schema(
            properties: [
                "tool_name": MCPToolHelper.stringProp(
                    "Optional name of a single tool whose cache entries should be dropped (e.g. 'files_read', 'web_search'). Omit to drop every cached entry."
                )
            ]
        )
        return [
            MCPToolHelper.tool(
                name: "tool_cache_invalidate",
                description: "Drop cached tool results so the next call dispatches fresh. Pass `tool_name` to invalidate just that tool's entries, or omit it to clear the entire cache. Use this only when you know external state has changed in a way the cache can't detect on its own — files_write/append/delete/move already auto-invalidate matching files_read entries.",
                schema: schema,
                format: format
            )
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        guard let cache = router?.resultCache else {
            return .failure(
                .permanent("Tool cache is not available."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        if let toolName = input.parameters["tool_name"]?.stringValue, !toolName.isEmpty {
            await cache.invalidate(toolName: toolName)
            return .success(
                .text("Invalidated cache entries for \(toolName)."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        } else {
            await cache.invalidateAll()
            return .success(
                .text("Cleared the entire tool result cache."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        if let toolName = call.arguments["tool_name"]?.stringValue, !toolName.isEmpty {
            return "Invalidate cache for \(toolName)"
        }
        return "Clear tool result cache"
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // Cache invalidation has no effect on the outside world — treat as read-only
        // so the permission matrix doesn't gate it behind confirmation.
        true
    }
}
