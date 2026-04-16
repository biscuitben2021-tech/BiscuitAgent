import SwiftUI

struct DockView: View {
    @EnvironmentObject var vmState: VMState

    var body: some View {
        HStack(spacing: 2) {
            ForEach(vmState.dockApps) { app in
                dockItem(app)
            }
            // Visual divider between standard apps and the shadow toggle so the
            // toggle reads as a "global mode" control rather than just another app.
            Rectangle()
                .fill(Color.secondary.opacity(0.25))
                .frame(width: 1, height: 36)
                .padding(.horizontal, 4)
            shadowToggle
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
    }

    /// Feature 15: prominent global shadow-mode toggle. Always visible in the
    /// dock so the user knows whether they're in "dry run" or live mode at a
    /// glance. The icon mask + amber tint when active match the dashed-border
    /// treatment used in chat tool-call cards (`MessageBubbleView`).
    private var shadowToggle: some View {
        Button {
            vmState.toggleShadowMode()
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(
                            vmState.shadowMode
                                ? Color.orange.gradient
                                : Color.gray.opacity(0.35).gradient
                        )
                        .frame(width: 44, height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(
                                    Color.orange.opacity(vmState.shadowMode ? 0 : 0.6),
                                    style: StrokeStyle(lineWidth: 1.2, dash: [3])
                                )
                        )
                    Image(systemName: vmState.shadowMode ? "eye.slash.fill" : "eye.slash")
                        .font(.system(size: 20))
                        .foregroundColor(vmState.shadowMode ? .white : .secondary)
                }

                Text(vmState.shadowMode ? "Shadow ON" : "Shadow")
                    .font(.system(size: 10, weight: vmState.shadowMode ? .semibold : .regular))
                    .foregroundColor(vmState.shadowMode ? .orange : .primary)
                    .lineLimit(1)

                Circle()
                    .fill(vmState.shadowMode ? Color.orange : .clear)
                    .frame(width: 4, height: 4)
            }
            .frame(width: 60)
        }
        .buttonStyle(.plain)
        .help(vmState.shadowMode
              ? "Shadow mode is ON — tools will be simulated, not run. Click to turn off."
              : "Turn on Shadow mode to dry-run destructive tasks before they actually execute.")
    }

    private func dockItem(_ app: VMAppDescriptor) -> some View {
        Button {
            vmState.openWindow(appID: app.id)
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(hex: app.colorHex).gradient)
                        .frame(width: 44, height: 44)
                    Image(systemName: app.systemImage)
                        .font(.system(size: 20))
                        .foregroundColor(.white)

                    // Fullscreen badge for terminal
                    if app.id == "terminal" {
                        VStack {
                            HStack {
                                Spacer()
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 7, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(2)
                                    .background(Color.black.opacity(0.5))
                                    .clipShape(Circle())
                            }
                            Spacer()
                        }
                        .frame(width: 44, height: 44)
                        .padding(1)
                    }
                }

                Text(app.name)
                    .font(.system(size: 10))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                // Active indicator
                Circle()
                    .fill(hasOpenWindows(app.id) ? Color(hex: app.colorHex) : .clear)
                    .frame(width: 4, height: 4)
            }
            .frame(width: 60)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                if app.id == "terminal" {
                    vmState.toggleTerminalFullscreen()
                }
            }
        )
    }

    private func hasOpenWindows(_ appID: String) -> Bool {
        vmState.session.openWindows.contains { $0.appID == appID }
    }
}
