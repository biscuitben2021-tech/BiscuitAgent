import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
import Combine

/// A floating, click-through borderless window that flashes a gold border
/// around whichever native macOS window the agent is currently driving via
/// `HostControlService`. The user always knows exactly what's being touched.
///
/// Implementation: a single transparent NSPanel sits above all other windows.
/// Its content is the SwiftUI `HostActivityBorder` view, which subscribes to
/// `HostControlService.activityPublisher` and animates a 3pt gold stroke that
/// exactly traces the active window's frame in screen coordinates.
@MainActor
final class HostActivityIndicator {
    static let shared = HostActivityIndicator()

    private var panel: NSPanel?
    private var subscription: AnyCancellable?

    private init() {}

    /// Wire the indicator to a service. Idempotent — subsequent calls replace
    /// the subscription. Must be called from the main actor.
    func attach(to service: HostControlService) {
        #if canImport(AppKit)
        ensurePanel()
        subscription = service.activityPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] window in
                self?.update(for: window)
            }
        #endif
    }

    func detach() {
        subscription = nil
        #if canImport(AppKit)
        panel?.orderOut(nil)
        #endif
    }

    // MARK: - Internal

    #if canImport(AppKit)
    private func ensurePanel() {
        guard panel == nil else { return }
        let p = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        p.isFloatingPanel = true
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.contentView = NSHostingView(rootView: HostActivityBorder())
        self.panel = p
    }

    private func update(for window: HostWindow?) {
        guard let panel = panel else { return }
        guard let window = window, window.frame.width > 0, window.frame.height > 0 else {
            panel.orderOut(nil)
            return
        }

        // AX returns rects in top-left origin; AppKit windows use bottom-left.
        // Flip relative to the screen that contains the window — for
        // single-screen setups any corner works; for multi-screen setups
        // we need the screen whose frame INTERSECTS the window's frame
        // most (not just one that contains the top-left corner). A window
        // that spans two screens with its top-left on screen 1 but most
        // pixels on screen 2 needs screen 2's height for the Y-flip.
        let windowRect = NSRect(
            x: CGFloat(window.frame.x),
            y: CGFloat(window.frame.y),
            width: CGFloat(window.frame.width),
            height: CGFloat(window.frame.height)
        )
        let screen: NSScreen? = {
            var best: NSScreen?
            var bestArea: CGFloat = 0
            for s in NSScreen.screens {
                let inter = s.frame.intersection(windowRect)
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    best = s
                }
            }
            return best ?? NSScreen.main
        }()
        let screenHeight = screen?.frame.height ?? 0
        let flippedY = screenHeight - window.frame.y - window.frame.height

        // Inflate by 6pt so the gold border traces *around* the target window
        // rather than overlapping its content.
        let inflated = NSRect(
            x: window.frame.x - 6,
            y: flippedY - 6,
            width: window.frame.width + 12,
            height: window.frame.height + 12
        )
        panel.setFrame(inflated, display: true)
        panel.orderFrontRegardless()
    }
    #endif
}

// MARK: - SwiftUI border content

/// The gold pulsing border drawn inside the floating activity panel.
/// Uses a continuous gradient stroke + soft glow + slow pulse so it's clearly
/// "Biscuits is touching this" without being noisy enough to obscure content.
private struct HostActivityBorder: View {
    @State private var pulse: CGFloat = 0.6

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(
                LinearGradient(
                    colors: [
                        accentGold.opacity(0.9),
                        accentGold.opacity(0.55),
                        accentGold.opacity(0.9)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 3
            )
            .shadow(color: accentGold.opacity(0.7), radius: 8)
            .opacity(pulse)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulse = 1.0
                }
            }
            .allowsHitTesting(false)
    }
}
