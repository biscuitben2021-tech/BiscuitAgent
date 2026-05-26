import SwiftUI
import UniformTypeIdentifiers

struct WindowChromeView: View {
    @EnvironmentObject var vmState: VMState
    let window: VMWindow
    let desktopSize: CGSize

    @State private var dragOffset: CGSize = .zero
    /// One-shot flag flipped on the first `.onChanged` of a title-bar
    /// drag. Without it, every cursor-move event re-checks
    /// `window.isActive` and re-dispatches `vmState.focusWindow` until
    /// the @Published change propagates back as a new `window` value —
    /// firing the same focus mutation 5–10 times in a fast drag and
    /// thrashing layout. Reset in `.onEnded`.
    @State private var didFocusOnDragStart: Bool = false
    /// Live resize delta. Each handle writes to a subset of these fields:
    ///   - right edge / right-corners write `dw`
    ///   - left edge / left-corners write `dx` AND `dw = -dx` so the right
    ///     edge stays put while the left edge follows the cursor
    ///   - bottom edge / bottom-corners write `dh`
    ///   - top edge / top-corners write `dy` AND `dh = -dy` so the bottom
    ///     edge stays put while the top edge follows the cursor
    /// Reset to .zero on drag end after committing the new frame.
    @State private var resizeDelta: ResizeDelta = .zero
    @State private var isHoveringClose = false
    @State private var isHoveringMinimize = false
    @State private var isHoveringMaximize = false
    @State private var isDropTargeted = false

    /// Minimum window dimensions — clamps the live resize math so the user
    /// can't drag the window into a 1×1 unusable strip.
    private static let minWidth: CGFloat = 320
    private static let minHeight: CGFloat = 220
    /// Hit-zone thickness for edge handles. Sized at the macOS standard so
    /// the cursor flips reliably without overlapping the title bar's drag
    /// gesture or the traffic-light buttons.
    private static let edgeThickness: CGFloat = 6
    private static let cornerSize: CGFloat = 14

    private var appColor: Color {
        if let desc = VMAppRegistry.descriptor(for: window.appID) {
            return Color(hex: desc.colorHex)
        }
        return .gray
    }

    private var effectiveFrame: VMWindowFrame {
        if window.state == .maximized {
            return VMWindowFrame(x: 0, y: 0, width: desktopSize.width, height: desktopSize.height - 70)
        }
        return window.frame
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Divider()
            WindowAppContentRouter(
                appID: window.appID,
                acceptsFileDrop: acceptsFileDrop,
                isDropTargeted: $isDropTargeted,
                onDrop: { providers in handleWindowDrop(providers); return true }
            )
            .equatable()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .frame(width: liveWidth, height: liveHeight)
        .background(Color(.windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            // Hairline border — slightly stronger when active so the focused
            // window reads as "lifted" even when shadows alone can't carry it
            // (e.g., against a busy wallpaper).
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    Color.black.opacity(window.isActive ? 0.16 : 0.10),
                    lineWidth: 0.5
                )
        )
        // Multi-layer shadow for depth, mirroring real macOS window stacks.
        // Active windows: a soft long shadow + a tight contact shadow.
        // Inactive windows: a single, lower-contrast shadow.
        .shadow(color: .black.opacity(window.isActive ? 0.22 : 0.10),
                radius: window.isActive ? 18 : 6,
                y: window.isActive ? 8 : 2)
        .shadow(color: .black.opacity(window.isActive ? 0.10 : 0.04),
                radius: 1.5, y: 0.5)
        .compositingGroup()
        // Base placement only — `liveCenterX/Y` is now derived from
        // `effectiveFrame` + `resizeDelta` (resize re-layouts because
        // the size changes). Drag is intentionally NOT in the position
        // because `.position` triggers a full SwiftUI layout pass on
        // every cursor move, which made the window jitter and lag the
        // pointer. Drag now lives in `.offset` below — pure render-time
        // transform on the already-composited group.
        .position(x: liveCenterX, y: liveCenterY)
        .offset(x: dragOffset.width, y: dragOffset.height)
        // Suppress any implicit animation that SwiftUI might attach to
        // `dragOffset` mid-drag (e.g., a parent setting `withAnimation`
        // during a focus update). The drag must be 1:1 with the cursor
        // — interpolation here is what feels like "shaking".
        .animation(nil, value: dragOffset)
        // Smooth maximize ⇄ restore: size and position spring between
        // states rather than snap, mirroring native macOS behaviour. Only
        // triggered when the window's discrete state changes, so live
        // resizes (driven by `resizeDelta`) still bypass animation.
        .animation(.spring(response: 0.32, dampingFraction: 0.84), value: window.state)
        // Soft focus-change transition for shadow / border layers. The
        // value gate is `window.isActive` only — drag / resize do not
        // flip it, so this animation never fires during interactions.
        .animation(.easeInOut(duration: 0.16), value: window.isActive)
        .onTapGesture { vmState.focusWindow(id: window.id) }
        .overlay {
            if window.state != .maximized {
                resizeHandles
            }
        }
    }

