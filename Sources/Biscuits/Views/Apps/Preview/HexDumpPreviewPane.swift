import SwiftUI

/// Last-resort fallback for unknown binary files. PreviewLoader has already
/// formatted the offset/hex/ASCII dump, so this is just a scrollable text view
/// in monospace.
struct HexDumpPreviewPane: View {
    let dump: String

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "doc.text.below.ecg")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Text("Hex dump (binary file fallback)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(.controlBackgroundColor).opacity(0.5))
            Divider()

            ScrollView([.vertical, .horizontal]) {
                // BUG FIX (the project guardrails UI anti-pattern #5): `dump` comes
                // from PreviewLoader which generally caps it, but defend
                // here too — feeding an unbounded multi-MB hex dump
                // directly into `Text` would force TextKit to measure
                // the whole string and stall the preview pane.
                let cap = 262_144  // 256 KB ≈ 4096 lines of formatted hex
                let rendered: String = dump.count <= cap
                    ? dump
                    : String(dump.prefix(cap)) + "\n\n[Hex dump truncated — file is \(dump.count) chars; ask the agent to render a specific byte range for the rest.]"
                Text(rendered)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.primary.opacity(0.85))
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .background(Color(.textBackgroundColor))
        }
    }
}
