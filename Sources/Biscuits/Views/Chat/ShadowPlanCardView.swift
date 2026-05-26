import SwiftUI

// MARK: - Plan Mode Card (chat)
//
// Phase-by-phase preview shown in the chat above the in-progress assistant
// turn while Plan Mode is on. Mirrors what the agent intends to do
// ("Grab API key from www.example.com -> Build the backend -> Build the front
// end") and surfaces an arrow indicator on the active phase as REAL tool
// calls fire below. Each phase row has an expand chevron that reveals the
// planned (and observed) tool list — collapsed by default so the card stays
// compact.
//
// Plan Mode is a VISUALIZATION layer only. Execution is unconditionally real
// — there is no synthetic-response short-circuit. The card just renders the
// phase outline the planner produced up front and advances its arrow as the
// real executor's tool calls land. (Pre-2026-04 a "shadow mode" short-
// circuited writes to a dry-run; that path is gone.)
//
// Source of truth: `VMState.shadowPlan` + `VMState.shadowPlanExpandedPhaseIDs`.
// Generated up front by `ShadowPlanGenerator` at the top of `send(...)`,
// advanced per tool by `VMState.advanceShadowPlan(forToolCall:)`, finalized
// at the end of the loop. The card disappears the instant Plan Mode is
// turned off or the user dismisses it.
//
// Layout: VERTICAL list of phase rows. Each row is independently expandable
// — clicking a row's chevron toggles its tools panel without collapsing the
// other rows. This matches the desktop overlay's per-row expand behaviour and
// makes "each phase row is expandable" literal: every row carries its own
// disclosure target. (The earlier horizontal timeline with a single-expand
// panel pinned only one phase open at a time, which made comparing planned
// tool lists across phases impossible.)

struct ShadowPlanCardView: View {
    @ObservedObject var vmState: VMState
    let plan: ShadowPlan

