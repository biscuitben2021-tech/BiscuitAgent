import SwiftUI

// MARK: - Plan Mode Overlay (desktop)
//
// Compact floating preview of the same `ShadowPlan` that the chat card
// renders. Pinned to the top-right of the desktop while Plan Mode is on so
// the user can see the agent's phase plan WITHOUT flipping back to the chat
// pane every time they want to know which phase is currently running.
//
// Plan Mode is a VISUALIZATION layer only. The executor runs every tool call
// for real — the overlay just reflects the planner's phase outline and the
// real executor's progress against it. (Pre-2026-04 "shadow mode" replaced
// writes with synthetic `[SHADOW] would have run` responses; that path is
// gone, the overlay no longer represents a rehearsal.)
//
// Source of truth: `VMState.shadowPlan` + `VMState.shadowPlanExpandedPhaseIDs`.
// Shares the same expand-set as the chat card — expanding a phase here
// expands it there too. The overlay can be collapsed entirely via its own
// header chevron; the user can also dismiss the underlying plan from either
// surface and the overlay disappears.
//
// Mounting: top-right of the desktop pane (see `DesktopView.swift`). The
// chat card lives in the chat pane. The two surfaces sit in separate panes of
// the NavigationSplitView, so they cannot visually overlap.

struct ShadowPlanOverlayView: View {
    @ObservedObject var vmState: VMState
    let plan: ShadowPlan

    @State private var collapsed: Bool = false
    @State private var isHovering: Bool = false

    private var expandedIDs: Set<UUID> { vmState.shadowPlanExpandedPhaseIDs }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !collapsed {
                Divider().opacity(0.3).padding(.horizontal, 10)
                phaseList
                    .transition(.opacity)
            }
        }
        .frame(width: 280)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    DesignSystem.accent.opacity(0.55),
                    style: StrokeStyle(lineWidth: 1, dash: [4])
                )
        )
        .shadow(color: .black.opacity(isHovering ? 0.20 : 0.12),
                radius: isHovering ? 12 : 8, y: 3)
        .onHover { isHovering = $0 }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(DesignSystem.accent.gradient)
                    .frame(width: 26, height: 26)
                Image(systemName: "list.bullet.rectangle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("Plan")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(DesignSystem.accent)
                    .textCase(.uppercase)
                Text(plan.goal)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { collapsed.toggle() }
            } label: {
                Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(collapsed ? "Expand the plan card" : "Collapse to header only")
            Button(role: .cancel) {
                vmState.clearShadowPlan()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss this preview")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    // MARK: - Phase list

    private var phaseList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(plan.phases.enumerated()), id: \.element.id) { idx, phase in
                phaseRow(index: idx, phase: phase)
                if idx < plan.phases.count - 1 {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.15))
                        .frame(height: 0.5)
                        .padding(.horizontal, 10)
                }
            }
            footer
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .padding(.bottom, 4)
    }

    private func phaseRow(index: Int, phase: ShadowPlanPhase) -> some View {
        let expanded = expandedIDs.contains(phase.id)
        let isCurrent: Bool = {
            guard let cur = plan.currentPhaseIndex,
                  plan.phases.indices.contains(cur) else { return false }
            return plan.phases[cur].id == phase.id
        }()
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                // Big "you are here" arrow on the active row only.
                ZStack {
                    if isCurrent {
                        Image(systemName: "arrowtriangle.right.fill")
                            .font(.system(size: 14, weight: .black))
                            .foregroundColor(DesignSystem.accent)
                            .shadow(color: DesignSystem.accent.opacity(0.5), radius: 3)
                    }
                }
                .frame(width: 14)
                statusIcon(for: phase)
                    .frame(width: 18, height: 18)
                Text("\(index + 1).")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundColor(.secondary)
                Text(phase.title)
                    .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                let toolCount = phase.tools.count + phase.observedTools.count
                if toolCount > 0 {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isCurrent ? DesignSystem.accent.opacity(0.15) : Color.clear)
                    .padding(.horizontal, 4)
            )
            .overlay(alignment: .leading) {
                if isCurrent {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(DesignSystem.accent)
                        .frame(width: 3)
                        .padding(.vertical, 6)
                        .padding(.leading, 4)
                }
            }
            .animation(.easeInOut(duration: 0.22), value: isCurrent)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.18)) {
                    vmState.toggleShadowPlanPhaseExpansion(phase.id)
                }
            }
            if expanded {
                tools(for: phase)
                    .padding(.leading, 50)
                    .padding(.trailing, 10)
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func statusIcon(for phase: ShadowPlanPhase) -> some View {
        Group {
            switch phase.status {
            case .active:
                Image(systemName: "arrowtriangle.right.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(DesignSystem.accent)
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.green)
            case .skipped:
                Image(systemName: "minus.circle")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.secondary)
            case .pending:
                Image(systemName: "circle")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(.secondary.opacity(0.6))
            }
        }
    }

    private func tools(for phase: ShadowPlanPhase) -> some View {
        let planned = phase.tools
        let observed = phase.observedTools.filter { !planned.contains($0) }
        return VStack(alignment: .leading, spacing: 4) {
            if planned.isEmpty && observed.isEmpty {
                Text("No tools listed.")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            } else {
                if !planned.isEmpty {
                    HStack(alignment: .top) {
                        Text("Planned")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.secondary)
                            .frame(width: 56, alignment: .leading)
                        toolChips(tools: planned, color: DesignSystem.accent)
                    }
                }
                if !observed.isEmpty {
                    HStack(alignment: .top) {
                        Text("Also")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.secondary)
                            .frame(width: 56, alignment: .leading)
                        toolChips(tools: observed, color: .blue)
                    }
                }
            }
        }
    }

    private func toolChips(tools: [String], color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(tools, id: \.self) { name in
                Text(name)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(
                        Capsule().fill(color.opacity(0.10))
                    )
            }
        }
    }

    private var footer: some View {
        let total = plan.phases.count
        let done = plan.phases.filter { $0.status == .done }.count
        let active = plan.phases.contains { $0.status == .active }
        let label: String = {
            if done == total { return "Plan complete" }
            if active { return "Phase \(done + 1) of \(total)" }
            return "\(total) phase\(total == 1 ? "" : "s") planned"
        }()
        return HStack(spacing: 6) {
            Image(systemName: active ? "hourglass" : (done == total ? "checkmark.seal" : "list.bullet"))
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(DesignSystem.accent)
            Text(label)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            Spacer(minLength: 0)
        }
    }
}
