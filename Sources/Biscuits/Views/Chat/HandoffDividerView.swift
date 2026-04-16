import SwiftUI

// MARK: - Handoff Divider View
// Visual indicator shown in the chat message list when a collaboration_handoff tool call occurs.
// Displays the handoff direction, agents involved, and reason.

struct HandoffDividerView: View {
    let fromAgent: String
    let toAgent: String
    let toEmoji: String
    let reason: String

    var body: some View {
        VStack(spacing: 6) {
            // Divider line
            HStack(spacing: 8) {
                Rectangle()
                    .fill(Color(hex: "#C89B3C").opacity(0.3))
                    .frame(height: 1)

                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.swap")
                        .font(.caption2)
                    Text("Agent Handoff")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundColor(Color(hex: "#C89B3C"))

                Rectangle()
                    .fill(Color(hex: "#C89B3C").opacity(0.3))
                    .frame(height: 1)
            }

            // Handoff details
            HStack(spacing: 6) {
                Text(fromAgent)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Image(systemName: "arrow.right")
                    .font(.system(size: 9))
                    .foregroundColor(Color(hex: "#C89B3C"))
                Text("\(toEmoji) \(toAgent)")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.primary)
            }

            if !reason.isEmpty {
                Text(reason)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 16)
    }

    /// Create from a tool call's arguments, resolving agent names from the catalog.
    static func from(toolCall: ToolCall, catalog: AgentCatalog?, currentAgentName: String?) -> HandoffDividerView? {
        guard toolCall.name == "collaboration_handoff" else { return nil }

        let toAgentID = toolCall.arguments["to_agent"]?.stringValue ?? "Unknown"
        let reason = toolCall.arguments["reason"]?.stringValue ?? ""

        let resolved = catalog?.agent(byID: toAgentID)
        let toName = resolved?.name ?? toAgentID
        let toEmoji = resolved?.emoji ?? "🤖"
        let fromName = currentAgentName ?? "Previous Agent"

        return HandoffDividerView(
            fromAgent: fromName,
            toAgent: toName,
            toEmoji: toEmoji,
            reason: reason
        )
    }
}
