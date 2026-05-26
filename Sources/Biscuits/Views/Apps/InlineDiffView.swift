import SwiftUI

// MARK: - Inline Diff View
//
// Cursor/Windsurf-style inline diff viewer with per-hunk accept/reject.
// Parses unified diff format and renders each hunk as a collapsible card
// with highlighted additions (green) and deletions (red). The user can
// accept or reject individual hunks, and the view reports the final set
// of accepted hunks back to the caller.

/// One line in a unified diff.
struct DiffLine: Identifiable, Equatable {
    let id = UUID()
    let kind: Kind
    let text: String
    let lineNumber: Int?  // nil for context/header lines

    enum Kind: Equatable {
        case header
        case context
        case addition
        case deletion
        case hunkHeader
    }
}

/// A hunk: a contiguous block of changes within a diff.
struct DiffHunk: Identifiable, Equatable, Hashable {
    let id = UUID()
    let header: String            // e.g. "@@ -10,5 +10,7 @@ func foo()"
    let lines: [DiffLine]
    let startLineOld: Int
    let startLineNew: Int

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// The full parsed diff for one file.
struct FileDiff: Identifiable, Equatable {
    let id = UUID()
    let oldPath: String
    let newPath: String
    let hunks: [DiffHunk]

    var fileName: String {
        URL(fileURLWithPath: newPath.isEmpty ? oldPath : newPath).lastPathComponent
    }

    var isNewFile: Bool { oldPath == "/dev/null" }
    var isDeleted: Bool { newPath == "/dev/null" }
}

// MARK: - Diff Parser

enum DiffParser {
    /// Parse a unified diff string into structured `FileDiff` objects.
    static func parse(_ diffText: String) -> [FileDiff] {
        let lines = diffText.components(separatedBy: "\n")
        var files: [FileDiff] = []
        var currentOldPath = ""
        var currentNewPath = ""
        var currentHunks: [DiffHunk] = []
        var currentHunkLines: [DiffLine] = []
        var currentHunkHeader = ""
        var startOld = 0
        var startNew = 0
        var lineOld = 0
        var lineNew = 0
        var inFile = false

        func flushHunk() {
            if !currentHunkLines.isEmpty {
                currentHunks.append(DiffHunk(
                    header: currentHunkHeader,
                    lines: currentHunkLines,
                    startLineOld: startOld,
                    startLineNew: startNew
                ))
                currentHunkLines = []
            }
        }

        func flushFile() {
            flushHunk()
            if inFile {
                files.append(FileDiff(
                    oldPath: currentOldPath,
                    newPath: currentNewPath,
                    hunks: currentHunks
                ))
                currentHunks = []
                inFile = false
            }
        }

        for line in lines {
            if line.hasPrefix("diff --git ") {
                flushFile()
                inFile = true
                // Extract paths from "diff --git a/foo b/bar"
                let parts = line.split(separator: " ", maxSplits: 3)
                if parts.count >= 4 {
                    currentOldPath = String(parts[2]).hasPrefix("a/") ? String(String(parts[2]).dropFirst(2)) : String(parts[2])
                    currentNewPath = String(parts[3]).hasPrefix("b/") ? String(String(parts[3]).dropFirst(2)) : String(parts[3])
                }
            } else if line.hasPrefix("--- ") {
                let path = String(line.dropFirst(4))
                currentOldPath = path.hasPrefix("a/") ? String(path.dropFirst(2)) : path
            } else if line.hasPrefix("+++ ") {
                let path = String(line.dropFirst(4))
                currentNewPath = path.hasPrefix("b/") ? String(path.dropFirst(2)) : path
            } else if line.hasPrefix("@@") {
                flushHunk()
                currentHunkHeader = line
                // Parse "@@ -old_start,old_count +new_start,new_count @@"
                let scanner = line.dropFirst(3) // drop "@@ "
                if let dashIdx = scanner.firstIndex(of: "-"),
                   let spaceAfterOld = scanner[scanner.index(after: dashIdx)...].firstIndex(of: " "),
                   let plusIdx = scanner[spaceAfterOld...].firstIndex(of: "+") {
                    let oldRange = scanner[scanner.index(after: dashIdx)..<spaceAfterOld]
                    let newRangeStart = scanner.index(after: plusIdx)
                    let newRangeEnd = scanner[newRangeStart...].firstIndex(of: " ") ?? scanner.endIndex
                    let newRange = scanner[newRangeStart..<newRangeEnd]

                    startOld = Int(oldRange.split(separator: ",").first ?? "1") ?? 1
                    startNew = Int(newRange.split(separator: ",").first ?? "1") ?? 1
                    lineOld = startOld
                    lineNew = startNew
                }
                currentHunkLines.append(DiffLine(kind: .hunkHeader, text: line, lineNumber: nil))
            } else if line.hasPrefix("+") && inFile {
                currentHunkLines.append(DiffLine(kind: .addition, text: String(line.dropFirst()), lineNumber: lineNew))
                lineNew += 1
            } else if line.hasPrefix("-") && inFile {
                currentHunkLines.append(DiffLine(kind: .deletion, text: String(line.dropFirst()), lineNumber: lineOld))
                lineOld += 1
            } else if line.hasPrefix(" ") && inFile {
                currentHunkLines.append(DiffLine(kind: .context, text: String(line.dropFirst()), lineNumber: lineNew))
                lineOld += 1
                lineNew += 1
            }
        }
        flushFile()
        return files
    }
}

// MARK: - Hunk Decision

enum HunkDecision {
    case pending
    case accepted
    case rejected
}

// MARK: - InlineDiffView

/// Renders a unified diff with per-hunk accept/reject controls.
/// Used by the IDE's `ide_diff` tool output and the code review workflow.
struct InlineDiffView: View {
    let fileDiffs: [FileDiff]
    /// Called when the user finalizes their decisions.
    var onComplete: (([DiffHunk: HunkDecision]) -> Void)?

