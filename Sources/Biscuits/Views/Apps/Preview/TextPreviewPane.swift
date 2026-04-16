import SwiftUI

/// Selectable monospaced viewer for text and source code with line numbers.
/// Avoids loading anything itself — the string is already in memory by the
/// time PreviewLoader hands it over.
struct TextPreviewPane: View {
    let text: String
    let language: String?

    private var lines: [String] {
        text.components(separatedBy: "\n")
    }

    private var lineNumberWidth: CGFloat {
        let digits = max(2, String(lines.count).count)
        return CGFloat(digits) * 9 + 12
    }

    var body: some View {
        VStack(spacing: 0) {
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
                    // Gutter
                    VStack(alignment: .trailing, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { idx, _ in
                            Text("\(idx + 1)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary.opacity(0.55))
                                .frame(width: lineNumberWidth, alignment: .trailing)
                                .padding(.trailing, 8)
                        }
                    }
                    .padding(.vertical, 10)
                    .background(Color.secondary.opacity(0.04))

                    // Code
                    VStack(alignment: .leading, spacing: 0) {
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
