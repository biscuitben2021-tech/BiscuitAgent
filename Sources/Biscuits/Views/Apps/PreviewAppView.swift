import SwiftUI

/// The dedicated **Preview** app — replaces the previous mapping that pointed
/// the "preview" workspace cell at `ImageAppView()` (which was the Image
/// gallery, not a preview surface).
///
/// Layout: HSplitView with the workspace file tree on the left and the
/// universal `FilePreviewView` on the right. A toolbar above the preview
/// gives the user "Open in new window" (detaches into a standalone macOS
/// window via `PreviewWindowManager`) and "Reveal in Finder" affordances.
///
/// The pane handles every payload that `PreviewLoader` knows about:
/// images / PDF / markdown / text+code / video / audio / 3D models / docx /
/// rtf / xlsx / pptx / archive / hex dump / **HTML and SVG** (new). That
/// covers the user's "websites code, videos, documents like docx, txt, md,
/// 3d models, voice recordings" requirement in a single surface.
struct PreviewAppView: View {
    @EnvironmentObject var vmState: VMState
    @EnvironmentObject var chatVM: ChatViewModel
    @EnvironmentObject var settingsStore: BiscuitsSettingsStore

    @State private var selectedPath: String?
    /// Toggles the right-side chat panel that mirrors the active
    /// conversation. On by default — the user explicitly asked for the
    /// "Cursor-style preview + chat" layout.
    @State private var showSideChat: Bool = true
    /// Region-capture overlay state. When true, the preview area dims
    /// and the user can drag a rectangle; on release we snapshot the
    /// underlying preview view, write the PNG to the workspace, and
    /// hand the bytes to the side chat as a staged attachment.
    @State private var capturing: Bool = false
    /// NSView reference under the SwiftUI preview pane — populated by
    /// `PreviewCaptureProbe` on first layout. Used to bitmap-cache the
    /// rendered preview when the overlay reports its rectangle.
    @State private var captureBackingView: NSView?
    /// Pending PNG bytes from a fresh region capture, handed to the
    /// side chat through its `incomingScreenshot` prop. Cleared as soon
    /// as the side chat consumes them via `onConsumedScreenshot`.
    @State private var pendingScreenshotBytes: Data?

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 200, idealWidth: 240, maxWidth: 320)

            previewColumn
                .frame(minWidth: 320)

            if showSideChat {
                PreviewSideChatView(
                    chatVM: chatVM,
                    vmState: vmState,
                    workspaceFilesURL: workspaceFilesURL,
                    onRequestRegionCapture: { capturing = true },
                    incomingScreenshot: pendingScreenshotBytes,
                    onConsumedScreenshot: { pendingScreenshotBytes = nil }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Resolved workspace `Files/` URL. Mirrors the lookup ChatView uses
    /// before staging attachments — without this we can't write the
    /// screenshot PNG to a path the agent's `files_read` can reach.
    private var workspaceFilesURL: URL? {
        let path = settingsStore.settings.workspaceRootPath.trimmedBiscuitsValue
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
            .appendingPathComponent("Files", isDirectory: true)
    }

    /// Center column — toolbar + preview pane + the optional region
    /// capture overlay. The capture overlay is layered ABOVE the
    /// preview content via `.overlay(...)` so the probe (which sits
    /// inside the preview content) snapshots ONLY the rendered preview,
    /// never the dim overlay or the marquee.
    private var previewColumn: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            previewContent
                .overlay {
                    if capturing {
                        PreviewRegionCaptureOverlay(
                            onCapture: { rect in
                                // Snapshot first while the probe's view
                                // is still the bottom of the stack and
                                // the overlay sits above it (the probe
                                // ignores its parent overlay because
                                // bitmapImageRepForCachingDisplay only
                                // walks the receiver's own subtree).
                                handleCapturedRegion(rect)
                                capturing = false
                            },
                            onCancel: { capturing = false }
                        )
                    }
                }
        }
    }

    @ViewBuilder
    private var previewContent: some View {
        ZStack {
            // Capture probe — invisible NSView that hands the backing
            // NSView reference back so we can bitmap-cache the preview
            // area on demand. Sits behind the actual pane so it
            // doesn't intercept clicks. Lives INSIDE this ZStack so
            // its superview is the preview-content host, not the
            // overlay-containing host above.
            PreviewCaptureProbe(captureView: $captureBackingView)
                .allowsHitTesting(false)

            if let path = selectedPath {
                FilePreviewView(source: .vmPath(path))
                    .id(path)
            } else {
                FilePreviewPlaceholder(
                    systemImage: "eye",
                    title: "Pick a file from the tree to preview it"
                )
            }
        }
    }

    /// Snapshot the preview area at `rect`, write a PNG, hand it to the
    /// side chat. Silent fail-fast: a missing capture view or zero-area
    /// rect just collapses the overlay back to the preview without an
    /// error — the user can drag again.
    private func handleCapturedRegion(_ rect: CGRect) {
        guard let view = captureBackingView else { return }
        guard let png = PreviewRegionCapture.capture(view: view, rect: rect) else { return }
        pendingScreenshotBytes = png
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("PREVIEW")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    vmState.refreshFileTree()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Refresh file list")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            ScrollView {
                if let tree = vmState.fileTree, let children = tree.children {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(children) { node in
                            PreviewFileNodeView(node: node, selectedPath: $selectedPath, depth: 0)
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "folder")
                            .font(.system(size: 18))
                            .foregroundColor(.secondary.opacity(0.5))
                        Text("Workspace is empty")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)
                }
            }
        }
        .background(Color(.controlBackgroundColor))
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            if let path = selectedPath {
                Image(systemName: "eye")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Text((path as NSString).lastPathComponent)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Image(systemName: "eye.slash")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary.opacity(0.6))
                Text("No file selected")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button {
                guard let path = selectedPath else { return }
                PreviewWindowManager.open(source: .vmPath(path), vmState: vmState)
            } label: {
                Label("Open in New Window", systemImage: "arrow.up.forward.app")
                    .font(.system(size: 11))
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderless)
            .disabled(selectedPath == nil)
            .help("Open this preview in its own window so you can keep it open while working in chat")

            Button {
                showSideChat.toggle()
            } label: {
                Label(showSideChat ? "Hide Chat" : "Show Chat",
                      systemImage: showSideChat
                        ? "sidebar.right"
                        : "bubble.left.and.bubble.right")
                    .font(.system(size: 11))
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderless)
            .help(showSideChat
                  ? "Hide the side chat panel"
                  : "Show a chat panel next to the preview so you can ask questions about what you're looking at")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.controlBackgroundColor).opacity(0.5))
    }
}


