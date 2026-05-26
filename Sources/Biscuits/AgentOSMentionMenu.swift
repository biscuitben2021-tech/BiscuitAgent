import SwiftUI

@MainActor
struct AgentOSMentionMenu: View {
    let query: String
    let suggestions: [ComposerReferenceSuggestion]
    @Binding var isShowing: Bool
    var onSelect: (ComposerReferenceSuggestion) -> Void

    @State private var highlightedIndex: Int = 0

    var body: some View {
        if isShowing {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "at")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("References")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    if !query.isEmpty {
                        Text(query)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary.opacity(0.75))
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                Divider()

                if suggestions.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Searching...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(suggestions.enumerated()), id: \.element.id) { (idx, suggestion) in
                            row(suggestion, highlighted: idx == highlightedIndex)
                                .onTapGesture {
                                    onSelect(suggestion)
                                    isShowing = false
                                }
                                .onHover { hovering in
                                    if hovering { highlightedIndex = idx }
                                }
                        }
                    }
                }
            }
            .frame(maxWidth: 520, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(.textBackgroundColor))
                    .shadow(color: Color.black.opacity(0.25), radius: 12, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
            )
            .onChange(of: query) { _ in highlightedIndex = 0 }
            .onChange(of: suggestions) { _ in
                highlightedIndex = min(highlightedIndex, max(0, suggestions.count - 1))
            }
            .modifier(MentionMenuKeyHandler(
                isShowing: $isShowing,
                highlightedIndex: $highlightedIndex,
                filteredCount: suggestions.count,
                onEnter: {
                    if suggestions.indices.contains(highlightedIndex) {
                        onSelect(suggestions[highlightedIndex])
                        isShowing = false
                    }
                }
            ))
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    private func row(_ suggestion: ComposerReferenceSuggestion, highlighted: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: suggestion.kind.systemImage)
                .font(.system(size: 14))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(suggestion.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(suggestion.kind.label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.secondary.opacity(0.1))
                        )
                }
                Text(suggestion.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(highlighted ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
    }
}

private enum MentionMenuKeyCode {
    static let upArrow: UInt16 = 126
    static let downArrow: UInt16 = 125
    static let returnKey: UInt16 = 36
    static let escape: UInt16 = 53
}

private struct MentionMenuKeyHandler: ViewModifier {
    @Binding var isShowing: Bool
    @Binding var highlightedIndex: Int
    let filteredCount: Int
    let onEnter: () -> Void

    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .onAppear {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    switch event.keyCode {
                    case MentionMenuKeyCode.upArrow:
                        guard filteredCount > 0 else { return event }
                        highlightedIndex = max(0, highlightedIndex - 1)
                        return nil
                    case MentionMenuKeyCode.downArrow:
                        guard filteredCount > 0 else { return event }
                        highlightedIndex = min(filteredCount - 1, highlightedIndex + 1)
                        return nil
                    case MentionMenuKeyCode.returnKey:
                        guard filteredCount > 0 else { return event }
                        onEnter()
                        return nil
                    case MentionMenuKeyCode.escape:
                        isShowing = false
                        return nil
                    default:
                        return event
                    }
                }
            }
            .onDisappear {
                if let monitor {
                    NSEvent.removeMonitor(monitor)
                    self.monitor = nil
                }
            }
    }
}
