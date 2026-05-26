import Foundation

/// The MCP server is the agent's entire interface to the virtual computer.
/// When the user connects their API key, the model calls these tools to control everything.
/// The user sees the results in real-time in the GUI. The agent never needs vision.
@MainActor
final class VMMCPServer: ObservableObject {
    let vmState: VMState
    private var appProviders: [String: any VMAppToolProvider] = [:]

    init(vmState: VMState) {
        self.vmState = vmState
    }

    func registerApp(_ provider: any VMAppToolProvider) {
        appProviders[provider.appID] = provider
    }

    /// Execute any tool call from the model. Routes to the correct app.
    ///
    /// NOTE: This class is currently dead code — no call site constructs
    /// `VMMCPServer` as of audit #22 (2026-04-24). The tool-dispatch path in
    /// use is `AssistantToolRouter`. The class is retained for reference but
    /// MUST preserve the credentials-gated redaction below so that any future
    /// re-wiring cannot regress the protections installed by fixes #98/#99/#105.
    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let isCredTool = AssistantToolRouter.isCredentialsGatedTool(call.name)
        let argsDetail = isCredTool
            ? "[redacted — credentials-gated tool]"
            : describeArgs(call.arguments)
        vmState.logActivity(.toolCalled, title: call.name, detail: argsDetail)

        // System-level tools
        if let result = await executeSystemTool(call) {
            let resultDetail = isCredTool
                ? "[redacted — credentials-gated tool]"
                : String(result.content.prefix(200))
            vmState.logActivity(.toolResult, title: call.name, detail: resultDetail)
            return result
        }

        // App-level tools — find which app owns this tool
        for (_, provider) in appProviders {
            if provider.providedToolNames.contains(call.name) {
                let result = await provider.execute(call)
                let resultDetail = isCredTool
                    ? "[redacted — credentials-gated tool]"
                    : String(result.content.prefix(200))
                vmState.logActivity(.toolResult, appID: provider.appID,
                    title: call.name, detail: resultDetail)
                return result
            }
        }

        return ToolResultPayload(toolCallID: call.id,
            content: "Unknown tool '\(call.name)'. Available: \(allToolNames().joined(separator: ", "))", isError: true)
    }

    /// All tool definitions for the model API.
    func allToolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        systemToolDefinitions(format: format) + appProviders.values.flatMap { $0.toolDefinitions(format: format) }
    }

    func allToolNames() -> [String] {
        systemToolNames + appProviders.values.flatMap(\.providedToolNames)
    }

    func appID(for toolName: String) -> String? {
        if systemToolNames.contains(toolName) { return "_system" }
        return appProviders.values.first { $0.providedToolNames.contains(toolName) }?.appID
    }

    // MARK: - System Tools

    private let systemToolNames = [
        "vm_open_app", "vm_close_app", "vm_list_windows", "vm_focus_window",
        "vm_clipboard_read", "vm_clipboard_write", "vm_clipboard_history_read",
        "vm_status", "vm_get_state"
    ]

    private func executeSystemTool(_ call: ToolCall) async -> ToolResultPayload? {
        switch call.name {
        case "vm_open_app":
            guard let appID = call.arguments["app_id"]?.stringValue else {
                return err(call, "Missing app_id")
            }
            vmState.openWindow(appID: appID, title: call.arguments["title"]?.stringValue)
            vmState.updateAgentStatus(.working, task: "Opened \(appID)", appID: appID)
            return ok(call, "Opened \(appID)")

        case "vm_close_app":
            guard let appID = call.arguments["app_id"]?.stringValue else { return err(call, "Missing app_id") }
            for w in vmState.windowsForApp(appID) { vmState.closeWindow(id: w.id) }
            return ok(call, "Closed all \(appID) windows")

        case "vm_list_windows":
            let list = vmState.session.openWindows.map { "[\($0.appID)] \($0.title) \($0.isActive ? "(active)" : "")" }
            return ok(call, list.isEmpty ? "No windows open." : list.joined(separator: "\n"))

        case "vm_focus_window":
            guard let title = call.arguments["title"]?.stringValue else { return err(call, "Missing title") }
            if let w = vmState.session.openWindows.first(where: { $0.title.localizedCaseInsensitiveContains(title) }) {
                vmState.focusWindow(id: w.id)
                return ok(call, "Focused: \(w.title)")
            }
            return err(call, "No window matching '\(title)'")

        case "vm_clipboard_read":
            return ok(call, vmState.clipboardText.isEmpty ? "(empty)" : vmState.clipboardText)

        case "vm_clipboard_write":
            guard let text = call.arguments["text"]?.stringValue else { return err(call, "Missing text") }
            vmState.copyToClipboard(text, from: "agent")
            return ok(call, "Copied \(text.count) chars to clipboard")

        case "vm_clipboard_history_read":
            // Tier 3: in-process ring of the last N agent-driven writes.
            let history = vmState.clipboardHistory()
            if history.isEmpty { return ok(call, "(clipboard history empty)") }
            let iso = ISO8601DateFormatter()
            let lines = history.enumerated().map { (i, entry) in
                "[\(i+1)] \(iso.string(from: entry.at))  [\(entry.source)]  \(entry.text)"
            }
            return ok(call, lines.joined(separator: "\n"))

        case "vm_status":
            let msg = call.arguments["message"]?.stringValue ?? "Working..."
            vmState.updateAgentStatus(.working, task: msg)
            vmState.postNotification(appID: "_system", title: "Biscuits", body: msg)
            return ok(call, "Status: \(msg)")

        case "vm_get_state":
            return ok(call, vmState.contextForAgent())

        default:
            return nil
        }
    }

    private func systemToolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "vm_open_app", description: "Open an app window in the VM",
                schema: h.schema(properties: ["app_id": h.stringProp("App ID: files, browser, notes, code, terminal"),
                    "title": h.stringProp("Optional window title")], required: ["app_id"]), format: format),
            h.tool(name: "vm_close_app", description: "Close all windows of an app",
                schema: h.schema(properties: ["app_id": h.stringProp("App ID to close")], required: ["app_id"]), format: format),
            h.tool(name: "vm_list_windows", description: "List all open windows",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "vm_focus_window", description: "Bring a window to front by title",
                schema: h.schema(properties: ["title": h.stringProp("Window title to find")], required: ["title"]), format: format),
            h.tool(name: "vm_clipboard_read", description: "Read the VM clipboard",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "vm_clipboard_write", description: "Write to the VM clipboard",
                schema: h.schema(properties: ["text": h.stringProp("Text to copy")], required: ["text"]), format: format),
            h.tool(name: "vm_clipboard_history_read",
                description: "Read the last N agent-driven clipboard writes (newest first, up to 20 entries).",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "vm_status", description: "Post a status update the user can see",
                schema: h.schema(properties: ["message": h.stringProp("Status message")], required: ["message"]), format: format),
            h.tool(name: "vm_get_state", description: "Get full VM state: open windows, files, clipboard",
                schema: h.schema(properties: [:]), format: format),
        ]
    }

    // MARK: - Helpers

    private func ok(_ call: ToolCall, _ content: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: call.id, content: content)
    }
    private func err(_ call: ToolCall, _ msg: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: call.id, content: "Error: \(msg)", isError: true)
    }
    private func describeArgs(_ args: [String: ToolValue]) -> String {
        args.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    }
}
