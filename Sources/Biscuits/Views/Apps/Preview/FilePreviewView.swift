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
        case .error: return "exclamationmark.triangle"
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let loadError {
            errorState(loadError)
        } else if let payload {
            switch payload {
            case .image(let img, let pixelSize):
                ImagePreviewPane(image: img, pixelSize: pixelSize)
            case .pdf(let url):
                PDFPreviewPane(url: url)
            case .markdown(let attr, let raw):
                MarkdownPreviewPane(attributed: attr, raw: raw)
            case .text(let s, let lang):
                TextPreviewPane(text: s, language: lang)
            case .video(let url):
                VideoPreviewPane(url: url)
            case .audio(let url):
                AudioPreviewPane(url: url)
            case .model3D(let url):
                Model3DPreviewPane(url: url)
            case .archive(let name, let size):
                ArchivePreviewPane(name: name, size: size)
            case .hexDump(let dump):
                HexDumpPreviewPane(dump: dump)
            case .error(let msg):
                errorState(msg)
            }
        } else {
            loadingState
        }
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
