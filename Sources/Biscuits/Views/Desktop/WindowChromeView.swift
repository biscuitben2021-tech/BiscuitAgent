import SwiftUI
import UniformTypeIdentifiers

struct WindowChromeView: View {
    @EnvironmentObject var vmState: VMState
    let window: VMWindow
    let desktopSize: CGSize

    @State private var dragOffset: CGSize = .zero
    @State private var resizeOffset: CGSize = .zero
    @State private var isHoveringClose = false
    @State private var isHoveringMinimize = false
    @State private var isHoveringMaximize = false
    @State private var isDropTargeted = false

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
        .frame(width: effectiveFrame.width + resizeOffset.width,
               height: effectiveFrame.height + resizeOffset.height)
        .background(Color(.windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .shadow(color: .black.opacity(window.isActive ? 0.2 : 0.1),
                radius: window.isActive ? 10 : 4, y: 2)
        .compositingGroup()
        .position(
            x: effectiveFrame.x + (effectiveFrame.width + resizeOffset.width) / 2,
            y: effectiveFrame.y + (effectiveFrame.height + resizeOffset.height) / 2
        )
        .offset(x: dragOffset.width, y: dragOffset.height)
        .onTapGesture { vmState.focusWindow(id: window.id) }
        .overlay(alignment: .bottomTrailing) {
            if window.state != .maximized {
                resizeHandle
            }
        }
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
                        vmState.focusWindow(id: window.id) // restores to normal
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
        .frame(height: 32)
        .background(
            window.isActive
                ? appColor.opacity(0.08)
                : Color(.windowBackgroundColor)
        )
        .gesture(
            DragGesture()
                .onChanged { value in
                    dragOffset = value.translation
                }
                .onEnded { value in
                    let newFrame = VMWindowFrame(
                        x: window.frame.x + value.translation.width,
                        y: window.frame.y + value.translation.height,
                        width: window.frame.width,
                        height: window.frame.height
                    )
                    vmState.moveWindow(id: window.id, to: newFrame)
                    dragOffset = .zero
                }
        )
    }

    private func trafficLight(color: Color, hovered: Binding<Bool>, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(color)
                    .frame(width: 12, height: 12)
                if hovered.wrappedValue {
                    Image(systemName: symbol)
                        .font(.system(size: 7, weight: .bold))
                        .foregroundColor(.black.opacity(0.5))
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

    // MARK: - Resize Handle

    private var resizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
            .cursor(.resizeLeftRight)
            .gesture(
                DragGesture()
                    .onChanged { value in
                        let minW: CGFloat = 300
                        let minH: CGFloat = 200
                        let newW = max(0, value.translation.width)
                        let newH = max(0, value.translation.height)
                        resizeOffset = CGSize(
                            width: max(minW - window.frame.width, newW),
                            height: max(minH - window.frame.height, newH)
                        )
                    }
                    .onEnded { value in
                        let newFrame = VMWindowFrame(
                            x: window.frame.x,
                            y: window.frame.y,
                            width: max(300, window.frame.width + resizeOffset.width),
                            height: max(200, window.frame.height + resizeOffset.height)
                        )
                        vmState.moveWindow(id: window.id, to: newFrame)
                        resizeOffset = .zero
                    }
            )
            .overlay(
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 8))
                    .foregroundColor(.secondary.opacity(0.5))
                    .rotationEffect(.degrees(90))
            )
    }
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
            case "notes": NotesAppView()
            case "code": CodeEditorAppView()
            case "terminal": TerminalAppView()
            case "linux": LinuxTerminalView()
            case "preview": ImageAppView()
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
            .strokeBorder(Color(hex: "#C89B3C"), lineWidth: 2)
            .background(Color(hex: "#C89B3C").opacity(0.08))
            .allowsHitTesting(false)
    }
}
