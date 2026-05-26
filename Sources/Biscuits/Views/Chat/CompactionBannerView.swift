import SwiftUI

// MARK: - Compaction Banner

/// Subtle inline pill shown at the top of the chat when `ContextCompactor`
/// has folded older turns into a `[Compacted summary of earlier conversation]`
/// block. Tapping opens `CompactedSegmentSheet` which shows the verbatim
/// originals and offers a restore action.
struct CompactionBannerView: View {
    let segment: CompactedSegment
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.compress.vertical")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(DesignSystem.accent)
                Text("Compacted \(segment.originalMessages.count) earlier turn\(segment.originalMessages.count == 1 ? "" : "s") into summary")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer(minLength: 6)
                Text("↩︎ tap to expand")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary.opacity(0.7))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(DesignSystem.accent.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(DesignSystem.accent.opacity(0.25), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .help("View the compacted turns or restore them to the conversation")
    }
}

// MARK: - Compacted Segment Sheet

/// Shown when the user taps the compaction banner. Displays the verbatim
/// originals (read-only) plus a "Restore to conversation" button that pulls
/// the turns back into the live conversation via `ContextCompactor.restore`.
struct CompactedSegmentSheet: View {
    let segment: CompactedSegment
    let onRestore: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "rectangle.compress.vertical")
                    .font(.headline)
                    .foregroundColor(DesignSystem.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(segment.originalMessages.count) compacted turn\(segment.originalMessages.count == 1 ? "" : "s")")
                        .font(.headline)
                    Text(formattedTimestamp)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()

            // Summary card
            VStack(alignment: .leading, spacing: 6) {
                Text("SUMMARY")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                Text(Self.capped(segment.summary))
                    .font(.callout)
                    .foregroundColor(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignSystem.accent.opacity(0.06))

            Divider()

            // Verbatim transcript
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(segment.originalMessages) { message in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(roleLabel(for: message.role))
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(roleColor(for: message.role))
                                Text(formattedMessageTimestamp(message.timestamp))
                                    .font(.system(size: 10))
                                    .foregroundColor(.secondary.opacity(0.7))
                                Spacer()
                            }
                            if !message.text.isEmpty {
                                Text(Self.capped(message.text))
                                    .font(.system(size: 12))
                                    .foregroundColor(.primary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let calls = message.toolCalls, !calls.isEmpty {
                                Text("→ tools: \(calls.map(\.name).joined(separator: ", "))")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .controlBackgroundColor))
                        .cornerRadius(6)
                    }
                }
                .padding(12)
            }

            Divider()

            // Footer actions
            HStack(spacing: 10) {
                Text("These messages are stored on disk and don't count against the running token budget.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
                Button(action: onRestore) {
                    Label("Restore to conversation", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignSystem.accent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 480, idealHeight: 600)
    }

    // BUG FIX: hoist `DateFormatter` to static constants. The sheet's
    // verbatim transcript can have many messages; recreating a fresh
    // formatter per row (and per timestamp render) added ICU/locale
    // setup churn for no benefit.
    private static let segmentTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private static let messageTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, HH:mm"
        return f
    }()

    private var formattedTimestamp: String {
        "Compacted \(Self.segmentTimestampFormatter.string(from: segment.compactedAt))"
    }

    private func formattedMessageTimestamp(_ date: Date) -> String {
        Self.messageTimestampFormatter.string(from: date)
    }

    private func roleLabel(for role: MessageRole) -> String {
        switch role {
        case .user: return "USER"
        case .assistant: return "ASSISTANT"
        case .tool: return "TOOL"
        case .system: return "SYSTEM"
        }
    }

    private func roleColor(for role: MessageRole) -> Color {
        switch role {
        case .user: return DesignSystem.charcoal
        case .assistant: return DesignSystem.accent
        case .tool: return Color.green
        case .system: return Color.gray
        }
    }

    // UI anti-pattern #5 guard: SwiftUI's Text + `.fixedSize(vertical:)` still
    // measures the full intrinsic size of the string even inside a
    // scrolling LazyVStack. Compacted segments can carry 100s of KB of
    // assistant transcript — cap per-cell render at 32 KiB. Full text
    // remains copy-selectable up to the cap; users can export the
    // conversation for the full value.
    fileprivate static func capped(_ s: String) -> String {
        let cap = 32_768
        if s.count <= cap { return s }
        return String(s.prefix(cap)) + "\n\n[Truncated — use Copy/Export for full content]"
    }
}
