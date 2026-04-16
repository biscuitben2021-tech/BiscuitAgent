import Foundation
import SwiftUI
import AppKit

/// SwiftUI-view → PNG rasterizer used by every `viz_*` tool. We go through
/// `ImageRenderer` (macOS 13+) so the same SwiftUI views that power the
/// Preview app can also be rendered offscreen for tool output. Rendering is
/// hopped onto the main actor because `ImageRenderer.nsImage` is `@MainActor`
/// isolated.
///
/// Why not write directly to disk here: callers (`VisualizationTool`) need
/// to pipe through `WorkspaceOrganizer.save(...)` so the file lands in the
/// right category folder and the auto-export hook fires. We only handle the
/// PNG encode step.
@MainActor
enum VisualizationRenderer {
    /// Render a SwiftUI view to PNG bytes at the requested display size. The
    /// returned Data is ready to feed to `WorkspaceOrganizer.save(...)`.
    ///
    /// `scale` of 2.0 gives retina-quality output — the resulting file is
    /// roughly 2× the requested width/height in pixels.
    static func renderToPNG<V: View>(
        _ view: V,
        size: CGSize,
        scale: CGFloat = 2.0
    ) -> Data? {
        let sized = view
            .frame(width: size.width, height: size.height)
            .background(Color.white)

        let renderer = ImageRenderer(content: sized)
        renderer.scale = scale
        renderer.isOpaque = true

        guard let nsImage = renderer.nsImage else { return nil }
        // Use NSBitmapImageRep so the output is a regular PNG rather than a
        // TIFF wrapper — same pattern VMImageApp.executeScreenshot uses.
        guard
            let tiffData = nsImage.tiffRepresentation,
            let rep = NSBitmapImageRep(data: tiffData),
            let png = rep.representation(using: .png, properties: [:])
        else {
            return nil
        }
        return png
    }

    /// Convenience — render and report the pixel dimensions together so the
    /// tool result can include a "(widthxheight PNG)" hint for the user.
    struct RenderedPNG {
        let data: Data
        let pixelWidth: Int
        let pixelHeight: Int
    }

    static func render<V: View>(
        _ view: V,
        size: CGSize,
        scale: CGFloat = 2.0
    ) -> RenderedPNG? {
        guard let data = renderToPNG(view, size: size, scale: scale) else { return nil }
        return RenderedPNG(
            data: data,
            pixelWidth: Int(size.width * scale),
            pixelHeight: Int(size.height * scale)
        )
    }
}

// MARK: - Shared palette

/// Color palette shared by every chart / diagram renderer. Swift Charts
/// picks these deterministically via `.foregroundStyle(by:)` so the first
/// series is always orange, second blue, etc.
enum VizPalette {
    /// 10-color categorical palette sourced from Tailwind's 500 line —
    /// distinguishable under normal vision AND the most common forms of
    /// color-blindness.
    static let colors: [Color] = [
        Color(hex: "#F59E0B"), // amber
        Color(hex: "#3B82F6"), // blue
        Color(hex: "#10B981"), // emerald
        Color(hex: "#EF4444"), // red
        Color(hex: "#8B5CF6"), // violet
        Color(hex: "#EC4899"), // pink
        Color(hex: "#14B8A6"), // teal
        Color(hex: "#F97316"), // orange
        Color(hex: "#6366F1"), // indigo
        Color(hex: "#84CC16")  // lime
    ]

    static func color(at index: Int) -> Color {
        colors[index % colors.count]
    }

    /// Resolve a hex string to a Color, falling back to a palette pick.
    static func resolve(hex: String?, fallbackIndex: Int) -> Color {
        if let hex, !hex.isEmpty { return Color(hex: hex) }
        return color(at: fallbackIndex)
    }

    /// Heatmap gradient — pale yellow → deep red. Matches the "warmness"
    /// metaphor people intuitively read.
    static let heatmapGradient: [Color] = [
        Color(hex: "#FFF7BC"),
        Color(hex: "#FEC44F"),
        Color(hex: "#FE9929"),
        Color(hex: "#EC7014"),
        Color(hex: "#CC4C02"),
        Color(hex: "#993404"),
        Color(hex: "#662506")
    ]
}