    // MARK: - Drag clamping
    //
    // After a drag we keep at least `minVisibleEdge` points of the
    // title bar inside the desktop bounds so the user can never lose a
    // window by dragging it offscreen. Width / height are preserved —
    // we only clamp x/y. Negative coordinates are allowed up to the
    // safety margin (so a window can hug the left or top edge).

    private static let minVisibleEdge: CGFloat = 80

    private func clampedFrame(_ frame: VMWindowFrame, desktopSize: CGSize) -> VMWindowFrame {
        // Don't clamp when the desktop hasn't laid out yet — we'd map
        // every position to (-W+margin, -H+margin) and visibly trap
        // the window in the corner.
        guard desktopSize.width > 0, desktopSize.height > 0 else { return frame }
        let minX = -frame.width + Self.minVisibleEdge
        let maxX = desktopSize.width - Self.minVisibleEdge
        let minY: CGFloat = 0
        let maxY = desktopSize.height - Self.minVisibleEdge
        var clamped = frame
        clamped.x = max(minX, min(maxX, frame.x))
        clamped.y = max(minY, min(maxY, frame.y))
        return clamped
    }

    // MARK: - Live frame

    /// Width of the window during a drag — frame width plus any active
    /// resize delta from an edge / corner handle, clamped to the minimum.
    private var liveWidth: CGFloat {
        max(Self.minWidth, effectiveFrame.width + resizeDelta.dw)
    }

    private var liveHeight: CGFloat {
        max(Self.minHeight, effectiveFrame.height + resizeDelta.dh)
    }

    /// Center X used by `.position(...)`. Includes the resize delta
    /// (because resize changes the WIDTH and therefore the layout) but
    /// NOT the drag delta — the drag delta is applied via `.offset`
    /// after `.position` so it's a pure transform that doesn't trigger
    /// a SwiftUI layout pass on every cursor frame. The half-width
    /// addition is the standard center-from-origin computation since
    /// `frame.x` is the top-left corner.
    private var liveCenterX: CGFloat {
        effectiveFrame.x + resizeDelta.dx + liveWidth / 2
    }

    private var liveCenterY: CGFloat {
        effectiveFrame.y + resizeDelta.dy + liveHeight / 2
    }

    // MARK: - Title Bar

