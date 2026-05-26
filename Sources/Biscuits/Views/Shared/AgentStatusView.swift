import SwiftUI

struct AgentStatusView: View {
    let agentState: VMAgentState

    var body: some View {
        HStack(spacing: 6) {
            // BUG FIX: `.repeatForever` does not cleanly stop when the value
            // it binds to changes — the animation can be left "in flight" with
            // residual opacity wobble after the status leaves `.thinking`.
            // Apply the repeating animation ONLY while thinking; once the
            // status changes the modifier evaluates to `nil` and the opacity
            // snaps to its non-thinking value (1.0) without a lingering loop.
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .opacity(agentState.status == .thinking ? 0.6 : 1)
                .animation(
                    agentState.status == .thinking
                        ? .easeInOut(duration: 0.8).repeatForever(autoreverses: true)
                        : .default,
                    value: agentState.status == .thinking
                )

            Text(statusLabel)
                .font(.caption)
                .foregroundColor(.secondary)

            if !agentState.currentTask.isEmpty {
                Text(agentState.currentTask)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            if agentState.progress > 0 && agentState.progress < 1 {
                ProgressView(value: agentState.progress)
                    .frame(width: 60)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    private var statusColor: Color {
        switch agentState.status {
        case .idle: return .gray
        case .thinking: return .blue
        case .writing: return .purple
        case .searching: return .green
        case .reading: return .teal
        case .working: return .orange
        case .done: return .green
        case .error: return .red
        case .waitingApproval: return .yellow
        }
    }

    private var statusLabel: String {
        switch agentState.status {
        case .idle: return "Ready"
        case .thinking: return "Thinking..."
        case .writing: return "Writing..."
        case .searching: return "Searching..."
        case .reading: return "Reading..."
        case .working: return "Working..."
        case .done: return "Done"
        case .error: return "Error"
        case .waitingApproval: return "Waiting for approval"
        }
    }
}
