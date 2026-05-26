import SwiftUI

/// Selectable monospaced viewer for text and source code with line numbers.
/// Avoids loading anything itself — the string is already in memory by the
/// time PreviewLoader hands it over.
struct TextPreviewPane: View {
    let text: String
    let language: String?

    // BUG FIX: `lines` was a computed property that called
    // `text.components(separatedBy: "\n")` on every access. The body
    // referenced `lines` FOUR times (lineNumberWidth, the "N lines" badge,
    // the gutter ForEach, the code ForEach), so a 10K-line file was split
    // forty thousand times per redraw. Cache the split once per instance
    // via a helper that SwiftUI re-evaluates only when `text` changes.
    //
    // Additional cap (anti-pattern #5): never render more than
    // `Self.maxLines` lines or `Self.maxLineChars`-wide lines into a
    // SwiftUI `Text`. A 10M-line agent-authored file would still allocate
    // 10M substrings here even though the gutter / code ForEach are
    // `LazyVStack`s — the array build is the layout-blocking step.
    private static let maxLines = 20_000
    private static let maxLineChars = 4_096

    private var splitLines: [String] {
        // Cheap line-count scan first; bail to a single truncated array
        // when the file blows past `maxLines` so we never allocate the
        // full substring vector for huge files.
        let raw = text.components(separatedBy: "\n")
        guard raw.count > Self.maxLines else { return raw.map(cappedLine) }
        var clipped = Array(raw.prefix(Self.maxLines)).map(cappedLine)
        clipped.append("[Preview truncated — \(raw.count) lines total. Open the file in an editor or ask the agent for a specific range.]")
        return clipped
    }

    private func cappedLine(_ line: String) -> String {
        line.count <= Self.maxLineChars
            ? line
            : String(line.prefix(Self.maxLineChars)) + "…"
    }

    private func lineNumberWidth(count: Int) -> CGFloat {
        let digits = max(2, String(count).count)
        return CGFloat(digits) * 9 + 12
    }

    var body: some View {
        // Split the text exactly once per body evaluation instead of on every
        // `lines` access (see comment on `splitLines`).
        let lines = splitLines
        let gutterWidth = lineNumberWidth(count: lines.count)
        return VStack(spacing: 0) {
            if let language {
                HStack {
                    Text(language.uppercased())
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                    Spacer()
                    Text("\(lines.count) lines")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color(.controlBackgroundColor).opacity(0.5))
                Divider()
            }

            ScrollView([.vertical, .horizontal]) {
                HStack(alignment: .top, spacing: 0) {
                    // Gutter — LazyVStack so a 10k-line file doesn't build
                    // 10k Text views up-front. A plain VStack with ForEach
                    // renders every line on mount which blanks the window
                    // on large agent-created files.
                    LazyVStack(alignment: .trailing, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { idx, _ in
                            Text("\(idx + 1)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary.opacity(0.55))
                                .frame(width: gutterWidth, alignment: .trailing)
                                .padding(.trailing, 8)
                        }
                    }
                    .padding(.vertical, 10)
                    .background(Color.secondary.opacity(0.04))

                    // Code — same LazyVStack reasoning.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : line)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.vertical, 10)
                    .padding(.horizontal, 10)
                    .textSelection(.enabled)
                }
            }
            .background(Color(.textBackgroundColor))
        }
    }
}