    private var titleBar: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                trafficLight(color: .red, hovered: $isHoveringClose, symbol: "xmark") {
                    vmState.closeWindow(id: window.id)
                }
                trafficLight(color: .yellow, hovered: $isHoveringMinimize, symbol: "minus") {
                    vmState.minimizeWindow(id: window.id)
                }
                trafficLight(color: .green, hovered: $isHoveringMaximize, symbol: "arrow.up.left.and.arrow.down.right") {
                    if window.state == .maximized {
                        // BUG FIX: `vmState.focusWindow(id:)` only restores
                        // from `.minimized`; from `.maximized` it was a
                        // no-op so the green button silently did nothing.
                        // Flip state back to `.normal` directly. The
                        // window's `frame` is preserved across maximize
                        // (maximize only mutates `state`; `effectiveFrame`
                        // overrides on display), so the previous size and
                        // position come back automatically.
                        if let idx = vmState.session.openWindows.firstIndex(where: { $0.id == window.id }) {
                            vmState.session.openWindows[idx].state = .normal
                            vmState.session.openWindows[idx].isActive = true
                        }
                    } else {
                        vmState.maximizeWindow(id: window.id)
                    }
                }
            }
            .padding(.leading, 10)

            Spacer()

            HStack(spacing: 4) {
                Image(systemName: VMAppRegistry.descriptor(for: window.appID)?.systemImage ?? "app")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text(window.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.primary.opacity(0.8))
                    .lineLimit(1)
            }

            Spacer()

            // Fullscreen button (only for terminal)
            if window.appID == "terminal" {
                Button {
                    vmState.toggleTerminalFullscreen()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary.opacity(0.6))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open terminal in fullscreen")
                .padding(.trailing, 6)
            }

            // Spacer to balance the traffic lights
            Color.clear.frame(width: window.appID == "terminal" ? 36 : 60)
        }
        .frame(height: 34)
        .background(
            ZStack {
                // Inactive baseline.
                Color(.windowBackgroundColor)
                // Active tint — a soft accent wash that matches the app
                // colour, layered under a top-to-bottom highlight so the
                // bar reads as raised. Inactive titlebars keep the flat
                // baseline so the visual hierarchy still distinguishes
                // focus.
                if window.isActive {
                    appColor.opacity(0.10)
                    LinearGradient(
                        colors: [Color.white.opacity(0.08), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .blendMode(.plusLighter)
                }
            }
        )
        .overlay(alignment: .bottom) {
            // Hairline at the bottom of the title bar — gives the
            // chrome→content boundary a clean edge without forcing the
            // heavier `Divider()` weight that competes with the window's
            // own rounded clip.
            Rectangle()
                .fill(Color.black.opacity(window.isActive ? 0.10 : 0.06))
                .frame(height: 0.5)
        }
        // Make the entire 32pt strip drag-targetable. Without this the
        // gesture only fires when the user grabs the inner HStack's
        // tight content bounds — there's a sliver of empty space
        // between the traffic lights, the centered title, and the
        // trailing balance spacer that wouldn't catch the drag and
        // made the title bar feel "sticky" to grab.
        .contentShape(Rectangle())
        .gesture(
            // `minimumDistance: 0` removes the drag dead zone — the
            // window starts following the cursor on the first pixel of
            // movement instead of after a 2pt threshold. A pure click
            // (no movement) still fires `.onEnded` with a (0, 0)
            // translation, which is a no-op below, so traffic-light
            // Buttons keep working even though their hit area sits
            // inside the title-bar gesture's coverage.
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    // Maximized windows aren't draggable — title-bar
                    // drag should be a no-op (or a future "snap-to-
                    // restore" gesture). Returning early stops the
                    // window's invisible `frame` from drifting while
                    // `effectiveFrame` short-circuits to the desktop.
                    guard window.state != .maximized else { return }
                    if !didFocusOnDragStart {
                        if !window.isActive {
                            // Bring inactive windows forward as soon as
                            // the user starts dragging them — matches
                            // every other macOS app's behaviour. Gated
                            // by `didFocusOnDragStart` so subsequent
                            // cursor-move events don't re-fire the
                            // focus mutation while the @Published
                            // change is still propagating.
                            vmState.focusWindow(id: window.id)
                        }
                        didFocusOnDragStart = true
                    }
                    // Write the drag offset inside a no-animation
                    // transaction so SwiftUI cannot interpolate between
                    // cursor frames. With interpolation, fast drags
                    // showed a one-frame "shadow" of the previous
                    // position trying to catch up to the new one — the
                    // shaking the user reported.
                    var txn = Transaction()
                    txn.disablesAnimations = true
                    withTransaction(txn) {
                        dragOffset = value.translation
                    }
                }
                .onEnded { value in
                    didFocusOnDragStart = false
                    guard window.state != .maximized else {
                        dragOffset = .zero
                        return
                    }
                    // Pure click (no movement) — skip the moveWindow
                    // round-trip so the chrome's onTapGesture (focus)
                    // can fire cleanly without an interleaved frame
                    // update racing it.
                    if value.translation == .zero {
                        dragOffset = .zero
                        return
                    }
                    let proposed = VMWindowFrame(
                        x: window.frame.x + value.translation.width,
                        y: window.frame.y + value.translation.height,
                        width: window.frame.width,
                        height: window.frame.height
                    )
                    let clamped = clampedFrame(proposed,
                                               desktopSize: desktopSize)
                    vmState.moveWindow(id: window.id, to: clamped)
                    dragOffset = .zero
                }
        )
    }

    private func trafficLight(color: Color, hovered: Binding<Bool>, symbol: String, action: @escaping () -> Void) -> some View {
        // Inactive windows render desaturated grey lights, matching macOS.
        let active = window.isActive
        let fill = active ? color : Color(white: 0.55)
        return Button(action: action) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [fill, fill.opacity(0.78)],
                            center: .init(x: 0.35, y: 0.30),
                            startRadius: 0.5,
                            endRadius: 8
                        )
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(Color.black.opacity(0.18), lineWidth: 0.4)
                    )
                    .frame(width: 12, height: 12)
                    .shadow(color: .black.opacity(0.12), radius: 0.5, y: 0.3)
                if hovered.wrappedValue && active {
                    Image(systemName: symbol)
                        .font(.system(size: 7, weight: .bold))
                        .foregroundColor(.black.opacity(0.55))
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovering in hovered.wrappedValue = isHovering }
    }

    // MARK: - App Content Router

    fileprivate var acceptsFileDrop: Bool {
        ["files", "notes", "code"].contains(window.appID)
    }

    private func handleWindowDrop(_ providers: [NSItemProvider]) {
        Task { @MainActor in
            for provider in providers {
                guard let url = await loadDroppedFileURL(from: provider) else { continue }
                let fileName = url.lastPathComponent
                let ext = url.pathExtension.lowercased()

                if let bridge = vmState.linuxBridge {
                    switch window.appID {
                    case "notes":
                        if ["txt", "md", "rtf", "log", "csv"].contains(ext) {
                            // Read off the main actor — large dropped files
                            // would otherwise freeze the UI on import.
                            let text = await Task.detached(priority: .userInitiated) {
                                try? String(contentsOf: url, encoding: .utf8)
                            }.value
                            if let text {
                                try? await bridge.writeFile("/root/documents/\(fileName)", content: text)
                                vmState.postNotification(appID: "notes", title: "Opened", body: fileName)
                            }
                        }
                    case "code":
                        let text = await Task.detached(priority: .userInitiated) {
                            try? String(contentsOf: url, encoding: .utf8)
                        }.value
                        if let text {
                            try? await bridge.writeFile("/root/code/\(fileName)", content: text)
                            vmState.postNotification(appID: "code", title: "Imported", body: fileName)
                        }
                    case "files":
                        try? await bridge.uploadFile(from: url, to: "/root/uploads/\(fileName)")
                    default:
                        break
                    }
                }
            }
            vmState.refreshFileTree()
        }
    }

    private func loadDroppedFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    // MARK: - Resize Handles
    //
    // 8 hit zones layered over the window's bounding box:
    //   * 4 edges (top, bottom, left, right) — single-axis resize
    //   * 4 corners (topLeading, topTrailing, bottomLeading, bottomTrailing)
    //     — diagonal resize
    // Edge handles are slim strips that don't overlap the corner zones;
    // corner handles take precedence at the actual corner so the user
    // can grab "either dimension" cleanly.

    /// Pixel height of the title bar — kept in sync with the
    /// `.frame(height: 34)` modifier on the title bar HStack. Used here
    /// to inset the side resize strips so they don't cover the title
    /// bar (which would steal clicks from the drag gesture).
    // BUG FIX: was 32, but the title bar's actual `.frame(height: 34)` left
    // the bottom 2pt of the title bar overlapping the resize-left/right
    // strips, so dragging near the bottom edge of the title bar would resize
    // the window instead of moving it.
    private static let titleBarHeight: CGFloat = 34

    private var resizeHandles: some View {
        ZStack {
            // Bottom edge — height grows down; origin same.
            VStack {
                Spacer()
                resizeStrip(.bottom)
            }
            // Left edge — INSET below the title bar so the leftmost 6pt
            // of the title bar stays draggable. Without this inset, the
            // user grabbing near the left edge of the title bar would
            // hit the resize-left strip instead of the drag gesture.
            HStack {
                VStack(spacing: 0) {
                    Color.clear.frame(height: Self.titleBarHeight)
                        .allowsHitTesting(false)
                    resizeStrip(.left)
                }
                Spacer()
            }
            // Right edge — same inset for the same reason.
            HStack {
                Spacer()
                VStack(spacing: 0) {
                    Color.clear.frame(height: Self.titleBarHeight)
                        .allowsHitTesting(false)
                    resizeStrip(.right)
                }
            }
            // Bottom corners only. The TOP corners + top edge are
            // intentionally absent: the title bar IS the top of the
            // window and the drag gesture there moves the window. To
            // shrink height from the top, the user grabs the bottom
            // edge and drags up while moving the window via the title
            // bar — same as native macOS windows.
            VStack {
                Spacer()
                HStack {
                    resizeCorner(.bottomLeading)
                    Spacer()
                    resizeCorner(.bottomTrailing)
                }
            }
        }
        .allowsHitTesting(true)
    }

    /// Single-axis edge handle. The frame shape is determined by the
    /// edge: top/bottom strips span full width × `edgeThickness`, left/
    /// right strips span `edgeThickness` × full height.
    private func resizeStrip(_ edge: ResizeEdge) -> some View {
        let isHorizontal = edge == .top || edge == .bottom
        let cursor: NSCursor = isHorizontal ? .resizeUpDown : .resizeLeftRight
        return Rectangle()
            .fill(Color.clear)
            .frame(
                width: isHorizontal ? nil : Self.edgeThickness,
                height: isHorizontal ? Self.edgeThickness : nil
            )
            .contentShape(Rectangle())
            .cursor(cursor)
            .gesture(resizeGesture(for: edge))
    }

    /// Square hit zone in one of the four corners. Cursor uses
    /// `.crosshair` because AppKit's public `NSCursor` doesn't expose
    /// diagonal corner cursors — the visual fallback is acceptable
    /// since the user is over a clearly corner-shaped target.
    private func resizeCorner(_ edge: ResizeEdge) -> some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: Self.cornerSize, height: Self.cornerSize)
            .contentShape(Rectangle())
            .cursor(.crosshair)
            .gesture(resizeGesture(for: edge))
            .overlay {
                // Tiny visible chevron at the bottom-trailing corner only.
                // The other three corners stay invisible — the user knows
                // the corner is grabbable from the cursor change. This
                // keeps the chrome clean while preserving the legacy
                // "where do I grab to resize" affordance.
                if edge == .bottomTrailing {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 8))
                        .foregroundColor(.secondary.opacity(0.5))
                        .allowsHitTesting(false)
                }
            }
    }

    /// Build the drag gesture for `edge`. The same shape is used by both
    /// strip and corner handles — they only differ in which axis (or
    /// both) they let through.
    private func resizeGesture(for edge: ResizeEdge) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                resizeDelta = computeResizeDelta(
                    for: edge,
                    translation: value.translation
                )
            }
            .onEnded { _ in
                // BUG FIX (HIGH): the resize commit path previously skipped
                // the desktop-bounds clamp the drag-end path applies. Dragging
                // a top or left edge past the desktop origin would walk
                // `actualX`/`actualY` negative without limit, putting the
                // title bar off-screen with no way to recover except through
                // the dock. Pass the resize-clamped frame through the same
                // `clampedFrame(_:desktopSize:)` invariant the drag path uses.
                let resized = clampedFrame(
                    base: window.frame,
                    delta: resizeDelta
                )
                let committed = clampedFrame(resized, desktopSize: desktopSize)
                vmState.moveWindow(id: window.id, to: committed)
                resizeDelta = .zero
            }
    }

    /// Translate a drag's `translation` (cursor delta from drag start)
    /// into the (dx, dy, dw, dh) tuple for the active edge. Math:
    ///
    ///   right  →  dw = +dx                       (right edge follows cursor)
    ///   left   →  dx = +dx, dw = -dx             (left edge follows; right stays put)
    ///   bottom →  dh = +dy
    ///   top    →  dy = +dy, dh = -dy
    ///   corners combine the two adjacent edges.
    ///
    /// The function does NOT clamp to min size here — clamping is done
    /// inside `liveWidth` / `liveHeight` so the live preview floors at
    /// the minimum without feeling rubber-bandy.
    private func computeResizeDelta(for edge: ResizeEdge, translation: CGSize) -> ResizeDelta {
        let dx = translation.width
        let dy = translation.height
        switch edge {
        case .top:           return ResizeDelta(dx: 0,  dy: dy, dw: 0,  dh: -dy)
        case .bottom:        return ResizeDelta(dx: 0,  dy: 0,  dw: 0,  dh: dy)
        case .left:          return ResizeDelta(dx: dx, dy: 0,  dw: -dx, dh: 0)
        case .right:         return ResizeDelta(dx: 0,  dy: 0,  dw: dx, dh: 0)
        case .topLeading:    return ResizeDelta(dx: dx, dy: dy, dw: -dx, dh: -dy)
        case .topTrailing:   return ResizeDelta(dx: 0,  dy: dy, dw: dx, dh: -dy)
        case .bottomLeading: return ResizeDelta(dx: dx, dy: 0,  dw: -dx, dh: dy)
        case .bottomTrailing:return ResizeDelta(dx: 0,  dy: 0,  dw: dx, dh: dy)
        }
    }

    /// Build the final frame from a base frame plus delta, clamped to
    /// the minimum width/height. When the user over-shrinks a left or
    /// top edge, the dx/dy delta has to be capped too so the origin
    /// doesn't keep walking past where the right/bottom edge sits.
    private func clampedFrame(base: VMWindowFrame, delta: ResizeDelta) -> VMWindowFrame {
        let proposedW = base.width + delta.dw
        let proposedH = base.height + delta.dh
        let actualW = max(Self.minWidth, proposedW)
        let actualH = max(Self.minHeight, proposedH)
        // If we clamped, give the origin delta back the difference so
        // the right / bottom edge stays where the user dragged it.
        let widthSlack = actualW - proposedW   // 0 unless we clamped up
        let heightSlack = actualH - proposedH
        let actualX = base.x + delta.dx - (delta.dx > 0 ? widthSlack : 0)
        let actualY = base.y + delta.dy - (delta.dy > 0 ? heightSlack : 0)
        return VMWindowFrame(
            x: actualX,
            y: actualY,
            width: actualW,
            height: actualH
        )
    }
}

