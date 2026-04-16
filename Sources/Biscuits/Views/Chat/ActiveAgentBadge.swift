import SwiftUI

// MARK: - Active Agent Badge
// Small pill displayed above the chat input bar when a collaboration agent is active.
// Tap to open the agent picker.

struct ActiveAgentBadge: View {
    let agent: CollaborationAgent
    let handoffCount: Int
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Text(agent.emoji)
                    .font(.caption)
                Text(agent.name)
                    .font(.caption.weight(.medium))
                    .foregroundColor(.primary)
                Text(agent.division.capitalized)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(4)
                if handoffCount > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "arrow.triangle.swap")
                            .font(.caption2)
                        Text("\(handoffCount)")
                            .font(.caption2)
                    }
                    .foregroundColor(.secondary)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial)
            .cornerRadius(16)
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(agentColor.opacity(0.3), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var agentColor: Color {
        switch agent.color.lowercased() {
        case "red": return .red
        case "blue": return .blue
        case "green": return .green
        case "cyan": return .cyan
        case "purple": return .purple
        case "orange": return .orange
        case "yellow": return .yellow
        case "pink": return .pink
        case "indigo": return .indigo
        case "mint": return .mint
        case "teal": return .teal
        default:
            if agent.color.hasPrefix("#") { return Color(hex: agent.color) }
            return Color(hex: "#C89B3C")
        }
    }
}
