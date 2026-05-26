import AppKit
import SwiftUI

/// Opens detached macOS windows that host a `FilePreviewView` for a given
/// source. Used by:
///   * The dedicated "Preview" app's "Open in new window" button.
///   * The IDE's preview pane "pop out" affordance.
///   * Future: rich tool-result chat cards' "open preview" link.
///
/// Why NSWindow (not a second SwiftUI `WindowGroup`):
///   * The main scene already configures `.windowStyle(.hiddenTitleBar)` and
///     `.defaultSize(...)`. A parallel `WindowGroup` would need to repeat
///     that config and would still hand us a key-window-management problem.
///   * Each preview window is keyed by source (vmPath / hostURL) — opening
///     the same file twice should focus the existing window instead of
///     creating a duplicate, which `WindowGroup(for:)` does not give us
///     out of the box.
///   * Cleanup on close hooks naturally onto `NSWindow.willCloseNotification`.
///
/// Threading: the manager is `@MainActor`-isolated. All AppKit window APIs
/// touched here must run on main, and the `openWindows` dictionary is read
/// + written exclusively through main-actor entry points.
@MainActor
enum PreviewWindowManager {
    /// Live preview windows keyed by source. Holding the controller keeps
    /// the window alive — it gets removed in the willClose observer below.
    private static var openWindows: [FilePreviewSource: NSWindowController] = [:]
    /// Notification observers kept alive alongside their windows so we can
    /// remove them in `cleanup(for:)` without leaking subscriptions.
    private static var observers: [FilePreviewSource: NSObjectProtocol] = [:]

    /// Open (or focus) a preview window for `source`. Re-opening the same
    /// source brings the existing window forward instead of stacking
    /// duplicates. The `vmState` argument is required so the embedded
    /// `FilePreviewView` can resolve `vmPath` sources through the bridge.
    static func open(source: FilePreviewSource, vmState: VMState) {
        if let existing = openWindows[source] {
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let root = FilePreviewView(source: source, showsHeader: true)
            .environmentObject(vmState)
            .frame(minWidth: 480, minHeight: 360)

        let host = NSHostingController(rootView: AnyView(root))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = source.displayName
        window.contentViewController = host
        window.isReleasedWhenClosed = false
        window.center()

        let controller = NSWindowController(window: window)
        openWindows[source] = controller

        let token = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { _ in
            // The observer is delivered on the main queue; hop into the
            // main actor explicitly so the dictionary mutation respects
            // the actor isolation.
            Task { @MainActor in
                cleanup(for: source)
            }
        }
        observers[source] = token

        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Drop the controller + observer for a closed window. Called from the
    /// willClose notification — calling it for an already-closed source is
    /// a no-op.
    private static func cleanup(for source: FilePreviewSource) {
        openWindows.removeValue(forKey: source)
        if let token = observers.removeValue(forKey: source) {
            NotificationCenter.default.removeObserver(token)
        }
    }
}
