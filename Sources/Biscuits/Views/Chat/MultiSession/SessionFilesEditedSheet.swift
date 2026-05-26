import SwiftUI

// MARK: - Files Edited Sheet (Phase C)
//
// A `.sheet`-presented modal that lists every `MultiSessionFileEdit` the
// session accumulated. Triggered from the expanded card's inline "Show all"
// button or the grid card's "files edited" tap target.
//
// the project guardrails anti-pattern compliance:
//   #1 Sheet has an explicit `.frame(minWidth:, minHeight:)` so the modal
//      can't render at zero size on a narrow window.
//   #5 The row list uses `List` (lazy by default) so a 500-row session
//      doesn't eagerly instantiate 500 row views.
//   Cap: we cap the rendered list at `Self.maxRows` (500) — older entries
//      are summarized in a footer row. Even with the lazy `List`, we don't
//      want to keep 10k mutations alive in the view-model snapshot just so
//      the user can scroll a sheet they'll close in two seconds.
//   #6 Empty state: three primitives only — SF Symbol + Text + Button.
struct SessionFilesEditedSheet: View {
    /// The session whose edits this sheet displays. Captured by value; the
    /// sheet rebinds when the host's `MultiSession` changes.
    let session: MultiSession
    /// Close handler — host sets the sheet's presented binding to `false`.
    let onClose: () -> Void

    /// Hard cap on rendered rows. Sessions in heavy refactor passes can
    /// accumulate hundreds of `files_edit` calls; rendering them all in one
    /// frame would stall List's diffing pass. 500 is a comfortable ceiling
    /// for a single session (the agent rarely touches more than a few dozen
    /// files even on big tasks); anything beyond that is summarized in the
    /// footer.
    private static let maxRows: Int = 500

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        // Sheet frame floor (anti-pattern #1). The host's `.sheet` modifier
        // doesn't set its own min size, so without this the sheet can lay
        // out at zero on a very narrow window. 480 × 360 is roomy enough
        // for the path column plus the badge column plus the timestamp.
        .frame(minWidth: 480, idealWidth: 560, minHeight: 360, idealHeight: 480)
    }

    // MARK: - Sub-views

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 13))
                .foregroundStyle(DesignSystem.muted)
            VStack(alignment: .leading, spacing: 2) {
                Text("Files edited")
                    .font(DesignSystem.sans(15, weight: .semibold))
                    .foregroundStyle(DesignSystem.ink)
                Text(session.title)
                    .font(DesignSystem.sans(11))
                    .foregroundStyle(DesignSystem.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(DesignSystem.muted)
            }
            .buttonStyle(.plain)
            .help("Close")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var content: some View {
        let total = session.filesEdited.count
        if total == 0 {
            emptyState
        } else {
            // `List` is lazy by default — rows materialize only when they
            // enter the viewport, so a 500-row session doesn't pay the
            // cost of all 500 row views at once (anti-pattern #5).
            let rendered = Array(session.filesEdited.suffix(Self.maxRows))
            List(rendered) { edit in
                row(for: edit)
            }
            .listStyle(.inset)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            // Primitive #1
            Image(systemName: "doc")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(DesignSystem.muted)
            // Primitive #2
            Text("No file edits yet.")
                .font(DesignSystem.sans(13))
                .foregroundStyle(DesignSystem.muted)
            Spacer(minLength: 0)
        }
        // Fill the available content area so the centred message ends up in
        // the visual middle of the modal — anti-pattern #7.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(for edit: MultiSessionFileEdit) -> some View {
        HStack(spacing: 10) {
            intentBadge(for: edit.intent)
            VStack(alignment: .leading, spacing: 3) {
                // Path — truncated from the HEAD when too long because the
                // tail (the filename) is the most useful part for the user.
                Text(displayPath(edit.path))
                    .font(DesignSystem.mono(12))
                    .foregroundStyle(DesignSystem.ink)
                    .lineLimit(1)
                    .truncationMode(.head)
                if !edit.summary.isEmpty {
                    Text(edit.summary)
                        .font(DesignSystem.sans(11))
                        .foregroundStyle(DesignSystem.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 0)
            Text(formatTimestamp(edit.timestamp))
                .font(DesignSystem.sans(10))
                .foregroundStyle(DesignSystem.muted)
                .lineLimit(1)
        }
        .padding(.vertical, 4)
    }

    private var footer: some View {
        let total = session.filesEdited.count
        let truncatedCount = max(0, total - Self.maxRows)
        return HStack(spacing: 6) {
            if truncatedCount > 0 {
                Image(systemName: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(DesignSystem.muted)
                Text("Showing latest \(Self.maxRows) of \(total) — \(truncatedCount) older entries truncated")
                    .font(DesignSystem.sans(11))
                    .foregroundStyle(DesignSystem.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text("\(total) \(total == 1 ? "edit" : "edits") total")
                    .font(DesignSystem.sans(11))
                    .foregroundStyle(DesignSystem.muted)
            }
            Spacer(minLength: 0)
            Button("Done", action: onClose)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func intentBadge(for intent: String) -> some View {
        let color = badgeColor(for: intent)
        return Text(intent.lowercased())
            .font(DesignSystem.sans(10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(color.opacity(0.12))
            )
            .overlay(
                Capsule().stroke(color.opacity(0.4), lineWidth: 0.5)
            )
    }

    private func badgeColor(for intent: String) -> Color {
        switch intent.lowercased() {
        case "create", "mkdir":  return DesignSystem.accent
        case "edit", "append":   return .blue
        case "delete":           return .red
        case "move":             return .orange
        default:                 return DesignSystem.muted
        }
    }

    /// Cap the displayed path at 90 chars. The `List` row enforces a
    /// `.lineLimit(1)` with head truncation already, but capping the source
    /// string keeps the auto-layout pass quick when many rows are visible.
    private func displayPath(_ path: String) -> String {
        let cap = 90
        guard path.count > cap else { return path }
        let tail = path.suffix(cap - 1)
        return "…" + tail
    }

    // BUG FIX: hoist `DateFormatter` to a static. The sheet renders one
    // row per edited file; on a session that touched hundreds of files,
    // scrolling the list previously allocated a fresh formatter per row
    // per render.
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private func formatTimestamp(_ date: Date) -> String {
        Self.timestampFormatter.string(from: date)
    }
}
