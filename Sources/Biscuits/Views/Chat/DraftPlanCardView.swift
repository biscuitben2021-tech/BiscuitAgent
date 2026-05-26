import SwiftUI

// MARK: - Draft Mode Card (chat)
//
// Inline review card for Draft Mode. The agent has queued mutating tool calls
// into a `DraftRun` instead of executing them; this card lets the user walk
// the phases and approve / reject each one. Approval replays the queued
// calls through the router via `DraftExecutor` (bypassing the permission
// matrix because the user just approved them right here); rejection wakes
// the agent for ONE redraft turn so it can propose replacements.
//
// Structural template: `ShadowPlanCardView` (Plan Mode's chat card). Same
// vertical phase list, per-row independent expand, header / footer rows.
// What differs:
//   - Status palette is approval-flow specific (pending = grey, approved /
//     completed = green, rejected / failed = red, executing = blue with
//     rotating gear, skipped = muted).
//   - Each row has Approve / Reject buttons when `.pending`.
//   - Each row's expanded body shows the queued `DraftToolCall`s with
//     argument summaries (capped at 80 chars per row, full args in a
//     popover) and result previews (capped at 16384 chars per
//     the project guardrails anti-pattern #5).
//   - Header carries an actions menu (Discard / Approve all / Reject all).
//
// Anti-pattern compliance (the project guardrails):
//   #2: NO `.animation(value:)` on any Text whose binding updates per-token.
//       The draft mutates as the agent emits queued calls, so binding an
//       animation to phase / tool counts would queue an implicit animation
//       per-token in the source stream.
//   #3: NO per-row `TimelineView` / `Canvas`. The executing-row "gear"
//       animation lives in `ExecutingGearGlyph` and is driven by a LOCAL
//       `@State rotated` flipped exactly once on `.onAppear`, with the
//       repeat handled by `.animation(...repeatForever)`. No publisher
//       binding, no timer. The animation only exists while a phase is
//       `.executing` — the parent `switch` swaps the view out for a
//       static glyph on any other status.
//   #5: Every `Text(longString)` is capped before render. Tool arguments
//       per row are truncated at 80 chars; result previews at 16384 chars.
//   #6: The card never renders a child that can silently fail. When
//       `vmState.currentDraftRun == nil` we return `EmptyView()`; the rest
//       of the body uses SwiftUI primitives plus the existing
//       `DesignSystem` color tokens.
//   #9: Tool-result previews live inside a per-row `DisclosureGroup` — they
//       are NOT mounted as a heavy preview pane. Plain `Text` with the cap.

struct DraftPlanCardView: View {
    @ObservedObject var vmState: VMState
    // BUG FIX (anti-pattern #4): the card only calls action methods on
    // ChatViewModel — it never reads a @Published property of it. Holding
    // the view model as a plain reference (NOT `@ObservedObject`) is what
    // prevents this view from re-rendering on every streaming-text tick.
    // `ChatViewModel.objectWillChange` fires per token via `streamingText`;
    // observing it from a card whose only dependency is `vmState`'s
    // throttled `currentDraftRun` would force a body rebuild at ~40 Hz
    // during a streaming turn.
    let viewModel: ChatViewModel

    /// Per-row expand state. Local to the card — the desktop overlay
    /// (if/when added) can wire to a `vmState.draftExpandedPhaseIDs` set
    /// later without disturbing the chat surface.
    @State private var expandedPhaseIDs: Set<UUID> = []

    /// Identifier wrapper so `.sheet(item:)` re-presents on every reject
    /// click. The phase id is captured at sheet-open so the submit handler
    /// targets the right phase even if the run mutates underneath.
    private struct PendingRejection: Identifiable, Equatable {
        let id: UUID
    }
    @State private var pendingRejection: PendingRejection?

