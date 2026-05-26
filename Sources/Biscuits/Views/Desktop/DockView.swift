import SwiftUI

struct DockView: View {
    @EnvironmentObject var vmState: VMState

    /// `appID` of the currently-hovered dock item, or `nil` if the cursor is
    /// outside the dock. Drives the magnification ramp without any timer or
    /// `TimelineView` (avoids the project guardrails anti-pattern #3: per-row 60 FPS draws).
    @State private var hoveredID: String?

    var body: some View {
        HStack(spacing: 4) {
            ForEach(vmState.dockApps) { app in
                dockItem(app)
            }
            // Visual divider between standard apps and the Plan/Draft Mode
            // toggles so the toggles read as "global mode" controls rather
            // than just another app.
            Rectangle()
                .fill(Color.secondary.opacity(0.25))
                .frame(width: 1, height: 36)
                .padding(.horizontal, 4)
            planToggle
            draftToggle
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            ZStack {
                // Layered glass — material + subtle vertical sheen.
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.10), Color.clear, Color.black.opacity(0.04)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .blendMode(.plusLighter)
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
        )
        // Multi-layer shadow for depth.
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
        .onHover { isInside in
            if !isInside { hoveredID = nil }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.78), value: hoveredID)
    }

    /// Prominent global Plan Mode toggle. Always visible in the dock so the
    /// user can flip the phase-by-phase plan card on/off at a glance. Tools
    /// continue to execute for real either way — Plan Mode is purely a
    /// visualization layer (post-2026-04 rebrand from "shadow / dry-run").
    private var planToggle: some View {
        let isHovered = hoveredID == "__plan_toggle__"
        let scale = isHovered ? 1.10 : 1.0
        return Button {
            vmState.togglePlanMode()
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(
                            vmState.planMode
                                ? DesignSystem.accent.gradient
                                : Color.gray.opacity(0.35).gradient
                        )
                        .frame(width: 44, height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(
                                    vmState.planMode
                                        ? Color.white.opacity(0.25)
                                        : DesignSystem.accent.opacity(0.55),
                                    style: StrokeStyle(
                                        lineWidth: 1.1,
                                        dash: vmState.planMode ? [] : [3]
                                    )
                                )
                        )
                        .shadow(color: vmState.planMode ? DesignSystem.accent.opacity(0.45) : .clear, radius: 8, y: 2)
                    Image(systemName: vmState.planMode ? "square.stack.3d.up.fill" : "square.stack.3d.up")
                        .font(.system(size: 20))
                        .foregroundColor(vmState.planMode ? .white : .secondary)
                }
                .scaleEffect(scale, anchor: .bottom)

                Text(vmState.planMode ? "Plan ON" : "Plan")
                    .font(.system(size: 10, weight: vmState.planMode ? .semibold : .regular))
                    .foregroundColor(vmState.planMode ? DesignSystem.accent : .primary)
                    .lineLimit(1)

                Circle()
                    .fill(vmState.planMode ? DesignSystem.accent : .clear)
                    .frame(width: 4, height: 4)
            }
            .frame(width: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isInside in
            hoveredID = isInside ? "__plan_toggle__" : (hoveredID == "__plan_toggle__" ? nil : hoveredID)
        }
        .help(vmState.planMode
              ? "Plan Mode is ON — a phase-by-phase plan card appears before tools run for real. Click to turn off."
              : "Turn on Plan Mode to see a phase-by-phase plan card before tools run for real.")
    }

    /// Global Draft Mode toggle. Mutually exclusive with Plan Mode at the
    /// `VMState` level — flipping this ON auto-flips Plan Mode OFF. The
    /// active tint uses blue to visually distinguish from Plan Mode's
    /// orange so the user can tell the two visualization layers apart at
    /// a glance.
    private var draftToggle: some View {
        let isHovered = hoveredID == "__draft_toggle__"
        let scale = isHovered ? 1.10 : 1.0
        return Button {
            vmState.toggleDraftMode()
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(
                            vmState.draftMode
                                ? Color.blue.gradient
                                : Color.gray.opacity(0.35).gradient
                        )
                        .frame(width: 44, height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(
                                    vmState.draftMode
                                        ? Color.white.opacity(0.25)
                                        : Color.blue.opacity(0.55),
                                    style: StrokeStyle(
                                        lineWidth: 1.1,
                                        dash: vmState.draftMode ? [] : [3]
                                    )
                                )
                        )
                        .shadow(color: vmState.draftMode ? Color.blue.opacity(0.45) : .clear, radius: 8, y: 2)
                    Image(systemName: vmState.draftMode
                                      ? "doc.text.magnifyingglass"
                                      : "doc.text")
                        .font(.system(size: 20))
                        .foregroundColor(vmState.draftMode ? .white : .secondary)
                }
                .scaleEffect(scale, anchor: .bottom)

                Text(vmState.draftMode ? "Draft ON" : "Draft")
                    .font(.system(size: 10, weight: vmState.draftMode ? .semibold : .regular))
                    .foregroundColor(vmState.draftMode ? .blue : .primary)
                    .lineLimit(1)

                Circle()
                    .fill(vmState.draftMode ? Color.blue : .clear)
                    .frame(width: 4, height: 4)
            }
            .frame(width: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isInside in
            hoveredID = isInside ? "__draft_toggle__" : (hoveredID == "__draft_toggle__" ? nil : hoveredID)
        }
        .help(vmState.draftMode
              ? "Draft Mode is ON — mutating tool calls are queued for your review. Click to turn off."
              : "Turn on Draft Mode to have the agent draft a phase-by-phase plan you approve before anything runs.")
    }

    private func dockItem(_ app: VMAppDescriptor) -> some View {
        let isHovered = hoveredID == app.id
        let isOpen = hasOpenWindows(app.id)
        // Magnification ramp — hovered tile pops 12% larger; immediate
        // neighbors get a small 4% bump for a soft falloff, mimicking the
        // macOS dock without driving a per-frame TimelineView.
        let scale: CGFloat = isHovered ? 1.14 : (neighborOfHovered(app.id) ? 1.04 : 1.0)
        let lift: CGFloat = isHovered ? -4 : 0
        return Button {
            vmState.openWindow(appID: app.id)
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color(hex: app.colorHex).gradient)
                        .frame(width: 44, height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                        )
                        .shadow(color: Color(hex: app.colorHex).opacity(isHovered ? 0.45 : 0.18), radius: isHovered ? 10 : 4, y: 2)
                    Image(systemName: app.systemImage)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)

                    // Fullscreen badge for terminal
                    if app.id == "terminal" {
                        VStack {
                            HStack {
                                Spacer()
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 7, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(2)
                                    .background(Color.black.opacity(0.55))
                                    .clipShape(Circle())
                            }
                            Spacer()
                        }
                        .frame(width: 44, height: 44)
                        .padding(1)
                    }
                }
                .scaleEffect(scale, anchor: .bottom)
                .offset(y: lift)

                Text(app.name)
                    .font(.system(size: 10, weight: isHovered ? .medium : .regular))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .opacity(isHovered ? 1.0 : 0.85)

                // Active indicator — small filled dot under any app with at
                // least one open window. Pulses gently via opacity (not a
                // timer-driven animation; just a 1.0 vs 0.65 binary tied to
                // hover so it doesn't run continuously).
                Circle()
                    .fill(isOpen ? Color(hex: app.colorHex) : .clear)
                    .frame(width: 4, height: 4)
                    .opacity(isOpen ? (isHovered ? 1.0 : 0.85) : 0)
            }
            .frame(width: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isInside in
            if isInside { hoveredID = app.id }
            else if hoveredID == app.id { hoveredID = nil }
        }
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                if app.id == "terminal" {
                    vmState.toggleTerminalFullscreen()
                }
            }
        )
        .help(app.name)
    }

    /// Returns true if `id` is immediately adjacent to the hovered dock app
    /// in `vmState.dockApps`. Used to apply a softer magnification bump to
    /// neighbors, mirroring the macOS dock's falloff curve without a
    /// continuous timer-driven animation.
    private func neighborOfHovered(_ id: String) -> Bool {
        guard let hovered = hoveredID,
              hovered != "__plan_toggle__",
              hovered != "__draft_toggle__" else { return false }
        let ids = vmState.dockApps.map(\.id)
        guard let h = ids.firstIndex(of: hovered), let me = ids.firstIndex(of: id) else { return false }
        return abs(h - me) == 1
    }

    private func hasOpenWindows(_ appID: String) -> Bool {
        vmState.session.openWindows.contains { $0.appID == appID }
    }
}
