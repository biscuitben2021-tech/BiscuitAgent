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
                Text(dump)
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
