import SwiftUI

/// Inline banner shown above the chat input bar when the agent has self-rated
/// its last response below the pass threshold and is asking the user whether
/// to keep refining.
struct ContinuePromptView: View {
    let score: Double
    let reason: String
    let suggestedImprovement: String
    let onContinue: () -> Void
    let onStop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(scoreColor)
                Text("Self-rated \(String(format: "%.1f", score))/10")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.primary)
                Spacer()
            }

            // BUG FIX (the project guardrails UI anti-pattern #5): `reason` and
            // `suggestedImprovement` originate from an LLM-authored
            // self-critique response — they're usually short, but nothing
            // structurally caps them. Inside a banner with `fixedSize(vertical:)`,
            // a multi-KB string would force TextKit to measure the whole
            // body and stall layout. Cap at 2 KB per field.
            let promptTextCap = 2_048
            let cappedReason: String = reason.count <= promptTextCap
                ? reason
                : String(reason.prefix(promptTextCap)) + "…"
            Text(cappedReason)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !suggestedImprovement.isEmpty {
                let cappedImprovement: String = suggestedImprovement.count <= promptTextCap
                    ? suggestedImprovement
                    : String(suggestedImprovement.prefix(promptTextCap)) + "…"
                Text("Next step: \(cappedImprovement)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .italic()
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Spacer()
                Button("Stop — it's fine", action: onStop)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Continue refining", action: onContinue)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(scoreColor.opacity(0.4), lineWidth: 1)
        )
        .padding(.horizontal, 16)
    }

    private var scoreColor: Color {
        if score >= 7 { return .green }
        if score >= 4 { return .orange }
        return .red
    }
}
