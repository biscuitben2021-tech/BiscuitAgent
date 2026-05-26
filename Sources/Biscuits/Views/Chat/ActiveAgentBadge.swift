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
                    .font(DesignSystem.sans(12, weight: .medium))
                    .foregroundColor(DesignSystem.ink)
                Text(agent.division.capitalized)
                    .font(DesignSystem.mono(10))
                    .foregroundColor(DesignSystem.muted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(DesignSystem.ivory)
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
                    .foregroundColor(DesignSystem.muted)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(DesignSystem.raised)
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
            return DesignSystem.accent
        }
    }
}
