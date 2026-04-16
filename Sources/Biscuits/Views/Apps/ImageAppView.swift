import SwiftUI
import AppKit

/// The "Preview" app — formerly Images. Left pane is the gallery of generated
/// images that came from `image_generate`/`image_screenshot`. Right pane is
/// the universal `FilePreviewView` so users can pick a non-image file from the
/// gallery (or any path) and still see it rendered.
///
/// Loading goes through `PreviewLoader.shared` which:
///   1. Resolves the host URL once
///   2. Decodes images via `CGImageSourceCreateThumbnailAtIndex` at the
///      requested pixel size — this is the canonical fix for the OOM crash
///      that happened when scrolling 200+ multi-megabyte photos.
struct ImageAppView: View {
    @EnvironmentObject var vmState: VMState
    @EnvironmentObject var imageApp: VMImageApp

    @State private var selectedPath: String?

    var body: some View {
        HSplitView {
            // Gallery grid
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                    ForEach(imageApp.galleryPaths, id: \.self) { path in
                        GalleryThumbnailView(
                            imageApp: imageApp,
                            path: path,
                            isSelected: selectedPath == path
                        )
                        .onTapGesture { selectedPath = path }
                    }
                }
                .padding(12)
            }
            .frame(minWidth: 220)

            // Detail pane — universal preview
            Group {
                if let path = selectedPath {
                    FilePreviewView(source: .vmPath(path))
                        .id(path)
                } else {
                    FilePreviewPlaceholder(
                        systemImage: "eye",
                        title: "Select a file to preview"
                    )
                }
            }
            .frame(minWidth: 280)
        }
        .onAppear { imageApp.refreshGallery() }
    }
}

// MARK: - Gallery thumbnail (off-main-thread, downsampled)

private struct GalleryThumbnailView: View {
    let imageApp: VMImageApp
    let path: String
    let isSelected: Bool

    @State private var nsImage: NSImage?
    @State private var failed: Bool = false

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.08))

                if let nsImage {
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 124, height: 90)
                        .clipped()
                        .cornerRadius(8)
                } else if failed {
                    Image(systemName: "doc")
                        .font(.system(size: 22))
                        .foregroundColor(.secondary.opacity(0.5))
                } else {
                    ProgressView().scaleEffect(0.55)
                }
            }
            .frame(width: 124, height: 90)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
            )

            Text((path as NSString).lastPathComponent)
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 124)
        }
        .padding(4)
        .background(isSelected ? Color.accentColor.opacity(0.08) : Color.clear)
        .cornerRadius(10)
        .task(id: path) {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        nsImage = nil
        failed = false
        guard let url = await imageApp.hostURL(for: path) else {
            failed = true
            return
        }

        // Route through PreviewLoader so we get the same downsampled
        // thumbnail decode the rest of the app uses — never the full pixel
        // buffer, regardless of how big the original is.
        let kind = PreviewLoader.shared.kind(for: url)
        let payload = await PreviewLoader.shared.load(url: url, kind: kind, thumbnail: true)

        switch payload {
        case .image(let img, _):
            nsImage = img
        default:
            failed = true
        }
    }
}