    /// In-flight per-phase action tracker. Disables Approve/Reject buttons on
    /// a phase whose `approve`/`reject` call is still running so a
    /// double-click cannot queue a duplicate coordinator call. Cleared in
    /// the awaiting `Task`'s defer so the buttons re-enable whether the
    /// action succeeded or threw.
    @State private var inFlightPhases: Set<UUID> = []

    /// In-flight tracker for the bulk "Approve All" menu action. Same
    /// motivation as `inFlightPhases` — prevents double-submit while the
    /// `approveAll()` call is walking the queue.
    @State private var bulkApprovalInFlight: Bool = false

    var body: some View {
        // Anti-pattern #6 guard: render nothing when no draft is present.
        // Returning `EmptyView()` keeps the parent VStack collapse-clean
        // (no padding leaks) and matches the gating the call site does on
        // `vmState.currentDraftRun != nil`.
        if let run = vmState.currentDraftRun {
            cardBody(for: run)
        } else {
            EmptyView()
        }
    }

    @ViewBuilder
    private func cardBody(for run: DraftRun) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            header(for: run)
            Divider().opacity(0.4)
            phaseList(for: run)
            Divider().opacity(0.4)
            footer(for: run)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DesignSystem.accent.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    DesignSystem.accent.opacity(0.45),
                    style: StrokeStyle(lineWidth: 1, dash: [4])
                )
        )
        .sheet(item: $pendingRejection) { rej in
            RejectFeedbackSheet(
                phaseName: phaseName(for: rej.id, in: run),
                onSubmit: { feedback in
                    let target = rej.id
                    pendingRejection = nil
                    // BUG FIX (async race): mark the phase in-flight so the
                    // Approve / Reject buttons on this row disable until
                    // the coordinator finishes. A second sheet open + submit
                    // before the first completes is gated by the row's
                    // disabled state, which also disables Reject.
                    inFlightPhases.insert(target)
                    Task {
                        defer { inFlightPhases.remove(target) }
                        await viewModel.rejectDraftPhase(target, feedback: feedback)
                    }
                },
                onCancel: { pendingRejection = nil }
            )
        }
    }

    // MARK: - Header

    private func header(for run: DraftRun) -> some View {
        let summary = phaseSummary(for: run)
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(DesignSystem.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Draft Mode — \(statusDisplay(run.status))")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(DesignSystem.accent)
                    .textCase(.uppercase)
                Text(summary)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            actionsMenu(for: run)
        }
    }

    /// Compact summary line. Counts pending / approved / rejected so the
    /// user sees the shape of the review at a glance. Static text — no
    /// `.animation(value:)`, anti-pattern #2 safe.
    private func phaseSummary(for run: DraftRun) -> String {
        let total = run.phases.count
        let approved = run.phases.filter { $0.status == .approved || $0.status == .completed }.count
        let rejected = run.phases.filter { $0.status == .rejected }.count
        let pending = run.phases.filter { $0.status == .pending }.count
        let pieces = [
            "\(total) phase\(total == 1 ? "" : "s")",
            approved > 0 ? "\(approved) approved" : nil,
            rejected > 0 ? "\(rejected) rejected" : nil,
            pending > 0 && approved == 0 && rejected == 0 ? nil : (pending > 0 ? "\(pending) pending" : nil)
        ].compactMap { $0 }
        return pieces.joined(separator: " · ")
    }

    private func actionsMenu(for run: DraftRun) -> some View {
        let anyPending = run.phases.contains { $0.status == .pending }
        let anyPerPhaseInFlight = !inFlightPhases.isEmpty
        return Menu {
            Button {
                // BUG FIX (async race): gate the bulk approve through a
                // local flag so a double-click cannot queue two parallel
                // `approveAll()` walks. The flag also disables Approve /
                // Reject on each phase row while the bulk walk is running.
                guard !bulkApprovalInFlight else { return }
                bulkApprovalInFlight = true
                Task {
                    defer { bulkApprovalInFlight = false }
                    await viewModel.approveAllDraftPhases()
                }
            } label: {
                Label("Approve All Pending", systemImage: "checkmark.circle.fill")
            }
            .disabled(!anyPending || bulkApprovalInFlight || anyPerPhaseInFlight)

            Button(role: .destructive) {
                viewModel.rejectAllDraftPhases()
            } label: {
                Label("Reject All Pending", systemImage: "xmark.circle.fill")
            }
            .disabled(!anyPending || bulkApprovalInFlight)

            Divider()

            Button(role: .destructive) {
                viewModel.discardCurrentDraft()
            } label: {
                Label("Discard Draft", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Draft actions — approve all, reject all, or discard the draft.")
    }

    // MARK: - Phase list

    private func phaseList(for run: DraftRun) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if run.phases.isEmpty {
                Text("No phases queued yet.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 6)
            } else {
                ForEach(Array(run.phases.enumerated()), id: \.element.id) { idx, phase in
                    phaseRow(for: phase, index: idx)
                    if idx < run.phases.count - 1 {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.15))
                            .frame(height: 0.5)
                            .padding(.horizontal, 4)
                    }
                }
            }
        }
    }

    /// One phase row. Tappable header toggles expand for THIS phase only.
    /// Approve / Reject buttons appear in the expanded body when the phase
    /// is `.pending`; for terminal statuses we render status-specific
    /// supplementary text instead.
    private func phaseRow(for phase: DraftPhase, index: Int) -> some View {
        let expanded = expandedPhaseIDs.contains(phase.id)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                phaseGlyph(for: phase)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    // BUG FIX (anti-pattern #5): cap LLM-emitted phase.name
                    // before render. `lineLimit(2) + fixedSize(vertical:)`
                    // still forces TextKit to measure the full string to
                    // find the truncation point; capping first bounds the
                    // measurement cost to a known O(N≤200).
                    Text(phase.name.isEmpty
                         ? "Phase \(index + 1)"
                         : Self.cap(phase.name, at: 200))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                    if !phase.summary.isEmpty {
                        // BUG FIX (anti-pattern #5): same as phase.name —
                        // phase.summary is LLM-emitted and could be
                        // arbitrarily long. Cap before render.
                        Text(Self.cap(phase.summary, at: 512))
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 8)
                toolCountChip(count: phase.toolCalls.count)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
                    .padding(.leading, 2)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(rowBackground(for: phase))
            )
            .contentShape(Rectangle())
            .onTapGesture { toggleExpand(phase.id) }

            if expanded {
                phaseBody(for: phase)
                    .padding(.leading, 38)
                    .padding(.trailing, 8)
                    .padding(.bottom, 8)
                    .padding(.top, 2)
            }
        }
    }

    /// Status glyph + colour. The rotating gear is delegated to
    /// `ExecutingGearGlyph`, which drives the rotation off LOCAL
    /// `@State` rather than `vmState.currentDraftRun` — anti-pattern #3
    /// safe (no `TimelineView`, no per-token animation rebind). The
    /// animation only runs when the row is actually mounted with
    /// `.executing` status; transitioning to any other status replaces
    /// the view, killing the animation.
    @ViewBuilder
    private func phaseGlyph(for phase: DraftPhase) -> some View {
        switch phase.status {
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(.secondary)
        case .approved, .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(.green)
        case .rejected, .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(.red)
        case .executing:
            ExecutingGearGlyph()
        case .skipped:
            Image(systemName: "arrow.uturn.backward.circle")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(.secondary)
        }
    }

    private func toolCountChip(count: Int) -> some View {
        Text(count == 1 ? "1 tool" : "\(count) tools")
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(Color.secondary.opacity(0.12))
            )
    }

    /// Subtle tint band — keeps the row's status readable at a glance
    /// without competing with the per-phase glyph. Pending rows stay
    /// neutral so the user sees them as the "actionable" rows.
    private func rowBackground(for phase: DraftPhase) -> Color {
        switch phase.status {
        case .pending: return Color.clear
        case .approved, .completed: return Color.green.opacity(0.06)
        case .rejected, .failed: return Color.red.opacity(0.06)
        case .executing: return Color.blue.opacity(0.06)
        case .skipped: return Color.secondary.opacity(0.05)
        }
    }

    /// Expanded body. Three sections:
    ///   1. Tool-call list (always shown when present)
    ///   2. Status-specific supplementary text (feedback / error)
    ///   3. Action buttons (only when `.pending`)
    @ViewBuilder
    private func phaseBody(for phase: DraftPhase) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !phase.toolCalls.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Queued Tool Calls")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                        .textCase(.uppercase)
                    ForEach(phase.toolCalls) { call in
                        toolCallRow(call: call)
                    }
                }
            }

            // Status-specific supplementary text. The 1024-char cap on the
            // error message matches the cap the coordinator's wake flow
            // uses when it injects the synthetic body so the surfaces
            // agree on the truncation point.
            if phase.status == .rejected, let feedback = phase.userFeedback, !feedback.isEmpty {
                feedbackBlock(label: "Your feedback", text: feedback, accent: .red, cap: 1024)
            }
            if phase.status == .failed, let err = phase.errorMessage, !err.isEmpty {
                feedbackBlock(label: "Error", text: err, accent: .red, cap: 1024)
            }

            if phase.status == .pending {
                approvalButtons(for: phase)
            }
        }
    }

    private func toolCallRow(call: DraftToolCall) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: toolIcon(for: call.name))
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                // BUG FIX (anti-pattern #5): `call.name` flows from the LLM
                // straight into `DraftToolCall.name` (AssistantToolRouter line
                // 1170). Real tool names are short, but a malformed LLM call
                // could store an arbitrarily long name. Cap defensively.
                Text(Self.cap(call.name, at: 128))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if !call.arguments.isEmpty {
                    ArgsPreviewButton(call: call)
                }
            }
            // Argument summary. Cap at 80 chars per the row spec — full
            // args are reachable via the ArgsPreviewButton popover.
            let summary = argumentSummary(for: call)
            if !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            // Result preview disclosure. Only present when the call has
            // been executed (i.e. `result != nil`). The body is capped at
            // 16384 chars per the project guardrails anti-pattern #5 with a suffix
            // hint so the user can copy from the full args popover if
            // needed.
            if let result = call.result {
                ResultDisclosure(result: result)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.secondary.opacity(0.06))
        )
    }

    /// First-line summary of arguments. Picks the most descriptive
    /// argument value (path / command / query / url / text) and renders
    /// it as `key: value`. Falls back to a compact `{k1: v1, k2: v2}` if
    /// no obvious "primary" arg exists.
    ///
    /// BUG FIX (memory): cap `v.description` BEFORE concatenation so a
    /// `files_write` with a 50 MB `content` argument doesn't allocate a
    /// 50 MB temporary string only to take its 80-char prefix. The
    /// row cap is 80, so 200 chars per value is more than enough budget.
    private func argumentSummary(for call: DraftToolCall) -> String {
        if call.arguments.isEmpty { return "" }
        let priority = ["path", "command", "query", "url", "text", "content", "code", "name"]
        for key in priority {
            if let v = call.arguments[key] {
                let raw = "\(key): \(Self.cap(v.description, at: 200))"
                return Self.cap(raw, at: 80)
            }
        }
        let pieces = call.arguments
            .sorted(by: { $0.key < $1.key })
            .prefix(2)
            .map { "\($0.key): \(Self.cap($0.value.description, at: 200))" }
            .joined(separator: ", ")
        return Self.cap(pieces, at: 80)
    }

    /// Approval row. Reject opens the feedback sheet so the user can
    /// either skip with no feedback or submit a typed reason. Long-press
    /// on Reject opens the sheet directly; a plain click sends a
    /// no-feedback rejection (the feedback sheet still pops though, so
    /// the user can change their mind — see RejectFeedbackSheet).
    ///
    /// BUG FIX (async race): both buttons disable while a per-phase action
    /// is in-flight so a double-click cannot queue a duplicate coordinator
    /// call. The bulk-approval gate also disables them while the menu's
    /// "Approve All" walk is running.
    private func approvalButtons(for phase: DraftPhase) -> some View {
        let busy = inFlightPhases.contains(phase.id) || bulkApprovalInFlight
        return HStack(spacing: 8) {
            Spacer(minLength: 0)
            Button {
                let id = phase.id
                inFlightPhases.insert(id)
                Task {
                    defer { inFlightPhases.remove(id) }
                    await viewModel.approveDraftPhase(id)
                }
            } label: {
                Label("Approve", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(.green)
            .disabled(busy)
            .help("Run every queued tool call in this phase. The agent stays asleep unless a call fails.")

            Button {
                pendingRejection = PendingRejection(id: phase.id)
            } label: {
                Label("Reject", systemImage: "xmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(.red)
            .disabled(busy)
            .help("Skip this phase. Opens a feedback sheet so you can tell the agent what to redraft.")
        }
    }

    /// Coloured feedback block — used for both rejection feedback and
    /// failure error messages. Caps the rendered text per anti-pattern #5.
    private func feedbackBlock(label: String, text: String, accent: Color, cap: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(accent)
            Text(Self.cap(text, at: cap))
                .font(.system(size: 11))
                .foregroundColor(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(accent.opacity(0.08))
        )
    }

    // MARK: - Footer

    private func footer(for run: DraftRun) -> some View {
        let pending = run.phases.filter { $0.status == .pending }
        let totalQueuedTools = pending.reduce(0) { $0 + $1.toolCalls.count }
        let label: String = {
            switch run.status {
            case .drafting:
                return "Agent is still drafting…"
            case .awaitingReview:
                if pending.isEmpty {
                    return "Every phase has been reviewed."
                }
                let toolsClause = "\(totalQueuedTools) mutating tool call\(totalQueuedTools == 1 ? "" : "s")"
                let phaseClause = "\(pending.count) phase\(pending.count == 1 ? "" : "s")"
                return "\(toolsClause) across \(phaseClause) · Approving will execute in order"
            case .executing:
                return "Executing — running approved tool calls"
            case .completed:
                return "All approved phases ran"
            case .failed:
                return "Execution failed — the agent has been woken to redraft"
            case .discarded:
                return "Draft discarded"
            }
        }()
        let icon: String = {
            switch run.status {
            case .drafting, .awaitingReview: return "hourglass"
            case .executing: return "play.circle"
            case .completed: return "checkmark.seal.fill"
            case .failed: return "exclamationmark.triangle.fill"
            case .discarded: return "trash"
            }
        }()
        return HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DesignSystem.accent)
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
        }
    }

    // MARK: - Helpers

    private func toggleExpand(_ id: UUID) {
        if expandedPhaseIDs.contains(id) {
            expandedPhaseIDs.remove(id)
        } else {
            expandedPhaseIDs.insert(id)
        }
    }

    private func phaseName(for id: UUID, in run: DraftRun) -> String {
        run.phases.first(where: { $0.id == id })?.name ?? "this phase"
    }

    private func statusDisplay(_ status: DraftRunStatus) -> String {
        switch status {
        case .drafting: return "Drafting"
        case .awaitingReview: return "Awaiting review"
        case .executing: return "Executing"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .discarded: return "Discarded"
        }
    }

    private func toolIcon(for name: String) -> String {
        // Best-effort SF Symbol mapping by tool prefix. Not exhaustive —
        // covers the mutating tools Draft Mode actually queues (files_*,
        // code_*, terminal_*, etc.). Unknown tools get a neutral wrench.
        if name.hasPrefix("files_") { return "doc.text" }
        if name.hasPrefix("code_") || name.hasPrefix("ide_") { return "square.and.pencil" }
        if name.hasPrefix("terminal_") { return "terminal" }
        if name.hasPrefix("db_") { return "tablecells" }
        if name.hasPrefix("notes_") { return "note.text" }
        if name.hasPrefix("browser_") || name.hasPrefix("browseruse_") { return "globe" }
        if name.hasPrefix("archive_") { return "archivebox" }
        if name.hasPrefix("pdf_") { return "doc.richtext" }
        if name.hasPrefix("document_") { return "doc.badge.plus" }
        if name.hasPrefix("image_") { return "photo" }
        if name.hasPrefix("audio_") { return "waveform" }
        if name.hasPrefix("host_") { return "macwindow" }
        if name.hasPrefix("credentials_") { return "key.fill" }
        return "wrench"
    }

    /// Static cap helper used by every place that renders a user- or
    /// agent-emitted string. Adds a truncation suffix when capping so the
    /// reader knows there's more.
    static func cap(_ s: String, at limit: Int) -> String {
        guard s.count > limit else { return s }
        return String(s.prefix(limit)) + "…"
    }

    static let resultCap = 16_384
}

// MARK: - ArgsPreviewButton (popover)

/// "more" button that surfaces the full args JSON in a popover. Kept as a
/// separate view so its `@State private var isPresented` lives below
/// `DraftPlanCardView` — popping the popover doesn't churn the parent's
/// expanded-set state.
private struct ArgsPreviewButton: View {
    let call: DraftToolCall
    @State private var isPresented: Bool = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Text("more")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
                .underline()
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                // BUG FIX (anti-pattern #5): same as the row — cap LLM-
                // emitted `call.name` before render.
                Text(DraftPlanCardView.cap(call.name, at: 128))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Divider()
                ScrollView {
                    Text(prettyJSON(for: call.arguments))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 4)
                }
            }
            .padding(12)
            .frame(width: 360, height: 240)
        }
        .help("Show the full argument payload")
    }

    /// Pretty-print arguments for the popover. Caps at 16384 chars per
    /// anti-pattern #5 so a giant `content: <whole file>` doesn't stall
    /// the popover layout.
    private func prettyJSON(for args: [String: ToolValue]) -> String {
        // Build a Foundation-compatible dictionary, then run through
        // JSONSerialization with .prettyPrinted. ToolValue.jsonObject
        // already returns Any-compatible payloads.
        let dict: [String: Any] = args.mapValues { $0.jsonObject }
        let data: Data?
        do {
            data = try JSONSerialization.data(
                withJSONObject: dict,
                options: [.prettyPrinted, .sortedKeys]
            )
        } catch {
            data = nil
        }
        let raw: String = {
            if let data = data, let s = String(data: data, encoding: .utf8) { return s }
            return args
                .sorted(by: { $0.key < $1.key })
                .map { "\($0.key): \($0.value.description)" }
                .joined(separator: "\n")
        }()
        let cap = DraftPlanCardView.resultCap
        if raw.count <= cap { return raw }
        return String(raw.prefix(cap)) + "\n\n[Truncated — use Copy for full]"
    }
}

