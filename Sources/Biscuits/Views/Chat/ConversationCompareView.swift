import SwiftUI

// MARK: - ConversationCompareView

/// Side-by-side diff view for a parent conversation and one of its forks.
/// Triggered by the `/compare <fork_id>` slash command, which sets
/// `ChatViewModel.pendingComparison` and pops this view as a sheet.
///
/// The two columns are aligned by message index counted from the branch
/// anchor onwards, so it's easy to eyeball where the runs diverged. Common
/// history (everything before the anchor) is shown collapsed at the top.
struct ConversationCompareView: View {
    let comparison: ConversationComparison
    var onMergeFork: (() -> Void)? = nil
    var onClose: () -> Void

    @State private var showCommonHistory: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            commonHistoryToggle
            Divider()
            ScrollView {
                // BUG FIX: use LazyVStack so long conversations don't
                // eagerly materialize every row of common history + every
                // diverged row at mount time. The original VStack would
                // measure all children up-front, which on long conversations
                // (hundreds of messages of common history) could push layout
                // through the white-screen regression threshold.
                LazyVStack(alignment: .leading, spacing: 0) {
                    if showCommonHistory {
                        commonHistorySection
                        Divider().padding(.vertical, 6)
                    }
                    divergedSection
                }
                .padding(12)
            }
            Divider()
            footer
        }
        .frame(minWidth: 820, idealWidth: 980, minHeight: 540, idealHeight: 680)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundColor(DesignSystem.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("Compare conversations")
                    .font(.headline)
                Text("Aligned by message index from the branch anchor")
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
            .help("Close comparison")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var commonHistoryToggle: some View {
        HStack {
            Toggle(isOn: $showCommonHistory) {
                Text("Show common history before branch anchor")
                    .font(.caption)
            }
            .toggleStyle(.checkbox)
            Spacer()
            if let anchorIdx = comparison.parentAnchorIndex {
                Text("Anchor: message #\(anchorIdx + 1)")
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    // MARK: - Common History (collapsed by default)

    @ViewBuilder
    private var commonHistorySection: some View {
        // BUG FIX: `Array.prefix(through:)` traps when the index is out of
        // bounds. When `comparison.parentAnchorIndex` is nil (legacy fork
        // without an anchor, anchor referencing a message that was edited
        // away, or a comparison built programmatically with `anchorMessageID:
        // nil`), `pAnchor` was `-1`, `max(-1, 0)` was `0`, and `prefix(through:
        // 0)` then crashed when `parent.messages` was empty. Without an
        // anchor there IS no common history — show none.
        let pAnchor = comparison.parentAnchorIndex ?? -1
        let common: [AssistantMessage] = pAnchor >= 0
            ? Array(comparison.parent.messages.prefix(pAnchor + 1))
            : []
        VStack(alignment: .leading, spacing: 4) {
            Text("COMMON HISTORY")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.secondary)
            ForEach(common) { msg in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: msg.role == .user ? "person.fill" : "sparkles")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                    Text(msg.text.prefix(180))
                        .font(.system(size: 11))
                        .foregroundColor(.primary.opacity(0.85))
                        .lineLimit(3)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(6)
                .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4))
            }
        }
    }

    // MARK: - Diverged Section

    /// Identifiable wrapper for a single row of the diverged section so
    /// `ForEach` keys rows by stable message UUIDs instead of array offset.
    private struct DivergedRowEntry: Identifiable {
        let id: String
        let index: Int
        let row: (parent: AssistantMessage?, fork: AssistantMessage?)
    }

    private var divergedIdentifiableRows: [DivergedRowEntry] {
        comparison.divergedRows.enumerated().map { index, row in
            // Composite id: both message UUIDs, falling back to the row
            // index for rows where both sides are nil (defensive — the
            // upstream `divergedRows` never emits double-nil rows today).
            let pPart = row.parent?.id.uuidString ?? "_"
            let fPart = row.fork?.id.uuidString ?? "_"
            let id = (pPart == "_" && fPart == "_") ? "row\(index)" : "\(pPart)|\(fPart)"
            return DivergedRowEntry(id: id, index: index, row: row)
        }
    }

    private var divergedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                columnTitle(comparison.parent, label: "PARENT")
                columnTitle(comparison.fork, label: "FORK")
            }
            // BUG FIX: `id: \.offset` keyed each row by its position, so
            // when either side gained or lost a message the offsets stayed
            // the same but the content at each offset shifted. SwiftUI then
            // reused state across content changes (and replayed transition
            // animations for the wrong row). Wrap each diverged tuple in an
            // identifiable shell keyed by the underlying message UUIDs so
            // SwiftUI tracks identity correctly across mutations.
            ForEach(divergedIdentifiableRows) { entry in
                rowView(row: entry.row, rowIndex: entry.index)
            }
            if comparison.divergedRows.isEmpty {
                Text("Both sides are identical past the branch anchor.")
                    .font(.caption.italic())
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            }
        }
    }

    private func columnTitle(_ conv: Conversation, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.secondary)
            Text(conv.title)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
            Text(conv.id.uuidString.prefix(8))
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(.secondary.opacity(0.7))
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rowView(row: (parent: AssistantMessage?, fork: AssistantMessage?), rowIndex: Int) -> some View {
        HStack(alignment: .top, spacing: 8) {
            messageCell(row.parent, side: .parent, otherSide: row.fork, index: rowIndex)
            messageCell(row.fork, side: .fork, otherSide: row.parent, index: rowIndex)
        }
        .padding(.vertical, 2)
    }

    private enum Side { case parent, fork }

    @ViewBuilder
    private func messageCell(_ msg: AssistantMessage?, side: Side, otherSide: AssistantMessage?, index: Int) -> some View {
        if let msg {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: msg.role == .user ? "person.fill" : "sparkles")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                    Text(msg.role.rawValue.uppercased())
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.secondary)
                    Text("#\(index + 1)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary.opacity(0.6))
                    Spacer(minLength: 0)
                }
                // BUG FIX (the project guardrails UI anti-pattern #5): assistant or user
                // messages with quoted tool output can run to tens of KB.
                // The compare view renders TWO of these side-by-side per
                // row; a 100 KB message on each side would double the
                // layout cost. Cap at 32 KB per side — plenty to see the
                // diff intent at a glance; the full text lives in the
                // original conversation.
                let compareTextCap = 32_768
                let renderedCompare: String = {
                    if msg.text.isEmpty { return "(no text)" }
                    if msg.text.count <= compareTextCap { return msg.text }
                    return String(msg.text.prefix(compareTextCap)) + "\n\n[Preview truncated — \(msg.text.count) chars total.]"
                }()
                Text(renderedCompare)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .background(highlightColor(for: msg, otherSide: otherSide, side: side),
                        in: RoundedRectangle(cornerRadius: 6))
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading) {
                Text("—")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.4))
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    /// Tint matched cells neutral, mismatched cells with a gentle accent so the
    /// diff jumps out without overwhelming the message text.
    private func highlightColor(for msg: AssistantMessage, otherSide: AssistantMessage?, side: Side) -> Color {
        guard let other = otherSide else {
            // One side has a message the other doesn't — divergence.
            return side == .parent
                ? DesignSystem.ivory.opacity(0.7)
                : DesignSystem.accent.opacity(0.10)
        }
        if other.text == msg.text { return Color.secondary.opacity(0.05) }
        return side == .parent
            ? DesignSystem.ivory.opacity(0.7)
            : DesignSystem.accent.opacity(0.10)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            if let onMergeFork, comparison.fork.isFork {
                Button {
                    onMergeFork()
                } label: {
                    Label("Merge fork into parent", systemImage: "arrow.triangle.merge")
                }
            }
            Spacer()
            Button("Done") { onClose() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(12)
    }
}

