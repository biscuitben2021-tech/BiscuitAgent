import SwiftUI

/// Renders Markdown using the Foundation `AttributedString(markdown:)` parser
/// that PreviewLoader already produced. Falls back to the raw text if parsing
/// failed (the loader hands us both).
struct MarkdownPreviewPane: View {
    let attributed: AttributedString
    let raw: String

    @State private var showingRaw = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView {
                Group {
                    if showingRaw {
                        Text(raw)
                            .font(.system(.body, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    } else {
                        Text(attributed)
                            .font(.system(size: 14))
                            .lineSpacing(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding(20)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.18)) { showingRaw.toggle() }
            } label: {
                Label(showingRaw ? "Rendered" : "Raw",
                      systemImage: showingRaw ? "doc.richtext" : "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(10)
        }
    }
}
