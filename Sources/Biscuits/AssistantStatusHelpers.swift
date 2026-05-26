import Foundation

// MARK: - Status Helpers
// Extracted from AssistantService to reduce file size. These methods provide
// human-readable status updates and tool call descriptions for the UI.

extension AssistantService {

    func updateToolStatus(_ status: VMAgentStatus, task: String, appID: String? = nil) {
        lastActivityAt = Date()
        vmState?.updateAgentStatus(status, task: task, appID: appID)
        // Feed the live activity ticker under the golden circle. Status
        // transitions to .idle complete the latest running entry; all
        // others either start a new entry (if task changed) or are no-ops.
        if status == .idle {
            vmState?.completeLatestActivity(success: true)
        } else if !task.isEmpty {
            let icon = appID.map { Self.iconFromAppID($0) }
                ?? AgentOSActivityIcon.symbol(for: task.lowercased())
            vmState?.pushActivity(icon: icon, label: task)
        }
    }

    /// Best-effort icon lookup when we only know the owning app id.
    private static func iconFromAppID(_ id: String) -> String {
        switch id {
        case "files":    return "folder"
        case "code":     return "chevron.left.forwardslash.chevron.right"
        case "terminal": return "terminal"
        case "browser":  return "safari"
        case "notes":    return "note.text"
        case "database": return "cylinder"
        case "image":    return "photo"
        default: return "bolt.horizontal"
        }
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