// MARK: - Resize edge enum / delta

private enum ResizeEdge {
    case top, bottom, left, right
    case topLeading, topTrailing, bottomLeading, bottomTrailing
}

private struct ResizeDelta {
    var dx: CGFloat
    var dy: CGFloat
    var dw: CGFloat
    var dh: CGFloat
    static let zero = ResizeDelta(dx: 0, dy: 0, dw: 0, dh: 0)
}

// MARK: - Cursor Extension

private extension View {
    func cursor(_ cursor: NSCursor) -> some View {
        self.onHover { inside in
            if inside { cursor.push() } else { NSCursor.pop() }
        }
    }
}

// MARK: - App Content Router (extracted to avoid drag-tick rebuilds)

/// Renders the contents of a workspace window. Extracted from `WindowChromeView`
/// so SwiftUI can short-circuit re-evaluation while the parent's local
/// `dragOffset` updates 60×/sec during a drag. The `Equatable` conformance
/// ensures `.equatable()` skips body recomputation when nothing meaningful
/// changed.
struct WindowAppContentRouter: View, Equatable {
    let appID: String
    let acceptsFileDrop: Bool
    @Binding var isDropTargeted: Bool
    let onDrop: ([NSItemProvider]) -> Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.appID == rhs.appID
            && lhs.acceptsFileDrop == rhs.acceptsFileDrop
            && lhs.isDropTargeted == rhs.isDropTargeted
    }

    var body: some View {
        let inner = Group {
            switch appID {
            case "files": FilesAppView()
            case "browser": BrowserAppView()
            case "browseruse": BrowserUseAppView()
            case "notes": NotesAppView()
            case "code": IDEAppView()
            case "terminal": TerminalAppView()
            case "linux": LinuxTerminalView()
            case "preview": PreviewAppView()
            case "history": HistoryAppView()
            case "email": EmailAppView()
            case "database": DatabaseAppView()
            case "workspace": WorkspaceAppView()
            case "packages": VMPackageManagerView()
            default:
                VStack {
                    Image(systemName: "app")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("Unknown app: \(appID)")
                        .foregroundColor(.secondary)
                }
            }
        }

        if acceptsFileDrop {
            inner
                .overlay(isDropTargeted ? dropHighlight : nil)
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    onDrop(providers)
                }
        } else {
            inner
        }
    }

    private var dropHighlight: some View {
        RoundedRectangle(cornerRadius: 4)
            .strokeBorder(DesignSystem.accent, lineWidth: 2)
            .background(DesignSystem.accent.opacity(0.08))
            .allowsHitTesting(false)
    }
}
