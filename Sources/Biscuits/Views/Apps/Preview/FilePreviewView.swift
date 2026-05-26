import SwiftUI

/// Where the file lives. The router resolves VM paths through the LinuxBridge
/// shared directory before handing off to a pane.
enum FilePreviewSource: Hashable {
    case hostURL(URL)
    case vmPath(String)

    var displayName: String {
        switch self {
        case .hostURL(let url): return url.lastPathComponent
        case .vmPath(let path): return (path as NSString).lastPathComponent
        }
    }

    var pathExtension: String {
        switch self {
        case .hostURL(let url): return url.pathExtension
        case .vmPath(let path): return (path as NSString).pathExtension
        }
    }
}

/// Universal preview router. Resolves the file URL, asks `PreviewLoader` what
/// kind of preview to show, runs the load off the main thread, then dispatches
/// to a type-specific pane. This is the only entry point used by both the
/// rebuilt Preview app and the Files app's inline detail pane — keeping all the
/// off-main decoding and error handling in one place.
struct FilePreviewView: View {
    let source: FilePreviewSource
    var thumbnail: Bool = false
    var maxDimension: CGFloat = 1600
    var showsHeader: Bool = true

    @EnvironmentObject var vmState: VMState

    @State private var resolvedURL: URL?
    @State private var payload: PreviewPayload?
    @State private var loadError: String?
    @State private var isLoading: Bool = false
    /// Watches the resolved host URL so the pane auto-reloads whenever the
    /// agent (or anything else) edits the file under it. Re-pointed when the
    /// user picks a different file via `.task(id: source)`. Skipped for
    /// thumbnail mode — those mount inside chat cards, never need to track
    /// live edits, and the watcher would be wasted file descriptors.
    @State private var fileWatcher: PreviewFileWatcher?
    /// Bumped on every watcher fire to drive a re-mount of the active pane
    /// where re-mount is the cheapest way to refresh (e.g. WebKit's
    /// idempotent-load short-circuits an updateNSView reload). Used as the
    /// `.id(...)` modifier value on the pane.
    @State private var refreshTicket: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            if showsHeader {
                header
                Divider()
            }

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // `.task(id:)` cancels and restarts when `source` changes, so an
        // in-flight load cannot race with a new one — fixes flicker and
        // potential @State writes into a replaced view identity.
        .task(id: source) {
            await reload()
        }
        // Tear down the watcher when the pane goes away (window closed or
        // selection cleared). The watcher closes its FDs in its cancel
        // handler so this is just releasing the strong reference.
        .onDisappear {
            fileWatcher?.stop()
            fileWatcher = nil
        }
    }

    /// Build (or reuse) the watcher, point it at `url`, and have its
    /// callback bump `refreshTicket` so the active pane re-renders. The
    /// `.task(id: source)` block above is what re-runs `reload()` on a
    /// change — but for the WebKit pane and image / PDF panes we want a
    /// cheap re-mount via `.id(refreshTicket)` rather than a full reload
    /// round-trip. Both happen: `reload()` re-decodes payloads (cached
    /// images / re-rendered markdown / fresh hex dumps), and the
    /// `.id(...)` bump ensures the WKWebView fires `loadFileURL` again.
    private func installFileWatcher(for url: URL) {
        let watcher = fileWatcher ?? PreviewFileWatcher()
        watcher.onChange = {
            // BUG FIX: PreviewFileWatcher may fire its onChange on a
            // background DispatchSource queue. Writing to SwiftUI @State
            // (refreshTicket) and triggering a re-render off the MainActor
            // crashes under strict concurrency and produces "modifying
            // state during view update" warnings otherwise. Hop to the
            // MainActor explicitly.
            Task { @MainActor in
                // Bump the ticket so any pane keyed on `.id(refreshTicket)`
                // re-mounts. Then re-run `reload()` for panes whose state
                // actually depends on decoded payload (markdown, text, image
                // bytes, hex dump).
                refreshTicket &+= 1
                await reload()
            }
        }
        watcher.start(url: url)
        fileWatcher = watcher
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: headerIcon)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Text(source.displayName)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if isLoading {
                ProgressView().scaleEffect(0.5)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.controlBackgroundColor))
    }

    private var headerIcon: String {
        guard let payload else { return "doc" }
        switch payload {
        case .image: return "photo"
        case .pdf: return "doc.richtext"
        case .markdown: return "text.alignleft"
        case .text: return "chevron.left.forwardslash.chevron.right"
        case .video: return "play.rectangle"
        case .audio: return "music.note"
        case .model3D: return "cube"
        case .archive: return "archivebox"
        case .hexDump: return "doc.text.below.ecg"
        case .website: return "globe"
        case .error: return "exclamationmark.triangle"
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let loadError {
            errorState(loadError)
        } else if let payload {
            // Thumbnail mode (e.g. RichToolResultView's 72×72 card in chat)
            // must NOT mount the heavy panes. MarkdownPreviewPane and
            // TextPreviewPane lay out every character / every line in the
            // document internally; clipping them to a 72×72 frame does not
            // stop that layout pass — SwiftUI still runs it and on a large
            // agent-created file the pipeline stalls and the host window
            // renders as blank white. For thumbnails we only render true
            // thumbnail-native payloads (image, PDF first-page). Everything
            // else falls back to a single static SF Symbol matching the
            // file kind — the enclosing card already shows the filename +
            // workspace category, so no content is lost.
            if thumbnail {
                switch payload {
                case .image(let img, let pixelSize):
                    ImagePreviewPane(image: img, pixelSize: pixelSize)
                case .pdf(let url):
                    PDFPreviewPane(url: url)
                case .markdown:
                    thumbnailGlyph("text.alignleft")
                case .text:
                    thumbnailGlyph("chevron.left.forwardslash.chevron.right")
                case .video:
                    thumbnailGlyph("play.rectangle")
                case .audio:
                    thumbnailGlyph("music.note")
                case .model3D:
                    thumbnailGlyph("cube")
                case .archive:
                    thumbnailGlyph("archivebox")
                case .hexDump:
                    thumbnailGlyph("doc.text.below.ecg")
                case .website:
                    // WKWebView mounted inside a 72×72 thumbnail clip would
                    // still lay out the entire page — same anti-pattern as
                    // MarkdownPreviewPane (the project guardrails UI #9). Use a glyph.
                    thumbnailGlyph("globe")
                case .error(let msg):
                    errorState(msg)
                }
            } else {
                switch payload {
                case .image(let img, let pixelSize):
                    ImagePreviewPane(image: img, pixelSize: pixelSize)
                        .id(refreshTicket)
                case .pdf(let url):
                    PDFPreviewPane(url: url)
                        .id(refreshTicket)
                case .markdown(let attr, let raw):
                    MarkdownPreviewPane(attributed: attr, raw: raw)
                case .text(let s, let lang):
                    TextPreviewPane(text: s, language: lang)
                case .video(let url):
                    VideoPreviewPane(url: url)
                        .id(refreshTicket)
                case .audio(let url):
                    AudioPreviewPane(url: url)
                        .id(refreshTicket)
                case .model3D(let url):
                    Model3DPreviewPane(url: url)
                        .id(refreshTicket)
                case .archive(let name, let size):
                    ArchivePreviewPane(name: name, size: size)
                case .hexDump(let dump):
                    HexDumpPreviewPane(dump: dump)
                case .website(let url):
                    // WebKit's `loadFileURL` short-circuits when the URL
                    // hasn't changed, so we hand it a refresh ticket and
                    // it forces a reload whenever the agent edits the
                    // HTML or any sibling CSS/JS.
                    WebsitePreviewPane(url: url, refreshTicket: refreshTicket)
                case .error(let msg):
                    errorState(msg)
                }
            }
        } else {
            loadingState
        }
    }

    /// Static glyph used as a thumbnail for non-image/PDF kinds. Rendered
    /// inside whatever clip the caller provides (typically 72×72) — using
    /// a single SF Symbol avoids the heavy pane layouts that were causing
    /// the host window to blank out after large-file agent writes.
    private func thumbnailGlyph(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 26))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var loadingState: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text("Loading preview…")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 28))
                .foregroundColor(.orange.opacity(0.8))
            Text(message)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Loading

    private func reload() async {
        payload = nil
        loadError = nil
        isLoading = true
        defer { isLoading = false }

        // 1) Resolve to a host URL
        let url: URL
        switch source {
        case .hostURL(let u):
            url = u
        case .vmPath(let path):
            guard let bridge = vmState.linuxBridge else {
                loadError = "VM not running"
                return
            }
            do {
                url = try await bridge.downloadFile(from: path)
            } catch {
                loadError = "Could not read \(path): \(error.localizedDescription)"
                return
            }
        }

        // Cooperative cancellation — bail before touching state if the
        // user already clicked a different file mid-download.
        if Task.isCancelled { return }
        resolvedURL = url
        // Install / re-point the live-reload watcher. Thumbnail mode skips
        // this — those previews live inside chat cards and never need to
        // track edits.
        if !thumbnail {
            installFileWatcher(for: url)
        }

        // 2) Detect kind & load (off the main thread)
        let kind = PreviewLoader.shared.kind(forExtension: url.pathExtension)
        let loaded = await PreviewLoader.shared.load(
            url: url,
            kind: kind,
            thumbnail: thumbnail,
            maxDimension: maxDimension
        )
        if Task.isCancelled { return }

        // If loader returned an error payload, hoist it into loadError so
        // the error state takes over instead of trying to render an .error
        // case deep inside the content switch.
        if case .error(let message) = loaded {
            loadError = message
            return
        }
        payload = loaded
    }
}

// MARK: - Empty placeholder

struct FilePreviewPlaceholder: View {
    var systemImage: String = "doc.text.magnifyingglass"
    var title: String = "Select a file to preview"

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 38))
                .foregroundColor(.secondary.opacity(0.45))
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
