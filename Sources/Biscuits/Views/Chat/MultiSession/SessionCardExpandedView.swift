import SwiftUI

// MARK: - Session Card Expanded View (Phase C)
//
// Inline-expanded view of a single session, rendered at the bottom of the
// chat pane below a still-visible grid. The grid view (`MultiSessionGridView`)
// owns the drag handle that resizes this view's height and the split layout;
// this view itself just renders inside whatever height it's given.
//
// Surfaces from `MULTI_SESSION_PLAN.md` §4:
//   - Header: status pill, title, close-expand (returns to grid), fullscreen.
//   - Body: progress bar + label, full worker conversation timeline with
//     per-message actions/trace, files-edited sheet button, mini-composer
//     scoped to this session.
//
// the project guardrails anti-pattern compliance:
//   #1 Card frame is set by the parent (`SessionCardExpandedView` is mounted
//      inside a sized container by `MultiSessionGridView`). We add belt-and-
//      suspenders `.frame(minHeight: 160)` to defend against a zero-sized
//      parent during drag-handle clamp boundary cases.
//   #2 The recent-output text is plain `Text` — no `.animation(value:)` on
//      streamed text.
//   #3 No `Canvas` / `TimelineView`.
//   #5 Timeline rows render through `MessageBubbleView`, which caps long
//      message bodies internally.
//   #6 Empty timeline state is a single SF Symbol + Text primitive.
//   #7 The outer VStack uses `.frame(maxWidth: .infinity, maxHeight: .infinity)`
//      so the body fills the height the host gives us (otherwise Spacers
//      would collapse against the VStack's intrinsic height, not the
//      parent's).
struct SessionCardExpandedView: View {
    /// The session this view renders. Captured by value (struct); the host
    /// rebinds whenever the manager publishes a change.
    let session: MultiSession
    /// Optional event store for the worker session. When present, assistant
    /// messages expose the same trace affordance as the fullscreen view.
    var eventStore: AgentEventStore?
    /// The pixel height this view should render at. Owned by the parent
    /// (`MultiSessionGridView`) via `manager.expandedHeight` — the parent
    /// passes the clamped value through here so the view doesn't have to
    /// know about the manager's resize state machine.
    let height: CGFloat
    /// Close-expand handler — wired to `manager.expand(nil)`.
    let onClose: () -> Void
    /// Fullscreen handler — wired to `manager.fullscreen(session.id)`.
    let onFullscreen: () -> Void
    /// Cancel-running-turn handler — wired to `manager.cancel(session.id)`.
    /// Visible only while the session is `.running`.
    let onCancel: () -> Void
    /// Dismiss handler — wired to `manager.dismiss(session.id)`. Visible
    /// only when the session is in a terminal state.
    let onDismiss: () -> Void
    /// "Show all" files-edited handler — host opens the sheet for this
    /// session.
    let onShowAllFiles: () -> Void
    /// Send-to-this-session handler — wired to
    /// `manager.sendMessage(text, targetSessionID: session.id)` and reports
    /// the accept/reject back to the mini-composer so it can clear the draft
    /// only on accept.
    let onSend: (String) -> Bool
    /// Bound to this session's draft text in `MultiSessionManager`.
    @Binding var composerDraft: String
    /// Message-level actions scoped to this worker session.
    var onBranch: ((UUID) -> Bool)? = nil
    var onRegenerate: ((UUID) -> Bool)? = nil
    var onEditPrompt: ((UUID) -> Bool)? = nil

    @State private var selectedPane: SessionDetailPane = .transcript

