import SwiftUI

struct DesktopView: View {
    @EnvironmentObject var vmState: VMState
    @EnvironmentObject var notesApp: VMNotesApp
    @EnvironmentObject var codeApp: VMIDEApp
    @EnvironmentObject var chatVM: ChatViewModel

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Wallpaper
                Color(hex: vmState.session.desktopConfig.wallpaperColorHex)
                    .ignoresSafeArea()

                // Ambient golden orbs — purely decorative, fully click-through.
                // Sits just above the wallpaper color so everything interactive
                // layers on top.
                AmbientGoldenWallpaperView(desktopSize: geo.size)
                    .ignoresSafeArea()

                // Desktop file icons
                DesktopIconsView { path in
                    let opener = VMFileOpener(vmState: vmState, notesApp: notesApp, codeApp: codeApp)
                    Task { await opener.openFile(path: path) }
                }

                // Windows
                ForEach(visibleWindows) { window in
                    WindowChromeView(window: window, desktopSize: geo.size)
                }

                // Empty state
                if vmState.session.openWindows.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 40))
                            .foregroundColor(.secondary.opacity(0.4))
                        Text("Your virtual desktop")
                            .font(.title3)
                            .foregroundColor(.secondary.opacity(0.5))
                        Text("Click an app in the dock to get started, or drop files here")
                            .font(.caption)
                            .foregroundColor(.secondary.opacity(0.3))
                    }
                }

                // Dock
                VStack {
                    Spacer()
                    DockView()
                        .padding(.bottom, 8)
                }

                // Voice Control HUD — prominent floating panel, bottom-right.
                // Always visible so users know voice features exist and can
                // start/stop recording at any time.
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        VoiceControlHUDView(chatVM: chatVM)
                    }
                    .padding(.trailing, 16)
                    .padding(.bottom, 68) // above the dock
                }
            }
        }
    }

    private var visibleWindows: [VMWindow] {
        vmState.session.openWindows
            .filter { $0.state != .minimized }
            .sorted { $0.zIndex < $1.zIndex }
    }
}