    @State private var decisions: [UUID: HunkDecision] = [:]
    @State private var expandedFiles: Set<UUID> = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(fileDiffs) { file in
                    fileSection(file)
                }

                if !fileDiffs.isEmpty {
                    HStack {
                        Button("Accept All") { acceptAll() }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                        Button("Reject All") { rejectAll() }
                            .buttonStyle(.bordered)
                        Spacer()
                        Button("Apply Decisions") { applyDecisions() }
                            .buttonStyle(.borderedProminent)
                            .disabled(hasPendingDecisions)
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                }
            }
            .padding()
        }
    }

    @ViewBuilder
    private func fileSection(_ file: FileDiff) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // File header
            HStack {
                Button(action: { toggleFile(file.id) }) {
                    Image(systemName: expandedFiles.contains(file.id) ? "chevron.down" : "chevron.right")
                        .frame(width: 16)
                }
                .buttonStyle(.plain)

                fileStatusBadge(file)

                Text(file.fileName)
                    .font(.system(.body, design: .monospaced))
                    .fontWeight(.semibold)

                Text(file.newPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Text(hunkSummary(file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.08))
            .cornerRadius(6)

            if expandedFiles.contains(file.id) {
                ForEach(file.hunks) { hunk in
                    hunkView(hunk)
                }
            }
        }
    }

    @ViewBuilder
    private func fileStatusBadge(_ file: FileDiff) -> some View {
        if file.isNewFile {
            Text("NEW")
                .font(.caption2)
                .fontWeight(.bold)
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.green)
                .cornerRadius(4)
        } else if file.isDeleted {
            Text("DEL")
                .font(.caption2)
                .fontWeight(.bold)
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.red)
                .cornerRadius(4)
        } else {
            Text("MOD")
                .font(.caption2)
                .fontWeight(.bold)
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.orange)
                .cornerRadius(4)
        }
    }

    // BUG FIX (the project guardrails UI anti-pattern #5): per-hunk line cap. A pathological
    // hunk with tens of thousands of lines would mount that many `Text` views
    // eagerly in the parent `VStack` and stall the layout pipeline. 2000 lines
    // is well above any realistic code review hunk; anything beyond gets a
    // "truncated" marker. The accept/reject decision still applies to the
    // whole hunk.
    private static let maxLinesPerHunk = 2000

    @ViewBuilder
    private func hunkView(_ hunk: DiffHunk) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Hunk header with accept/reject buttons
            HStack {
                Text(hunk.header)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()

                let decision = decisions[hunk.id] ?? .pending
                hunkDecisionButtons(hunkID: hunk.id, decision: decision)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.blue.opacity(0.08))

            // BUG FIX (the project guardrails UI anti-pattern #5 + general perf): the diff
            // line ForEach was inside a plain VStack which eagerly mounts and
            // measures every row even though `maxLinesPerHunk` caps at 2000.
            // 2000 monospaced Text views per hunk × many hunks blows out
            // layout. Switch to LazyVStack so only the visible rows are laid
            // out. The cap stays as belt-and-suspenders.
            let cappedLines = hunk.lines.count <= Self.maxLinesPerHunk
                ? hunk.lines
                : Array(hunk.lines.prefix(Self.maxLinesPerHunk))
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(cappedLines) { line in
                    diffLineView(line)
                }
            }
            if hunk.lines.count > Self.maxLinesPerHunk {
                Text("[Hunk truncated — showing \(Self.maxLinesPerHunk) of \(hunk.lines.count) lines]")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08))
            }
        }
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(hunkBorderColor(hunk.id), lineWidth: 1)
        )
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private func hunkDecisionButtons(hunkID: UUID, decision: HunkDecision) -> some View {
        HStack(spacing: 8) {
            Button(action: { decisions[hunkID] = .accepted }) {
                Image(systemName: decision == .accepted ? "checkmark.circle.fill" : "checkmark.circle")
                    .foregroundStyle(decision == .accepted ? .green : .secondary)
            }
            .buttonStyle(.plain)
            .help("Accept this change")

            Button(action: { decisions[hunkID] = .rejected }) {
                Image(systemName: decision == .rejected ? "xmark.circle.fill" : "xmark.circle")
                    .foregroundStyle(decision == .rejected ? .red : .secondary)
            }
            .buttonStyle(.plain)
            .help("Reject this change")
        }
    }

    @ViewBuilder
    private func diffLineView(_ line: DiffLine) -> some View {
        HStack(spacing: 0) {
            // Line number gutter
            if let num = line.lineNumber {
                Text(String(format: "%4d", num))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .trailing)
            } else {
                Spacer().frame(width: 40)
            }

            // Prefix character
            Text(linePrefix(line.kind))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(lineColor(line.kind))
                .frame(width: 16)

            // Content
            Text(line.text)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 1)
        .background(lineBackground(line.kind))
    }

    // MARK: - Helpers

    private func toggleFile(_ fileID: UUID) {
        if expandedFiles.contains(fileID) {
            expandedFiles.remove(fileID)
        } else {
            expandedFiles.insert(fileID)
        }
    }

    private func hunkSummary(_ file: FileDiff) -> String {
        var adds = 0, dels = 0
        for hunk in file.hunks {
            for line in hunk.lines {
                if line.kind == .addition { adds += 1 }
                if line.kind == .deletion { dels += 1 }
            }
        }
        return "+\(adds) -\(dels)"
    }

    private func linePrefix(_ kind: DiffLine.Kind) -> String {
        switch kind {
        case .addition: return "+"
        case .deletion: return "-"
        case .context:  return " "
        default:        return " "
        }
    }

    private func lineColor(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .addition: return .green
        case .deletion: return .red
        default:        return .secondary
        }
    }

    private func lineBackground(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .addition: return Color.green.opacity(0.08)
        case .deletion: return Color.red.opacity(0.08)
        default:        return .clear
        }
    }

    private func hunkBorderColor(_ hunkID: UUID) -> Color {
        switch decisions[hunkID] ?? .pending {
        case .accepted: return .green
        case .rejected: return .red
        case .pending:  return Color.secondary.opacity(0.3)
        }
    }

    private var hasPendingDecisions: Bool {
        let allHunkIDs = fileDiffs.flatMap(\.hunks).map(\.id)
        return allHunkIDs.contains { decisions[$0] == nil || decisions[$0] == .pending }
    }

    private func acceptAll() {
        for file in fileDiffs {
            for hunk in file.hunks {
                decisions[hunk.id] = .accepted
            }
        }
    }

    private func rejectAll() {
        for file in fileDiffs {
            for hunk in file.hunks {
                decisions[hunk.id] = .rejected
            }
        }
    }

    private func applyDecisions() {
        var result: [DiffHunk: HunkDecision] = [:]
        for file in fileDiffs {
            for hunk in file.hunks {
                result[hunk] = decisions[hunk.id] ?? .pending
            }
        }
        onComplete?(result)
    }
}

// MARK: - Preview

#if DEBUG
struct InlineDiffView_Previews: PreviewProvider {
    static var sampleDiff: String {
        """
        diff --git a/main.py b/main.py
        --- a/main.py
        +++ b/main.py
        @@ -1,5 +1,7 @@
         import os
         import sys
        +import logging
        +
         def main():
        -    print("hello")
        +    logging.info("hello")
             return 0
        """
    }

    static var previews: some View {
        InlineDiffView(fileDiffs: DiffParser.parse(sampleDiff))
            .frame(width: 800, height: 600)
    }
}
#endif
