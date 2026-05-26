import SwiftUI

struct HistoryAppView: View {
    @EnvironmentObject var historyApp: VMHistoryApp

    var body: some View {
        HSplitView {
            timelineSidebar
                .frame(minWidth: 220, idealWidth: 280, maxWidth: 360)
            diffDetailView
                .frame(minWidth: 300)
        }
    }

    // MARK: - Timeline Sidebar

    private var timelineSidebar: some View {
        VStack(spacing: 0) {
            // Filter bar
            HStack(spacing: 6) {
                Picker("", selection: $historyApp.filterMode) {
                    Text("All").tag(VMHistoryApp.FilterMode.all)
                    Text("File").tag(VMHistoryApp.FilterMode.file)
                    Text("Tool").tag(VMHistoryApp.FilterMode.tool)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)

                if historyApp.filterMode != .all {
                    TextField("Filter...", text: $historyApp.filterValue)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .onSubmit { historyApp.refresh() }
                }

                Button(action: { historyApp.refresh() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .controlSize(.small)
            }
            .padding(8)
            .background(Color(.controlBackgroundColor))

            Divider()

            if historyApp.snapshots.isEmpty {
                emptyState
            } else {
                snapshotList
            }

            Divider()

            // Bottom bar
            HStack {
                Text("\(historyApp.snapshots.count) edit(s)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Spacer()
                Button("Clear All") {
                    historyApp.snapshotStore.clearAll()
                    historyApp.refresh()
                }
                .font(.caption2)
                .buttonStyle(.plain)
                .foregroundColor(.red.opacity(0.8))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color(.controlBackgroundColor))
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 36))
                .foregroundColor(.secondary.opacity(0.3))
            Text("No edit history")
                .foregroundColor(.secondary)
            Text("Edits made by the agent will appear here")
                .font(.caption)
                .foregroundColor(.secondary.opacity(0.6))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var snapshotList: some View {
        ScrollViewReader { proxy in
            List(selection: $historyApp.selectedSnapshotID) {
                let grouped = groupedByDate(historyApp.snapshots)
                ForEach(grouped, id: \.date) { group in
                    Section(header: Text(group.date).font(.caption2).foregroundColor(.secondary)) {
                        ForEach(group.snapshots) { snap in
                            SnapshotRow(snapshot: snap)
                                .tag(snap.id)
                                .id(snap.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }

    // MARK: - Diff Detail View

    private var diffDetailView: some View {
        VStack(spacing: 0) {
            if let snap = historyApp.selectedSnapshot {
                // Header
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        operationBadge(snap.operation)
                        Text(snap.filePath)
                            .font(.system(.body, design: .monospaced))
                            .lineLimit(1)
                        Spacer()
                        Text(VMHistoryApp.shortTime(snap.timestamp))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("via \(snap.toolName)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text("(\(snap.appID))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        revertButtons(snap)
                    }
                }
                .padding(10)
                .background(Color(.controlBackgroundColor))

                Divider()

                // Diff content
                ScrollView([.horizontal, .vertical]) {
                    DiffView(snapshot: snap)
                        .padding(8)
                }
                .background(Color(.textBackgroundColor))
            } else {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "arrow.left")
                        .font(.system(size: 24))
                        .foregroundColor(.secondary.opacity(0.3))
                    Text("Select an edit to view its diff")
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private func revertButtons(_ snap: EditSnapshot) -> some View {
        HStack(spacing: 6) {
            if snap.contentBefore != nil || snap.operation == "create" {
                Button("Revert to Before") {
                    Task {
                        try? await historyApp.revertFile(to: snap, useBefore: true)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if snap.contentAfter != nil && snap.operation == "revert" {
                Button("Restore After") {
                    Task {
                        try? await historyApp.revertFile(to: snap, useBefore: false)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Helpers

    private func operationBadge(_ op: String) -> some View {
        Text(op.uppercased())
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(colorForOperation(op).opacity(0.2))
            .foregroundColor(colorForOperation(op))
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func colorForOperation(_ op: String) -> Color {
        switch op {
        case "create": return .green
        case "write", "edit", "insert", "append": return .blue
        case "delete", "delete_lines": return .red
        case "move": return .orange
        case "revert": return .purple
        default: return .secondary
        }
    }

    private struct DateGroup {
        let date: String
        let snapshots: [EditSnapshot]
    }

    private func groupedByDate(_ snapshots: [EditSnapshot]) -> [DateGroup] {
        var groups: [String: [EditSnapshot]] = [:]
        var order: [String] = []
        for snap in snapshots {
            let key = VMHistoryApp.relativeDate(snap.timestamp)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(snap)
        }
        // Use default-nil lookup instead of force-unwrap — the force-unwrap
        // crashed when the snapshot list mutated mid-iteration.
        return order.map { DateGroup(date: $0, snapshots: groups[$0] ?? []) }
    }
}

// MARK: - Snapshot Row

private struct SnapshotRow: View {
    let snapshot: EditSnapshot

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: iconForOperation(snapshot.operation))
                .foregroundColor(colorForOperation(snapshot.operation))
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                Text(snapshot.fileName)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Text(snapshot.operation)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text(snapshot.toolName)
                        .font(.caption2)
                        .foregroundColor(.secondary.opacity(0.6))
                }
            }

            Spacer()

            Text(VMHistoryApp.shortTime(snapshot.timestamp))
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func iconForOperation(_ op: String) -> String {
        switch op {
        case "create": return "plus.circle.fill"
        case "write": return "pencil.circle.fill"
        case "edit": return "pencil"
        case "insert": return "text.insert"
        case "append": return "text.append"
        case "delete", "delete_lines": return "trash.fill"
        case "move": return "arrow.right.circle.fill"
        case "revert": return "arrow.uturn.backward.circle.fill"
        default: return "circle"
        }
    }

    private func colorForOperation(_ op: String) -> Color {
        switch op {
        case "create": return .green
        case "write", "edit", "insert", "append": return .blue
        case "delete", "delete_lines": return .red
        case "move": return .orange
        case "revert": return .purple
        default: return .secondary
        }
    }
}

// MARK: - Diff View

private struct DiffView: View {
    let snapshot: EditSnapshot

    // BUG FIX (the project guardrails UI anti-pattern #5): cap diff line rendering so a
    // 100k-line diff doesn't stall the layout pipeline by mounting 100k
    // Text views inside a non-lazy VStack. LazyVStack only mounts what's
    // visible; the cap is belt-and-suspenders for runaway diffs.
    private static let maxDiffLines = 5000

    var body: some View {
        let lines = diffLines()
        // BUG FIX: switched VStack -> LazyVStack — even with a cap, mounting
        // thousands of Text views eagerly measures every row on every
        // re-render of the parent.
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line.text)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(line.color)
                    .background(line.bgColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private struct DiffLine {
        let text: String
        let color: Color
        let bgColor: Color
    }

    private func diffLines() -> [DiffLine] {
        if snapshot.contentBefore == nil && snapshot.contentAfter == nil {
            return [DiffLine(text: "(no content captured)", color: .secondary, bgColor: .clear)]
        }

        let diff = snapshot.unifiedDiff()
        let allLines = diff.components(separatedBy: "\n")
        let truncated = allLines.count > Self.maxDiffLines
        let rendered = truncated ? Array(allLines.prefix(Self.maxDiffLines)) : allLines
        var out: [DiffLine] = rendered.map { line in
            if line.hasPrefix("+++") || line.hasPrefix("---") {
                return DiffLine(text: line, color: .secondary, bgColor: .clear)
            } else if line.hasPrefix("@@") {
                return DiffLine(text: line, color: .cyan, bgColor: Color.cyan.opacity(0.05))
            } else if line.hasPrefix("+") {
                return DiffLine(text: line, color: Color.green, bgColor: Color.green.opacity(0.08))
            } else if line.hasPrefix("-") {
                return DiffLine(text: line, color: Color.red, bgColor: Color.red.opacity(0.08))
            } else {
                return DiffLine(text: line, color: .primary.opacity(0.7), bgColor: .clear)
            }
        }
        if truncated {
            out.append(DiffLine(
                text: "[Diff truncated at \(Self.maxDiffLines) of \(allLines.count) lines]",
                color: .orange,
                bgColor: Color.orange.opacity(0.06)
            ))
        }
        return out
    }
}
