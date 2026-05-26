import SwiftUI

struct ChangeControlTimelineView: View {
    @ObservedObject var viewModel: ChatViewModel
    @State private var expandedSnapshotIDs: Set<String> = []

    private let accent = DesignSystem.accent

    var body: some View {
        let stages = viewModel.changeControlStages
        if !stages.isEmpty {
            VStack(spacing: 0) {
                header(stages: stages)
                stageLine(stages)
                if let selected = selectedStage(from: stages) {
                    Divider().opacity(0.45)
                    stageDetail(selected)
                }
                if let message = viewModel.changeControlMessage {
                    Divider().opacity(0.35)
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(accent)
                        Text(message)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                }
            }
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(accent.opacity(0.55), lineWidth: 0.8)
            )
            .shadow(color: accent.opacity(0.10), radius: 10, y: 4)
        }
    }

    private func header(stages: [ChatViewModel.ChangeControlStage]) -> some View {
        let files = Set(stages.flatMap(\.fileNames)).count
        let changes = stages.reduce(0) { $0 + $1.changeCount }
        return HStack(spacing: 9) {
            ZStack {
                Circle()
                    .fill(accent.opacity(0.18))
                    .frame(width: 24, height: 24)
                Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(accent)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("Change Control")
                    .font(.system(size: 13, weight: .semibold))
                Text("\(stages.count) stage\(stages.count == 1 ? "" : "s") · \(changes) change\(changes == 1 ? "" : "s") · \(files) file\(files == 1 ? "" : "s")")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if viewModel.isRewindingChangeControl {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
            }

            Button {
                viewModel.refreshChangeControl()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .help("Refresh Change Control")
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private func stageLine(_ stages: [ChatViewModel.ChangeControlStage]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(Array(stages.enumerated()), id: \.element.id) { index, stage in
                    stageNode(stage, isLast: index == stages.count - 1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func stageNode(_ stage: ChatViewModel.ChangeControlStage, isLast: Bool) -> some View {
        let isSelected = stage.id == viewModel.selectedChangeControlStageID
        return HStack(spacing: 0) {
            Button {
                viewModel.selectChangeControlStage(stage.id)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        ZStack {
                            Circle()
                                .fill(isSelected ? accent : Color.secondary.opacity(0.18))
                                .frame(width: 22, height: 22)
                            Text("\(stage.number)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(isSelected ? Color.black.opacity(0.82) : .secondary)
                        }
                        Text("Stage \(stage.number)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                    }

                    Text(stage.title)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: 144, alignment: .leading)

                    HStack(spacing: 5) {
                        Text("\(stage.fileCount) file\(stage.fileCount == 1 ? "" : "s")")
                        Text("·")
                        Text("\(stage.changeCount) change\(stage.changeCount == 1 ? "" : "s")")
                    }
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(isSelected ? accent.opacity(0.14) : Color(nsColor: .controlBackgroundColor).opacity(0.52))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(isSelected ? accent.opacity(0.72) : Color.secondary.opacity(0.14), lineWidth: 0.7)
                )
            }
            .buttonStyle(.plain)

            if !isLast {
                Rectangle()
                    .fill(accent.opacity(0.42))
                    .frame(width: 28, height: 1)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func stageDetail(_ stage: ChatViewModel.ChangeControlStage) -> some View {
        let stats = stage.lineStats
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(stage.title)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(stage.operationSummary.isEmpty ? "changes" : stage.operationSummary)
                        Text("·")
                        Text("+\(stats.added) -\(stats.removed)")
                            .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button(role: .destructive) {
                    Task { await viewModel.rewindChangeControlStage(stage.id) }
                } label: {
                    Label("Rewind stage", systemImage: "arrow.uturn.backward.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.isRewindingChangeControl)
                .help("Rewind every change in this stage")
            }

            VStack(spacing: 5) {
                ForEach(stage.snapshots.sorted(by: { $0.sequenceNum < $1.sequenceNum })) { snapshot in
                    snapshotRow(snapshot)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func snapshotRow(_ snapshot: EditSnapshot) -> some View {
        let isExpanded = expandedSnapshotIDs.contains(snapshot.id)
        let stats = snapshot.lineStats
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon(for: snapshot.operation))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(color(for: snapshot.operation))
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 1) {
                    Text(snapshot.filePath)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 5) {
                        Text(snapshot.operation.uppercased())
                            .font(.system(size: 8, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(color(for: snapshot.operation).opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(color(for: snapshot.operation))
                        Text(snapshot.toolName)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text("+\(stats.added) -\(stats.removed)")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button(role: .destructive) {
                    Task { await viewModel.rewindChangeControlSnapshot(snapshot.id) }
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .disabled(viewModel.isRewindingChangeControl)
                .help("Rewind this change")

                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .onTapGesture { toggleSnapshot(snapshot.id) }

            if isExpanded {
                diffPreview(snapshot)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.secondary.opacity(0.12), lineWidth: 0.6)
        )
    }

    private func diffPreview(_ snapshot: EditSnapshot) -> some View {
        let lines = snapshot.unifiedDiff().components(separatedBy: "\n")
        let visible = Array(lines.prefix(72))
        // BUG FIX (the project guardrails UI anti-pattern #5): a single diff line can be
        // arbitrarily long (e.g. minified JS / one-line CSS). Cap the per-
        // line render at 2 KB so TextKit measurement doesn't stall on a
        // pathological line. The horizontal ScrollView still lets the user
        // scroll within the cap.
        let perLineCap = 2_048
        return ScrollView([.vertical, .horizontal]) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(visible.enumerated()), id: \.offset) { _, line in
                    let renderedLine = line.count <= perLineCap
                        ? line
                        : String(line.prefix(perLineCap)) + " … [line truncated — \(line.count) chars]"
                    Text(renderedLine)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(diffColor(for: line))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(diffBackground(for: line))
                }
                if lines.count > visible.count {
                    Text("...")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
        .frame(maxHeight: 150)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.72), in: RoundedRectangle(cornerRadius: 5))
    }

    private func selectedStage(from stages: [ChatViewModel.ChangeControlStage]) -> ChatViewModel.ChangeControlStage? {
        if let selectedID = viewModel.selectedChangeControlStageID,
           let selected = stages.first(where: { $0.id == selectedID }) {
            return selected
        }
        return stages.last
    }

    private func toggleSnapshot(_ id: String) {
        if expandedSnapshotIDs.contains(id) {
            expandedSnapshotIDs.remove(id)
        } else {
            expandedSnapshotIDs.insert(id)
        }
    }

    private func icon(for operation: String) -> String {
        switch operation {
        case "create": return "plus.circle.fill"
        case "write", "edit", "insert", "append": return "pencil.circle.fill"
        case "delete", "delete_lines": return "trash.fill"
        case "move": return "arrow.right.circle.fill"
        case "revert": return "arrow.uturn.backward.circle.fill"
        default: return "circle.fill"
        }
    }

    private func color(for operation: String) -> Color {
        switch operation {
        case "create": return .green
        case "write", "edit", "insert", "append": return .blue
        case "delete", "delete_lines": return .red
        case "move": return .orange
        case "revert": return .purple
        default: return .secondary
        }
    }

    private func diffColor(for line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") { return .secondary }
        if line.hasPrefix("@@") { return .cyan }
        if line.hasPrefix("+") { return .green }
        if line.hasPrefix("-") { return .red }
        return .primary.opacity(0.74)
    }

    private func diffBackground(for line: String) -> Color {
        if line.hasPrefix("@@") { return Color.cyan.opacity(0.06) }
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return Color.green.opacity(0.08) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return Color.red.opacity(0.08) }
        return .clear
    }
}
