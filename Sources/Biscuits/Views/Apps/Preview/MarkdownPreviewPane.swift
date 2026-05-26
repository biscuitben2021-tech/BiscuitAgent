import SwiftUI

/// Renders Markdown using the Foundation `AttributedString(markdown:)` parser
/// that PreviewLoader already produced. Falls back to the raw text if parsing
/// failed (the loader hands us both).
struct MarkdownPreviewPane: View {
    let attributed: AttributedString
    let raw: String

    /// Default to the raw/plain view for large documents. The attributed
    /// markdown renderer (`Text(AttributedString)` inside a ScrollView) hits
    /// layout limits on large documents and can blank the window. The user
    /// can still toggle to rendered view — it's just not the default for
    /// big files.
    @State private var showingRaw: Bool

    /// Above this character count, Text(AttributedString) becomes unreliable
    /// in SwiftUI on macOS — render as plain text by default.
    private static let largeDocumentThreshold = 40_000

    init(attributed: AttributedString, raw: String) {
        self.attributed = attributed
        self.raw = raw
        self._showingRaw = State(initialValue: raw.count > Self.largeDocumentThreshold)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView {
                Group {
                    if showingRaw {
                        // BUG FIX (the project guardrails UI anti-pattern #5): cap the
                        // raw view too. The "default to raw above 40K"
                        // logic above guarantees we land here on big
                        // files; without a cap, a 5 MB agent-authored
                        // markdown dump still stalls TextKit when the
                        // user explicitly toggles to Raw.
                        let cap = 262_144  // 256 KB
                        let rendered: String = raw.count <= cap
                            ? raw
                            : String(raw.prefix(cap)) + "\n\n[Document truncated — \(raw.count) chars total. Ask the agent for a specific section for the rest.]"
                        Text(rendered)
                            .font(.system(.body, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    } else {
                        // BUG FIX (the project guardrails UI anti-pattern #5): the "Raw"
                        // branch is capped above, but if the user explicitly
                        // toggles to "Rendered" on a large document the
                        // AttributedString render is uncapped. The renderer
                        // already defaults to Raw above `largeDocumentThreshold`,
                        // but a user with a 40-50K markdown file might toggle
                        // into Rendered to see the formatting — that's a legit
                        // case to support. For documents larger than 80 KB we
                        // hard-cap the rendered attributed substring so
                        // `Text(AttributedString)` doesn't stall TextKit.
                        let renderedAttributedCap = 80_000
                        let renderedAttributed: AttributedString = {
                            if attributed.unicodeScalars.count <= renderedAttributedCap {
                                return attributed
                            }
                            let endIndex = attributed.unicodeScalars.index(
                                attributed.startIndex,
                                offsetBy: renderedAttributedCap,
                                limitedBy: attributed.endIndex
                            ) ?? attributed.endIndex
                            var truncated = AttributedString(attributed[attributed.startIndex..<endIndex])
                            truncated.append(AttributedString(
                                "\n\n[Rendered view truncated — toggle to Raw to see more, or open the file for full content.]"
                            ))
                            return truncated
                        }()
                        Text(renderedAttributed)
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