// MARK: - File node (compact tree row)

/// Sidebar row for the preview file tree. Mirrors the FilesAppView pattern
/// but lights up file types that have a real preview pane (HTML, image,
/// video, audio, etc.) with a hint icon. Directories expand inline.
private struct PreviewFileNodeView: View {
    let node: VMFileNode
    @Binding var selectedPath: String?
    let depth: Int

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                if node.isDirectory {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .frame(width: 12)
                } else {
                    Color.clear.frame(width: 12)
                }

                Image(systemName: node.isDirectory ? "folder.fill" : iconForFile(node.name))
                    .font(.caption)
                    .foregroundColor(node.isDirectory
                                     ? Color(hex: "#8B5CF6")
                                     : iconColor(node.name))

                Text(node.name)
                    .font(.system(size: 12))
                    .lineLimit(1)

                Spacer()
            }
            .padding(.leading, CGFloat(depth) * 14 + 8)
            .padding(.vertical, 3)
            .background(selectedPath == node.path ? Color.accentColor.opacity(0.15) : Color.clear)
            .contentShape(Rectangle())
            .onTapGesture {
                if node.isDirectory {
                    isExpanded.toggle()
                } else {
                    selectedPath = node.path
                }
            }

            if isExpanded, let children = node.children {
                ForEach(children) { child in
                    PreviewFileNodeView(
                        node: child,
                        selectedPath: $selectedPath,
                        depth: depth + 1
                    )
                }
            }
        }
    }

    /// Pick an SF Symbol that hints at the kind of preview the file gets.
    /// Folded into one switch instead of a hash table because the set is
    /// small and we can match groups (`htm` / `html` / `xhtml`) cheaply.
    private func iconForFile(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm", "xhtml", "svg":          return "globe"
        case "pdf":                                   return "doc.richtext"
        case "md", "markdown", "mdown":               return "text.alignleft"
        case "png", "jpg", "jpeg", "gif", "webp",
             "bmp", "tiff", "heic", "heif", "ico":   return "photo"
        case "mp4", "m4v", "mov", "mkv",
             "webm", "avi", "wmv":                    return "play.rectangle"
        case "mp3", "wav", "m4a", "aac",
             "flac", "ogg", "opus":                   return "music.note"
        case "usdz", "obj", "stl", "scn", "dae", "ply": return "cube"
        case "docx", "rtf":                           return "doc.text.fill"
        case "xlsx":                                  return "tablecells"
        case "pptx":                                  return "rectangle.on.rectangle"
        case "zip", "tar", "gz", "tgz", "bz2",
             "xz", "7z", "rar":                       return "archivebox"
        case "swift", "py", "js", "ts", "rs", "go",
             "java", "c", "h", "cpp", "rb":           return "chevron.left.forwardslash.chevron.right"
        case "json", "yaml", "yml", "toml", "xml":   return "curlybraces"
        case "txt", "log", "csv", "tsv":              return "doc.text"
        default:                                       return "doc"
        }
    }

    private func iconColor(_ name: String) -> Color {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm", "xhtml", "svg":          return Color(hex: "#22C55E")
        case "pdf":                                   return Color(hex: "#EF4444")
        case "md", "markdown":                        return Color(hex: "#3B82F6")
        case "png", "jpg", "jpeg", "gif", "webp",
             "heic", "heif":                          return Color(hex: "#F59E0B")
        case "mp4", "m4v", "mov", "mkv", "webm":     return Color(hex: "#EC4899")
        case "mp3", "wav", "m4a", "flac":            return Color(hex: "#8B5CF6")
        case "usdz", "obj", "stl":                    return Color(hex: "#06B6D4")
        default:                                      return .secondary
        }
    }
}
