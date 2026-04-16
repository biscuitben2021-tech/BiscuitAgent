import Foundation

// MARK: - Status Helpers
// Extracted from AssistantService to reduce file size. These methods provide
// human-readable status updates and tool call descriptions for the UI.

extension AssistantService {

    func updateToolStatus(_ status: VMAgentStatus, task: String, appID: String? = nil) {
        lastActivityAt = Date()
        vmState?.updateAgentStatus(status, task: task, appID: appID)
    }

    func statusForTool(named toolName: String) -> VMAgentStatus {
        if toolName.contains("read") || toolName.contains("list") || toolName.contains("search") { return .searching }
        if toolName.contains("write") || toolName.contains("create") || toolName.contains("edit") { return .writing }
        if toolName.contains("terminal") || toolName.contains("run") || toolName.contains("exec") { return .working }
        return .working
    }

    func friendlyToolDescription(for call: ToolCall) -> String {
        let name = call.name
        let provided = toolRouter.describeToolCall(call)
        if !provided.isEmpty && provided != name { return provided }
        // Fallback: extract path/url/command argument for a readable label
        if let path = call.arguments["path"]?.stringValue {
            return "\(humanReadableToolName(name)) \((path as NSString).lastPathComponent)"
        }
        if let url = call.arguments["url"]?.stringValue {
            return "\(humanReadableToolName(name)) \(url)"
        }
        if let command = call.arguments["command"]?.stringValue {
            let short = command.count > 40 ? String(command.prefix(40)) + "…" : command
            return "\(humanReadableToolName(name)) \(short)"
        }
        return humanReadableToolName(name)
    }

    func humanReadableToolName(_ name: String) -> String {
        name.replacingOccurrences(of: "_", with: " ").capitalized
    }
}
