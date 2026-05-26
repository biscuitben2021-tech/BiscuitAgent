import SwiftUI

// MARK: - Session Card Fullscreen View (Phase C)
//
// Takes over the entire chat pane when `MultiSessionManager.fullscreenSessionID
// != nil`. Renders the full `MessageBubbleView` timeline for the session's
// `Conversation` plus a focused header (back button, title, status pill,
// progress) and a footer mini-composer that targets only this session.
//
// This view does NOT mount the main chat composer — re-mounting it would
// double-instantiate state (`@State` for slash menus, staged attachments,
// etc.). Instead we use `SessionMiniComposerView`, which is the same
// composer the inline-expanded view uses; that keeps the per-session
// composer state machine consistent across expand and fullscreen.
//
// the project guardrails anti-pattern compliance:
//   #1 Outer container has `.frame(maxWidth: .infinity, maxHeight: .infinity)`
//      so it claims the full pane regardless of how the host laid it out.
//   #2 The streaming-rate text inside `MessageBubbleView` is governed by
//      that view's own anti-pattern compliance — no extra animation here.
//   #3 No `Canvas` / `TimelineView`.
//   #5 `MessageBubbleView` caps long bodies internally (the existing
//      anti-pattern #5 fix in that view caps at 64 KB).
//   #6 No empty state needed — when the conversation is empty we render
//      a single SF Symbol + Text primitive.
//   #7 The outer VStack is pinned with `.frame(maxWidth: .infinity, maxHeight:
//      .infinity)`; Spacer behaviour would otherwise collapse the layout.
struct SessionCardFullscreenView: View {
    /// The session this view fully displays. Captured by value; the host
    /// rebinds when the manager publishes a change.
    let session: MultiSession
    /// Optional event store. Forwarded to `MessageBubbleView` so trace
    /// drill-down works the same as in the main chat. `nil` means the
    /// per-session service didn't get an event store wired — fine, the
    /// bubble still renders without the trace affordance.
    var eventStore: AgentEventStore?
    /// Back handler — host calls `manager.fullscreen(nil)`. The host
    /// decides whether to return to the grid or to the inline-expanded
    /// view based on where the user came from (`expandedSessionID` will
    /// still be non-nil if they came via expand → fullscreen).
    let onBack: () -> Void
    /// Cancel-running-turn handler — wired to `manager.cancel(session.id)`.
    let onCancel: () -> Void
    /// Dismiss handler — wired to `manager.dismiss(session.id)`.
    let onDismiss: () -> Void
    /// Send handler — wired to
    /// `manager.sendMessage(text, targetSessionID: session.id)`.
    let onSend: (String) -> Bool
    /// Bound to this session's draft text in `MultiSessionManager`.
    @Binding var composerDraft: String
    /// Message-level actions. These are per-session callbacks; wiring them
    /// to the main chat view-model would slice or branch the wrong
    /// conversation while Multi-Session Mode is active.
    var onBranch: ((UUID) -> Bool)? = nil
    var onRegenerate: ((UUID) -> Bool)? = nil
    var onEditPrompt: ((UUID) -> Bool)? = nil

    @State private var selectedPane: SessionDetailPane = .transcript

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            timeline
            Divider()
            footerComposer
        }
        // Anti-pattern #1 + #7: fully fill the host area so the back/header
        // pins to the top and the composer pins to the bottom rather than
        // settling at the VStack's intrinsic height.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignSystem.paper)
    }

    // MARK: - Sub-views

    private var header: some View {
        HStack(spacing: 10) {
            Button(action: onBack) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Back")
                        .font(DesignSystem.sans(12, weight: .medium))
                }
                .foregroundStyle(DesignSystem.accent)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(DesignSystem.raised, in: Capsule())
                .overlay(
                    Capsule().stroke(DesignSystem.hairline.opacity(0.45), lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)
            .help("Return to the grid or the inline-expanded view.")
            .keyboardShortcut(.escape, modifiers: [])

            statusPill

            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                    .font(DesignSystem.sans(15, weight: .semibold))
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

            Spacer(minLength: 0)

            panePicker

            SessionUsagePillView(summary: session.usageSummary)

            // Progress mini-bar — narrower than the expanded view's bar so
            // it fits next to the title without dominating.
            VStack(alignment: .trailing, spacing: 2) {
                ProgressView(value: session.progress.fraction.clamped01)
                    .progressViewStyle(.linear)
                    .tint(DesignSystem.accent)
                    .frame(width: 140)
                Text(progressLabel)
                    .font(DesignSystem.sans(10))
                    .foregroundStyle(DesignSystem.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if session.status == .running {
                Button(action: onCancel) {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.red.opacity(0.8))
                }
                .buttonStyle(.plain)
                .help("Cancel this session's in-flight turn.")
            } else if session.status == .completed || session.status == .failed {
                Button(action: onDismiss) {
                    Image(systemName: "xmark.bin")
                        .font(.system(size: 13))
                        .foregroundStyle(DesignSystem.muted)
                }
                .buttonStyle(.plain)
                .help("Dismiss this session.")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(DesignSystem.raised)
    }

    private var timeline: some View {
        Group {
            switch selectedPane {
            case .transcript:
                SessionConversationTimelineView(
                    session: session,
                    eventStore: eventStore,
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
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(DesignSystem.muted)
            Text("No audit timeline is available for this session.")
                .font(DesignSystem.sans(12))
                .foregroundStyle(DesignSystem.muted)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerComposer: some View {
        SessionMiniComposerView(
            sessionID: session.id,
            isDisabled: session.status == .running,
            onSend: onSend,
            draft: $composerDraft
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(DesignSystem.raised)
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

    // MARK: - Derived values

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

// MARK: - Clamp helper (file-private — see SessionCardExpandedView)

private extension Double {
    /// Clamp into 0...1. Same shape as the file-private extension in
    /// `SessionCardExpandedView` and `SessionCardView`.
    var clamped01: Double { min(max(self, 0), 1) }
}
