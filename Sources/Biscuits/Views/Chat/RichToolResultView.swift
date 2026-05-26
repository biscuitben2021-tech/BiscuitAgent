import SwiftUI

/// Inline card rendered under a tool-role message when the tool returned a
/// workspace file path (chart PNG, generated image, exported document, etc.).
///
/// Replaces the generic `DisclosureGroup` fall-back with:
///   * a thumbnail via `FilePreviewView(source: .vmPath(path), thumbnail: true)`
///   * filename + WorkspaceKind icon
///   * size + dimensions when known (parsed from tool output text)
///   * "Open in Preview" button that posts `OpenPreviewFile` notification
///
/// The card is intentionally dependency-free — it takes a single VM path
/// string and renders itself. Detection (which tool results qualify) lives in
/// `ChatView.ChatMessageRow.toolRow`.
struct RichToolResultView: View {
    /// The absolute VM path — typically something like
    /// `/root/Workspace/Charts/sales_1723.png`.
    let path: String

    /// Extra text shown under the filename. Used for size/dimension hints
    /// the viz/export tools append to their output (e.g.
    /// `"Visualization saved (1600×960 PNG, 128 KB)."`). Optional.
    var subtitle: String?

    /// Where the file was exported to, if the tool was an `export_*` call.
    /// Rendered as a second line to show both the workspace copy and the
    /// host destination.
    var exportDestination: String?

    /// Whether the tool result was an error. Flipping this tints the card
    /// red and swaps the thumbnail for an alert badge.
    var isError: Bool = false

    private var filename: String { (path as NSString).lastPathComponent }
    private var kind: WorkspaceKind { WorkspaceKind.categorize(path: path) }

    private let accentGold = DesignSystem.accent

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            thumbnail
                .frame(width: 72, height: 72)
                .background(Color.black.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
                )

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: kind.systemImage)
                        .font(.system(size: 11))
                        .foregroundColor(accentGold)
                    Text(filename)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Text(path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                if let exportDestination, !exportDestination.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 9))
                        Text(exportDestination)
                            .font(.system(size: 10, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .foregroundColor(.secondary)
                }

                Spacer(minLength: 0)

                HStack(spacing: 8) {
                    Button {
                        openInPreview()
                    } label: {
                        Label("Open in Preview", systemImage: "eye")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .foregroundColor(accentGold)

                    Button {
                        copyPath()
                    } label: {
                        Label("Copy path", systemImage: "doc.on.doc")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .foregroundColor(.secondary)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(cardBackgroundColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(cardStrokeColor, lineWidth: 1)
        )
        .contextMenu {
            Button {
                openInPreview()
            } label: {
                Label("Open in Preview", systemImage: "eye")
            }
            Button {
                copyPath()
            } label: {
                Label("Copy path", systemImage: "doc.on.doc")
            }
        }
    }

    // MARK: - Thumbnail

    @ViewBuilder
    private var thumbnail: some View {
        if isError {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 28))
                .foregroundColor(.orange)
        } else if isImageOrPDF {
            // FilePreviewView runs its load off-main and already handles
            // the VM path → host URL hop via LinuxBridge.
            //
            // BUG FIX (anti-pattern #9): only mount the heavy preview pane
            // for image/PDF kinds. Mounting it for markdown/text/etc. inside
            // a 72×72 clip still triggers full intrinsic-size layout of the
            // entire file body even when only 72×72 is visible — large agent
            // outputs would stall the chat thread. For non-image/PDF kinds,
            // render a static SF Symbol glyph instead.
            FilePreviewView(
                source: .vmPath(path),
                thumbnail: true,
                maxDimension: 160,
                showsHeader: false
            )
        } else {
            Image(systemName: kind.systemImage)
                .font(.system(size: 28))
                .foregroundColor(accentGold.opacity(0.85))
        }
    }

    /// True only for kinds where a real thumbnail render makes sense
    /// (raster-image-like kinds — image, chart PNGs, or PDFs detected via
    /// path extension). All other kinds get an SF Symbol so the chat thread
    /// doesn't pay the cost of laying out a hidden text preview.
    private var isImageOrPDF: Bool {
        switch kind {
        case .image, .chart: return true
        default:
            let ext = (path as NSString).pathExtension.lowercased()
            return ext == "pdf"
        }
    }

    // MARK: - Colors

    private var cardBackgroundColor: Color {
        isError
            ? Color.red.opacity(0.06)
            : accentGold.opacity(0.06)
    }

    private var cardStrokeColor: Color {
        isError
            ? Color.red.opacity(0.25)
            : accentGold.opacity(0.2)
    }

    // MARK: - Actions

    /// Post a notification that `ContentView` listens for to open the
    /// workspace sheet. The notification's `object` carries the path so a
    /// future Preview app revision can auto-select the file.
    private func openInPreview() {
        NotificationCenter.default.post(
            name: .init("OpenPreviewFile"),
            object: path
        )
    }

    private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
}