// MARK: - ForkCloseSheet

/// Sheet shown when the user closes (or right-clicks → "Close fork…") a fork
/// conversation. Lets them merge the fork's diverged messages back into the
/// parent or discard the fork (rolling back its file edits).
struct ForkCloseSheet: View {
    let fork: Conversation
    var onMerge: () -> Void
    var onDiscard: () -> Void
    var onCancel: () -> Void

    @State private var isConfirmingDiscard: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.title2)
                    .foregroundColor(DesignSystem.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Close fork")
                        .font(.headline)
                    Text(fork.title)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                optionRow(
                    icon: "arrow.triangle.merge",
                    title: "Merge into parent",
                    subtitle: "Replace the parent's messages from the branch anchor onwards with this fork's tail. The parent's file edits are kept."
                )
                Button(action: onMerge) {
                    Label("Merge fork into parent", systemImage: "arrow.triangle.merge")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignSystem.accent)

                Divider().padding(.vertical, 4)

                optionRow(
                    icon: "trash",
                    title: "Discard fork",
                    subtitle: "Delete this fork conversation and roll back every file edit it made — restoring each affected file to the state it was in before the fork."
                )
                Button(role: .destructive, action: { isConfirmingDiscard = true }) {
                    Label("Discard fork & roll back edits", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .alert("Discard this fork?", isPresented: $isConfirmingDiscard) {
            Button("Discard", role: .destructive) { onDiscard() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every file the fork edited will be rolled back to its pre-branch state. This cannot be undone.")
        }
    }

    private func optionRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
