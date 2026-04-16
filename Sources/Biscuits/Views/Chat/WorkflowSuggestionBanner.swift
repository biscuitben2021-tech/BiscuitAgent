import SwiftUI

/// Non-blocking banner shown above the chat input bar when the workflow
/// matcher detects a similar past workflow. Unlike the old blocking prompt
/// (which halted the send), this banner appears alongside the normal
/// response so the user can either adopt the workflow or ignore it.
struct WorkflowSuggestionBanner: View {
    let suggestion: ChatViewModel.WorkflowSuggestion
    let onAccept: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("Similar workflow detected")
                    .font(.caption.bold())
                Text(suggestion.patternName)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button("Use") { onAccept() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

            Button("Dismiss") { onDismiss() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal)
    }
}
