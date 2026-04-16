import Foundation

/// Flat index of settings labels for cross-tab search in SettingsView.
struct SettingsSearchHelper {
    struct SettingsEntry {
        let label: String
        let tab: String  // "General", "Model", "Tools", "Diagnostics"
        let section: String
    }

    static let entries: [SettingsEntry] = [
        // General
        SettingsEntry(label: "Assistant Name", tab: "General", section: "Identity"),
        SettingsEntry(label: "Soul File", tab: "General", section: "Identity"),
        SettingsEntry(label: "Memories", tab: "General", section: "Identity"),
        SettingsEntry(label: "Special Instructions", tab: "General", section: "Behavior"),
        SettingsEntry(label: "Automation Mode", tab: "General", section: "Behavior"),
        SettingsEntry(label: "Email Provider", tab: "General", section: "Email"),
        SettingsEntry(label: "Workspace Organization", tab: "General", section: "Workspace"),
        // Model
        SettingsEntry(label: "Provider", tab: "Model", section: "Provider"),
        SettingsEntry(label: "API Key", tab: "Model", section: "Authentication"),
        SettingsEntry(label: "OAuth", tab: "Model", section: "Authentication"),
        SettingsEntry(label: "Model Name", tab: "Model", section: "Model Selection"),
        SettingsEntry(label: "Context Window", tab: "Model", section: "Model Selection"),
        SettingsEntry(label: "Max Tokens Per Message", tab: "Model", section: "Limits"),
        SettingsEntry(label: "Streaming", tab: "Model", section: "Streaming"),
        // Tools
        SettingsEntry(label: "Custom Tools", tab: "Tools", section: "Custom HTTP Tools"),
        SettingsEntry(label: "MCP Connections", tab: "Tools", section: "MCP"),
        SettingsEntry(label: "Tool Audit", tab: "Tools", section: "Audit"),
        SettingsEntry(label: "Auto-test New Skills", tab: "Tools", section: "Skills"),
        // Diagnostics
        SettingsEntry(label: "Budget", tab: "Diagnostics", section: "Budget & Cost"),
        SettingsEntry(label: "Token Usage", tab: "Diagnostics", section: "Usage"),
        SettingsEntry(label: "Evaluation Harness", tab: "Diagnostics", section: "Evals"),
        SettingsEntry(label: "Tool Cache", tab: "Diagnostics", section: "Cache"),
        SettingsEntry(label: "Backup", tab: "Diagnostics", section: "Backup"),
        SettingsEntry(label: "Crash Logs", tab: "Diagnostics", section: "Crash Logs"),
        SettingsEntry(label: "Compaction Mode", tab: "Diagnostics", section: "Memory"),
        SettingsEntry(label: "Grounding Mode", tab: "Diagnostics", section: "Grounding"),
    ]

    /// Search for settings matching a query (case-insensitive substring match).
    static func search(query: String) -> [SettingsEntry] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        let q = query.lowercased()
        return entries.filter {
            $0.label.lowercased().contains(q) ||
            $0.section.lowercased().contains(q) ||
            $0.tab.lowercased().contains(q)
        }
    }
}