// MARK: - ResultDisclosure

/// Per-call result disclosure. Collapsed by default so the row stays
/// compact; expanded body shows the result content capped at the card's
/// `resultCap` per the project guardrails anti-pattern #5.
private struct ResultDisclosure: View {
    let result: ToolResultPayload
    @State private var expanded: Bool = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 4) {
                let raw = result.content
                let rendered = raw.count <= DraftPlanCardView.resultCap
                    ? raw
                    : String(raw.prefix(DraftPlanCardView.resultCap)) + "\n\n[Truncated — use Copy for full]"
                Text(rendered)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(result.isError ? .red : .primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: result.isError ? "exclamationmark.circle" : "checkmark.circle")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(result.isError ? .red : .green)
                Text(result.isError ? "Result (error)" : "Result")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
            }
        }
        .accentColor(.secondary)
    }
}

// MARK: - RejectFeedbackSheet

/// Sheet that opens when the user taps Reject. Two paths out:
///   1. "Skip with no feedback" — submits with `feedback = nil`. The
///      agent's wake message says "no specific reason given".
///   2. "Submit rejection" — uses the typed feedback. Trim guards make
///      empty submissions equivalent to skip-with-no-feedback.
private struct RejectFeedbackSheet: View {
    let phaseName: String
    let onSubmit: (String?) -> Void
    let onCancel: () -> Void
    @State private var feedback: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundColor(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reject phase")
                        .font(.headline)
                    // BUG FIX (anti-pattern #5): cap LLM-emitted phase name
                    // before render. `lineLimit(1)` still measures the full
                    // string to find the truncation point.
                    Text(DraftPlanCardView.cap(phaseName, at: 200))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer()
            }
            Text("Tell the agent what to do differently. Empty feedback is fine — the agent will just redraft from scratch.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $feedback)
                .font(.system(size: 12))
                .frame(minHeight: 100)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 0.5)
                )

            HStack(spacing: 8) {
                Button(role: .cancel) {
                    onCancel()
                } label: {
                    Text("Cancel")
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    onSubmit(nil)
                } label: {
                    Label("Skip with no feedback", systemImage: "forward.fill")
                }
                .help("Reject without telling the agent why. It'll redraft from scratch.")
                Button {
                    let trimmed = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
                    onSubmit(trimmed.isEmpty ? nil : trimmed)
                } label: {
                    Label("Submit rejection", systemImage: "paperplane.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 440)
    }
}

// MARK: - ExecutingGearGlyph

/// Rotating gear used as the phase-status glyph for `.executing` rows.
///
/// Anti-pattern #3 compliance: the rotation is driven by a LOCAL `@State`
/// (`rotated`) that flips exactly once on view appear. The
/// `.animation(.linear.repeatForever, value: rotated)` modifier then
/// repeats the single 0° -> 360° transition. We are NOT mounting a
/// `TimelineView` or `Canvas`, NOT keying the animation off `vmState`'s
/// streaming-rate publishers, and the animation lives ONLY for as long
/// as a phase is `.executing` (the parent's `switch` swaps the view out
/// for a static glyph the moment the status changes).
private struct ExecutingGearGlyph: View {
    @State private var rotated: Bool = false

    var body: some View {
        Image(systemName: "gear")
            .font(.system(size: 16, weight: .medium))
            .foregroundColor(.blue)
            .rotationEffect(.degrees(rotated ? 360 : 0))
            .animation(
                .linear(duration: 1.4).repeatForever(autoreverses: false),
                value: rotated
            )
            .onAppear {
                // Flip the state once after mount so the
                // repeatForever animation has a value transition to
                // run against. The animation runs purely on the
                // rendering pipeline from here — no further state
                // changes, no further publishers, no timer.
                rotated = true
            }
    }
}

// MARK: - DraftResumeBannerView

/// Non-modal banner shown above the chat message scroll when a previously
/// persisted draft is loaded in `.awaitingReview` state (e.g. after a chat
/// switch or app relaunch). Two outs:
///
///   - Resume — dismisses the banner. The draft card below becomes the
///     user's review surface.
///   - Discard — drops the draft + closes the banner.
///
/// Chrome modelled on `CompactionBannerView` for visual consistency with
/// the chat's existing banner pattern.
struct DraftResumeBannerView: View {
    let phaseCount: Int
    let onResume: () -> Void
    let onDiscard: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(DesignSystem.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("A pending draft is awaiting review")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.primary)
                Text("\(phaseCount) phase\(phaseCount == 1 ? "" : "s") queued — approve or reject below.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Button {
                onResume()
            } label: {
                Label("Resume", systemImage: "arrow.uturn.right")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(DesignSystem.accent)
            .help("Close this banner and review the queued phases below.")

            Button(role: .destructive) {
                onDiscard()
            } label: {
                Label("Discard", systemImage: "trash")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Drop the draft and close this banner.")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DesignSystem.accent.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(DesignSystem.accent.opacity(0.35), lineWidth: 0.5)
        )
    }
}