    private var expandedIDs: Set<UUID> { vmState.shadowPlanExpandedPhaseIDs }
    /// True for the phase the arrow points at right now.
    private func isCurrent(_ phase: ShadowPlanPhase) -> Bool {
        guard let idx = plan.currentPhaseIndex,
              plan.phases.indices.contains(idx) else { return false }
        return plan.phases[idx].id == phase.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider().opacity(0.4)
            // Vertical phase list. Each row is independently expandable —
            // tapping any row's chevron toggles ONLY that row, leaving the
            // others alone. Multiple rows can be open at once so the user
            // can compare planned tools across phases. The active row gets
            // the arrow indicator on the left, an accent tint band, and a
            // glow so it's instantly identifiable.
            phaseList
            footer
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DesignSystem.accent.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    DesignSystem.accent.opacity(0.55),
                    style: StrokeStyle(lineWidth: 1, dash: [4])
                )
        )
    }

    // MARK: - Phase list (vertical)

    /// Vertical list of phase rows. Walks `plan.phases` in order and renders
    /// each as `phaseRow`. A thin divider between rows visually separates
    /// them; the active row's left-edge arrow + glow makes it pop without
    /// needing a separate "you are here" lane on the side.
    private var phaseList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(plan.phases.enumerated()), id: \.element.id) { idx, phase in
                phaseRow(index: idx, phase: phase)
                if idx < plan.phases.count - 1 {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.15))
                        .frame(height: 0.5)
                        .padding(.horizontal, 4)
                }
            }
        }
        .animation(.easeInOut(duration: 0.22), value: plan.currentPhaseIndex)
    }

    /// One row in the vertical list. Collapsed = arrow gutter, status dot
    /// with index number, title, tool-count chevron. Expanded = same header
    /// followed by the planned + observed tools panel underneath. Tapping
    /// anywhere on the row toggles its OWN expand state — independent of
    /// every other row. The shared `shadowPlanExpandedPhaseIDs` set
    /// remembers what's open so the desktop overlay stays in sync.
    private func phaseRow(index: Int, phase: ShadowPlanPhase) -> some View {
        let expanded = expandedIDs.contains(phase.id)
        let current = isCurrent(phase)
        let toolCount = phase.tools.count + phase.observedTools.count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                // Arrow gutter — the visible "you are here" marker that
                // points at the active phase. Fixed-width so titles align
                // across rows whether or not the arrow is showing.
                ZStack {
                    if current {
                        Image(systemName: "arrowtriangle.right.fill")
                            .font(.system(size: 14, weight: .black))
                            .foregroundColor(DesignSystem.accent)
                            .shadow(color: DesignSystem.accent.opacity(0.5), radius: 3)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .frame(width: 16)
                // Status dot with index number / glyph. Opaque fill so the
                // contrast glyph reads cleanly regardless of card tint.
                phaseDot(index: index, phase: phase)
                // Title + optional one-line detail.
                VStack(alignment: .leading, spacing: 2) {
                    Text(phase.title)
                        .font(.system(size: 13, weight: current ? .semibold : .regular))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                    if !phase.detail.isEmpty {
                        Text(phase.detail)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 8)
                // Per-row expand chevron — pure visual indicator. The whole
                // row is tappable (see `.onTapGesture` below) so we don't
                // need a separate Button gesture, which would double-fire
                // with the row gesture on the chevron pill. Tool count
                // gives the user a hint of what they'll see when they
                // expand. Matches the overlay's row affordance one-for-one.
                HStack(spacing: 4) {
                    Text(toolCount > 0
                         ? "\(toolCount) tool\(toolCount == 1 ? "" : "s")"
                         : "details")
                        .font(.system(size: 10, weight: .semibold))
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                }
                .foregroundColor(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(Color.secondary.opacity(0.12))
                )
                .help(expanded ? "Hide tools for this phase" : "Show tools for this phase")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(current ? DesignSystem.accent.opacity(0.10) : Color.clear)
            )
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.18)) {
                    vmState.toggleShadowPlanPhaseExpansion(phase.id)
                }
            }
            if expanded {
                toolsPanel(for: phase)
                    // Indent the tools panel under the title column (arrow
                    // gutter 16 + spacing 10 + dot 26 + spacing 10 = 62).
                    .padding(.leading, 62)
                    .padding(.trailing, 8)
                    .padding(.bottom, 8)
                    .padding(.top, 2)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    /// Status dot for a single phase. Opaque fill so the index number on
    /// top reads cleanly; previously the pending fill was 0.12 alpha and
    /// the secondary-colored "1." sat on top of it — the result was an
    /// almost-invisible number ghosted into a translucent dot. In the
    /// vertical layout the dot is the secondary status marker (the arrow
    /// gutter on the left is the primary "you are here" indicator), so we
    /// drop the on-top arrow overlay that the old horizontal dot carried.
    private func phaseDot(index: Int, phase: ShadowPlanPhase) -> some View {
        let current = isCurrent(phase)
        return ZStack {
            Circle()
                .fill(dotFill(for: phase))
                .frame(width: 26, height: 26)
                .overlay(
                    Circle().strokeBorder(dotBorder(for: phase), lineWidth: current ? 2 : 1)
                )
                .shadow(color: current ? DesignSystem.accent.opacity(0.5) : .clear,
                        radius: current ? 5 : 0)
            phaseDotGlyph(phase: phase, index: index)
        }
    }

    private func phaseDotGlyph(phase: ShadowPlanPhase, index: Int) -> some View {
        Group {
            switch phase.status {
            case .done:
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .heavy))
                    .foregroundColor(.white)
            case .active:
                Text("\(index + 1)")
                    .font(.system(size: 13, weight: .heavy, design: .rounded))
                    .foregroundColor(.white)
            case .skipped:
                Image(systemName: "minus")
                    .font(.system(size: 12, weight: .heavy))
                    .foregroundColor(.white)
            case .pending:
                Text("\(index + 1)")
                    .font(.system(size: 13, weight: .heavy, design: .rounded))
                    .foregroundColor(.white)
            }
        }
    }

    private func dotFill(for phase: ShadowPlanPhase) -> Color {
        // Every status returns an OPAQUE color. The previous translucent
        // pending fill (`secondary.opacity(0.12)`) made the number on top
        // disappear into the card background.
        switch phase.status {
        case .done: return .green
        case .active: return DesignSystem.accent
        case .skipped: return Color.secondary
        case .pending: return Color.secondary.opacity(0.85)
        }
    }

    private func dotBorder(for phase: ShadowPlanPhase) -> Color {
        switch phase.status {
        case .done: return .green
        case .active: return DesignSystem.accent
        case .skipped: return .secondary
        case .pending: return Color.secondary.opacity(0.7)
        }
    }

    // MARK: - Subviews

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "list.bullet.rectangle")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(DesignSystem.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Plan")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(DesignSystem.accent)
                    .textCase(.uppercase)
                Text(plan.goal)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            // Per-card collapse-all toggle. If anything is expanded, the
            // button collapses everything in one click — useful when the user
            // expanded a couple of phases and wants the card compact again.
            if !expandedIDs.isEmpty {
                Button {
                    vmState.shadowPlanExpandedPhaseIDs = []
                } label: {
                    Label("Collapse all", systemImage: "chevron.up.chevron.down")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .help("Collapse every expanded phase")
            }
        }
    }

    private func toolsPanel(for phase: ShadowPlanPhase) -> some View {
        // Two columns: planned tools (what the LLM said it would call) and
        // observed (what actually fired). When both are empty we show a
        // friendly "no tools listed" line so the row never collapses to 0pt.
        let planned = phase.tools
        let observed = phase.observedTools
        let dedupedObserved = observed.filter { !planned.contains($0) }
        return VStack(alignment: .leading, spacing: 8) {
            if planned.isEmpty && dedupedObserved.isEmpty {
                Text("No tools listed for this phase.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            } else {
                if !planned.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Planned")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.secondary)
                            .textCase(.uppercase)
                        toolWrap(tools: planned, color: DesignSystem.accent)
                    }
                }
                if !dedupedObserved.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Also called")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.secondary)
                            .textCase(.uppercase)
                        toolWrap(tools: dedupedObserved, color: .blue)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// Compact, wrapping flow-of-pills layout for a tool list. Uses
    /// `LazyVGrid` with adaptive minimum width so the pills wrap naturally
    /// without having to compute widths by hand.
    private func toolWrap(tools: [String], color: Color) -> some View {
        // BUG FIX: previously `id: \.offset` keyed each pill by its array
        // position. When the planner removed a tool from the middle of a
        // phase, the offsets after the removed entry shifted and SwiftUI
        // animated the WRONG row's transition. Combine the offset with the
        // tool name itself so the id is stable across content changes —
        // duplicate tool names still get unique ids via the offset, and
        // shifting positions don't masquerade as content changes.
        struct PillEntry: Hashable {
            let offset: Int
            let tool: String
        }
        let indexed = tools.enumerated().map { PillEntry(offset: $0.offset, tool: $0.element) }
        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 110, maximum: 240), spacing: 6, alignment: .leading)],
            alignment: .leading,
            spacing: 6
        ) {
            ForEach(indexed, id: \.self) { entry in
                Text(entry.tool)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(color.opacity(0.12))
                    )
                    .overlay(
                        Capsule().strokeBorder(color.opacity(0.35), lineWidth: 0.5)
                    )
            }
        }
    }

    private var footer: some View {
        let total = plan.phases.count
        let done = plan.phases.filter { $0.status == .done }.count
        let active = plan.phases.contains { $0.status == .active }
        let label: String = {
            if done == total { return "All phases complete" }
            if active { return "Phase \(done + 1) of \(total) — running" }
            return "Phase plan ready · \(total) phase\(total == 1 ? "" : "s")"
        }()
        return HStack(spacing: 8) {
            Image(systemName: active ? "hourglass" : (done == total ? "checkmark.seal.fill" : "list.bullet"))
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DesignSystem.accent)
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            Spacer(minLength: 4)
            Button(role: .cancel) {
                vmState.clearShadowPlan()
            } label: {
                Label("Hide", systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderless)
            .foregroundColor(.secondary)
            .help("Dismiss this plan card. Tools continue to run as normal — Plan Mode is a visualization layer only.")
        }
    }
}
