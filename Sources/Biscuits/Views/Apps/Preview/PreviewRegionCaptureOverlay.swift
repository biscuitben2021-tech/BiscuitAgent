import SwiftUI
import AppKit

// MARK: - Preview Region Capture Overlay
//
// Fullscreen-of-preview-pane overlay that lets the user marquee-select a
// region. Reports the rectangle (in the overlay's local coordinate space)
// back to the parent on release. The parent then renders the underlying
// preview to a bitmap, crops to the rect, and hands the PNG bytes to the
// side chat as a staged attachment.
//
// This is intentionally a pure SwiftUI overlay — no NSEvent monitor, no
// custom NSView. The drag gesture's translation gives us the rectangle,
// and the .onEnded callback lets the parent run the capture immediately
// while the overlay tears itself down.

struct PreviewRegionCaptureOverlay: View {
    /// Called with the captured rectangle (in points, local to the
    /// overlay's coordinate space) when the user releases the drag.
    /// A zero-area rect is filtered out by the parent.
    var onCapture: (CGRect) -> Void
    var onCancel: () -> Void

    @State private var startPoint: CGPoint?
    @State private var currentPoint: CGPoint?

    private var marqueeRect: CGRect? {
        guard let start = startPoint, let cur = currentPoint else { return nil }
        return CGRect(
            x: min(start.x, cur.x),
            y: min(start.y, cur.y),
            width: abs(start.x - cur.x),
            height: abs(start.y - cur.y)
        )
    }

    var body: some View {
        ZStack {
            // Dim layer — gives the user a clear visual signal that the
            // app is in capture mode. Everything is muted except the
            // selected rectangle.
            Color.black.opacity(0.18)
                .ignoresSafeArea()

            if let rect = marqueeRect {
                // Punch out the selection by stacking a clear frame on
                // top of the dim layer at the marquee bounds. The stroke
                // gives the user a visible "cropping" handle.
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .background(
                        Rectangle()
                            .fill(Color.white.opacity(0.06))
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                    )
                    .overlay(
                        Rectangle()
                            .strokeBorder(Color.accentColor, lineWidth: 1.5)
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                    )
                // Live size readout — small floating label above the
                // rectangle so the user can see what they're framing.
                Text("\(Int(rect.width)) × \(Int(rect.height))")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.accentColor)
                    )
                    .foregroundColor(.white)
                    .position(x: rect.midX, y: max(rect.minY - 14, 12))
            } else {
                // No drag yet — show a centered hint.
                VStack(spacing: 6) {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundColor(.white)
                    Text("Drag to capture a region")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                    Text("Press Esc to cancel")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.75))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.black.opacity(0.5))
                )
            }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .local)
                .onChanged { value in
                    if startPoint == nil { startPoint = value.startLocation }
                    currentPoint = value.location
                }
                .onEnded { value in
                    let endPoint = value.location
                    let start = startPoint ?? value.startLocation
                    let rect = CGRect(
                        x: min(start.x, endPoint.x),
                        y: min(start.y, endPoint.y),
                        width: abs(start.x - endPoint.x),
                        height: abs(start.y - endPoint.y)
                    )
                    // Reset visual state immediately so the overlay
                    // doesn't flash the marquee while the parent's
                    // capture closure runs.
                    startPoint = nil
                    currentPoint = nil
                    if rect.width >= 6 && rect.height >= 6 {
                        onCapture(rect)
                    } else {
                        // Treat a click-without-drag as a cancel.
                        onCancel()
                    }
                }
        )
        // Esc cancels the overlay without capturing.
        .onExitCommand { onCancel() }
    }
}

// MARK: - Capture utility
//
// Runs in `PreviewAppView` once the overlay reports its rectangle. We
// snapshot the *underlying* preview area (the pane below the overlay)
// using NSView.bitmapImageRepForCachingDisplay — works for the WebKit
// preview, image previews, PDFs, anything backed by an NSView.

enum PreviewRegionCapture {
    /// Snapshot `view` (typically the preview area) and crop to `rect`,
    /// returning PNG bytes. `rect` is in the view's own coordinate space
    /// (top-left origin from SwiftUI overlay → matches NSView coords on
    /// macOS for cacheDisplay's call).
    @MainActor
    static func capture(view: NSView, rect: CGRect) -> Data? {
        guard rect.width >= 1 && rect.height >= 1 else { return nil }
        // Convert SwiftUI's top-left rect to NSView's bottom-left coords.
        // bitmapImageRepForCachingDisplay uses the view's bounds rect
        // (bottom-left origin), so we flip Y here.
        let bounds = view.bounds
        let flippedRect = CGRect(
            x: rect.origin.x,
            y: bounds.height - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
        let intersected = bounds.intersection(flippedRect)
        guard !intersected.isEmpty else { return nil }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: intersected) else {
            return nil
        }
        view.cacheDisplay(in: intersected, to: rep)
        return rep.representation(using: .png, properties: [:])
    }
}

// MARK: - NSView capture probe
//
// Background view used by `PreviewAppView` to grab a stable NSView handle
// behind the SwiftUI preview pane. The probe registers itself with the
// parent on appear; the parent uses the NSView reference to call
// `bitmapImageRepForCachingDisplay` from `PreviewRegionCapture.capture`.
//
// Why a probe instead of asking SwiftUI for its host view directly:
// SwiftUI doesn't expose the NSView backing a generic View, so we plant
// a sibling .background view we control and snapshot ITS superview
// (which encloses the preview content). The superview is the NSView
// SwiftUI mounts above, and snapshotting it captures the actual rendered
// preview — including the WebKit pane, since WKWebView draws through to
// its enclosing layer.

struct PreviewCaptureProbe: NSViewRepresentable {
    @Binding var captureView: NSView?

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        DispatchQueue.main.async {
            // BUG FIX: comment used to claim "walk up two levels" but the
            // code only walked one. The capture works against the direct
            // superview (SwiftUI's NSView host), which is what encloses the
            // preview content. Keep the one-level walk and align the
            // comment to it so future readers don't mistake intent for
            // implementation.
            captureView = v.superview ?? v
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // BUG FIX: the async dispatch from makeNSView fires once, BEFORE the
        // probe has finished being mounted into the window hierarchy in many
        // cases — at that point `superview` is still nil and we'd bind
        // `captureView` to the zero-size probe itself, breaking subsequent
        // captures. Re-resolve here on every layout pass; once superview
        // appears the binding latches onto it. Guarded so we don't re-fire
        // unnecessary view updates.
        DispatchQueue.main.async {
            let resolved = nsView.superview ?? nsView
            if captureView !== resolved {
                captureView = resolved
            }
        }
    }
}
