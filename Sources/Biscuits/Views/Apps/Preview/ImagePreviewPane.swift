import SwiftUI
import AppKit

/// Renders a pre-decoded NSImage. The actual file IO and downsampling already
/// happened on a background actor (`PreviewLoader`), so this view is purely
/// presentational and never blocks the main thread on big files.
struct ImagePreviewPane: View {
    let image: NSImage
    let pixelSize: CGSize

    @State private var zoom: CGFloat = 1.0
    @State private var lastZoom: CGFloat = 1.0

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ScrollView([.horizontal, .vertical]) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .scaleEffect(zoom)
                    .padding(20)
            }
            .background(
                Color(nsColor: .underPageBackgroundColor)
                    .overlay(
                        // subtle checkerboard so transparent PNGs are obvious
                        Canvas { context, size in
                            let tile: CGFloat = 16
                            let cols = Int(ceil(size.width / tile))
                            let rows = Int(ceil(size.height / tile))
                            for r in 0..<rows {
                                for c in 0..<cols {
                                    if (r + c).isMultiple(of: 2) { continue }
                                    let rect = CGRect(x: CGFloat(c) * tile, y: CGFloat(r) * tile, width: tile, height: tile)
                                    context.fill(Path(rect), with: .color(.gray.opacity(0.06)))
                                }
                            }
                        }
                    )
            )
            .gesture(
                MagnificationGesture()
                    .onChanged { value in zoom = max(0.1, min(8.0, lastZoom * value)) }
                    .onEnded { _ in lastZoom = zoom }
            )

            // Info / zoom HUD
            HStack(spacing: 10) {
                Text("\(Int(pixelSize.width)) × \(Int(pixelSize.height))")
                Divider().frame(height: 10)
                Text("\(Int(zoom * 100))%")
                    .monospacedDigit()
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { zoom = 1.0; lastZoom = 1.0 }
                } label: {
                    Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.plain)
                .help("Reset zoom")
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(10)
        }
    }
}
