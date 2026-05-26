import SwiftUI

struct DesktopView: View {
    @EnvironmentObject var vmState: VMState
    @EnvironmentObject var notesApp: VMNotesApp
    @EnvironmentObject var codeApp: VMIDEApp
    @EnvironmentObject var chatVM: ChatViewModel
    @EnvironmentObject var settingsStore: BiscuitsSettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Wallpaper — flat base color from session config + a soft
                // radial vignette overlay that adds depth without changing
                // the configured hue. The vignette is pure SwiftUI shapes
                // (no animation, no Canvas), safe under every UI anti-
                // pattern in the project guardrails.
                // The Base Light Canvas background
                ZStack {
                    DesignSystem.baseLightCanvas
                }
                .ignoresSafeArea()

                // Ambient golden orbs — purely decorative, fully click-through.
                // Sits just above the wallpaper color so everything interactive
                // layers on top. Gated on user preference AND the system
                // "Reduce Motion" accessibility flag (the project guardrails anti-pattern #3:
                // 6 concurrent 30 FPS Canvas draws share the main thread with
                // the chat pipeline).
                if !reduceMotion && settingsStore.settings.enableAmbientWallpaper {
                    AmbientGoldenWallpaperView(desktopSize: geo.size)
                        .ignoresSafeArea()
                } else {
                    Color.clear.ignoresSafeArea()
                }

                // Desktop file icons
                DesktopIconsView { path in
                    let opener = VMFileOpener(vmState: vmState, notesApp: notesApp, codeApp: codeApp)
                    Task { await opener.openFile(path: path) }
                }

                // Windows — subtle scale+fade on open/close so the desktop
                // feels like a real OS rather than a popping UI. The
                // transition is per-window so other windows do not move
                // when a sibling opens or closes.
                ZStack {
                    ForEach(visibleWindows) { window in
                        WindowChromeView(window: window, desktopSize: geo.size)
                            .transition(
                                .asymmetric(
                                    insertion: .scale(scale: 0.92, anchor: .center)
                                        .combined(with: .opacity),
                                    removal: .scale(scale: 0.95, anchor: .center)
                                        .combined(with: .opacity)
                                )
                            )
                    }
                }
                // Animate ONLY the count/membership change so a window
                // appearing or disappearing eases in. Drag/resize remain
                // 1:1 with the cursor (they live in `dragOffset` /
                // `resizeDelta` inside `WindowChromeView` which already
                // suppress animations via `Transaction.disablesAnimations`).
                .animation(.spring(response: 0.34, dampingFraction: 0.82),
                           value: visibleWindows.map(\.id))

                // Empty state — surfaces only when no app windows are open.
                // Three SwiftUI primitives (Image + two Texts) so the panel
                // can never silently fail to render (the project guardrails UI anti-
                // pattern #6).
                if vmState.session.openWindows.isEmpty {
                    VStack(spacing: 24) {
                        Text("YOUR VIRTUAL DESKTOP")
                            .font(DesignSystem.specKicker())
                            .foregroundColor(DesignSystem.secondaryText)

                        Text("The Workspace Canvas")
                            .font(DesignSystem.displayHeadline(size: 48))
                            .foregroundColor(DesignSystem.primaryText)
                            .tracking(-0.5)

                        Text("Open an application from the dock below, or drop files directly onto this surface to begin.")
                            .font(DesignSystem.body(size: 18))
                            .lineSpacing(8)
                            .foregroundColor(DesignSystem.secondaryText)
                            .multilineTextAlignment(.center)
                    }
                    .padding(28)
                    .frame(maxWidth: 420)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                }

                // Dock
                // BUG FIX (anti-pattern #7): explicit `.frame(maxWidth: .infinity,
                // maxHeight: .infinity)` on the wrapping VStack so its `Spacer()`
                // expands against the desktop's full geometry, not the VStack's
                // own intrinsic content height. Without it, ZStack(default
                // alignment) can collapse this VStack to the dock's height and
                // anchor it to the center.
                VStack {
                    Spacer()
                    DockView()
                        .padding(.bottom, 8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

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
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Plan Mode phase overlay — top-right floating card. Only
                // renders while Plan Mode is on AND a plan was generated for
                // the current turn. Shares its expanded-phase set with the
                // chat card via VMState so expanding here also expands there.
                if vmState.planMode, let plan = vmState.shadowPlan {
                    VStack {
                        HStack {
                            Spacer()
                            ShadowPlanOverlayView(vmState: vmState, plan: plan)
                                .padding(.top, 16)
                                .padding(.trailing, 16)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .id(plan.id)
                    .allowsHitTesting(true)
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