    /// Minimum height the expanded view will accept from the parent. The
    /// drag-handle math in the grid clamps to a wider range, but this floor
    /// protects against a parent passing 0 (which would otherwise collapse
    /// the view to nothing and trip anti-pattern #1).
    private static let minHeight: CGFloat = 160

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.4)
            metadataStrip
            Divider().opacity(0.3)
            detailPane
            .background(DesignSystem.paper.opacity(0.45))
            Divider().opacity(0.4)
            SessionMiniComposerView(
                sessionID: session.id,
                isDisabled: session.status == .running,
                onSend: onSend,
                draft: $composerDraft
            )
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        // Anti-pattern #1 + #7: pin width to fill the parent, and pin height
        // to the value the parent passed (with a `minHeight` floor as belt-
        // and-suspenders).
        .frame(maxWidth: .infinity)
        .frame(height: max(Self.minHeight, height))
        .background(DesignSystem.raised)
        .overlay(
            // Top border that visually separates the expanded panel from
            // the grid above it. Thicker than the inner dividers so the
            // user can see the resize boundary clearly.
            Rectangle()
                .fill(DesignSystem.hairline.opacity(0.5))
                .frame(height: 0.7),
            alignment: .top
        )
    }

    // MARK: - Sub-views

    private var header: some View {
        HStack(spacing: 10) {
            statusPill
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                    .font(DesignSystem.sans(14, weight: .semibold))
                    .foregroundStyle(DesignSystem.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let line = session.currentTaskLine, !line.isEmpty {
                    Text(line)
                        .font(DesignSystem.sans(11))
                        .foregroundStyle(DesignSystem.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            SessionUsagePillView(summary: session.usageSummary)
            Spacer(minLength: 0)
            trailingControls
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var trailingControls: some View {
        HStack(spacing: 6) {
            if session.status == .running {
                Button(action: onCancel) {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.red.opacity(0.8))
                }
                .buttonStyle(.plain)
                .help("Cancel this session's in-flight turn.")
            } else if session.status == .completed || session.status == .failed {
                Button(action: onDismiss) {
                    Image(systemName: "xmark.bin")
                        .font(.system(size: 12))
                        .foregroundStyle(DesignSystem.muted)
                }
                .buttonStyle(.plain)
                .help("Dismiss this session from the grid.")
            }
            // Fullscreen toggle. ⛶ is the plan §4 affordance — uses the
            // SF Symbol that matches macOS Window menu's "Enter Full Screen".
            Button(action: onFullscreen) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 12))
                    .foregroundStyle(DesignSystem.muted)
            }
            .buttonStyle(.plain)
            .help("Take this session fullscreen.")

            // Close-expand. Returns to the grid by clearing
            // `manager.expandedSessionID`.
            Button(action: onClose) {
                Image(systemName: "chevron.down.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(DesignSystem.muted)
            }
            .buttonStyle(.plain)
            .help("Collapse back to the grid.")
        }
    }

    private var statusPill: some View {
        HStack(spacing: 4) {
            Image(systemName: statusSymbol)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(statusColor)
            Text(statusLabel)
                .font(DesignSystem.sans(10, weight: .semibold))
                .foregroundStyle(statusColor)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            Capsule().fill(statusColor.opacity(0.12))
        )
        .overlay(
            Capsule().stroke(statusColor.opacity(0.4), lineWidth: 0.5)
        )
    }

    private var metadataStrip: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("Progress")
                        .font(DesignSystem.sans(10, weight: .semibold))
                        .foregroundStyle(DesignSystem.muted)
                        .textCase(.uppercase)
                    Text("\(Int(session.progress.fraction.clamped01 * 100))%")
                        .font(DesignSystem.sans(11, weight: .medium))
                        .foregroundStyle(DesignSystem.muted)
                    Text(progressLabel)
                        .font(DesignSystem.sans(11))
                        .foregroundStyle(DesignSystem.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                ProgressView(value: session.progress.fraction.clamped01)
                    .progressViewStyle(.linear)
                    .tint(DesignSystem.accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            panePicker

            if !session.filesEdited.isEmpty {
                Button(action: onShowAllFiles) {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                        Text("\(session.filesEdited.count) files")
                            .font(DesignSystem.sans(11, weight: .medium))
                    }
                    .foregroundStyle(DesignSystem.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(DesignSystem.paper.opacity(0.7), in: Capsule())
                    .overlay(
                        Capsule().stroke(DesignSystem.hairline.opacity(0.45), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .help("Open the full list of files edited by this session.")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var detailPane: some View {
        switch selectedPane {
        case .transcript:
            SessionConversationTimelineView(
                session: session,
                eventStore: eventStore,
                horizontalPadding: 2,
                verticalPadding: 8,
                onBranch: onBranch,
                onRegenerate: onRegenerate,
                onEditPrompt: onEditPrompt
            )
        case .audit:
            if let eventStore {
                ConversationAuditTimelineView(
                    eventStore: eventStore,
                    conversationID: session.conversation.id.uuidString
                )
            } else {
                auditUnavailable
            }
        }
    }

    private var panePicker: some View {
        Picker("Session view", selection: $selectedPane) {
            ForEach(SessionDetailPane.allCases) { pane in
                Text(pane.rawValue).tag(pane)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(width: 176)
        .help("Switch between transcript and audit timeline.")
    }

    private var auditUnavailable: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "clock.badge.exclamationmark")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(DesignSystem.muted)
            Text("No audit timeline is available for this session.")
                .font(DesignSystem.sans(12))
                .foregroundStyle(DesignSystem.muted)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Status mapping (mirrors SessionCardView for consistency)

    private var statusSymbol: String {
        switch session.status {
        case .idle:           return "moon.zzz"
        case .running:        return "circle.fill"
        case .awaitingInput:  return "questionmark"
        case .completed:      return "checkmark"
        case .failed:         return "exclamationmark"
        }
    }

    private var statusLabel: String {
        switch session.status {
        case .idle:           return "idle"
        case .running:        return "running"
        case .awaitingInput:  return "awaiting"
        case .completed:      return "done"
        case .failed:         return "failed"
        }
    }

    private var statusColor: Color {
        switch session.status {
        case .idle:           return DesignSystem.muted
        case .running:        return DesignSystem.accent
        case .awaitingInput:  return .orange
        case .completed:      return .green
        case .failed:         return .red
        }
    }

    private var progressLabel: String {
        let label = session.progress.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty { return label }
        switch session.progress.source {
        case .planPhases(let current, let total):
            return "Phase \(current) of \(total)"
        case .toolCount(let used, let cap):
            return "\(used) / \(cap) tool calls"
        case .selfEstimate(let value):
            let pct = Int((value.clamped01) * 100)
            return "\(pct)%"
        }
    }

}

// MARK: - Clamp helper (file-private — kept in lockstep with SessionCardView)

private extension Double {
    /// Clamp into 0...1. Mirrors the extension in `SessionCardView` — both
    /// are file-private so they don't collide at link time; co-locating
    /// them with their callers makes the math explicit at each call site.
    var clamped01: Double { min(max(self, 0), 1) }
}
