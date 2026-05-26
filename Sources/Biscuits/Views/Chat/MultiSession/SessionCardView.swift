import SwiftUI

// MARK: - Session Card View
//
// One card in the Multi-Session grid. Renders the status pill, title,
// progress bar, current-task label, last-output snippet, and "Files edited"
// button described in `MULTI_SESSION_PLAN.md` §4.
//
// the project guardrails anti-pattern compliance (every numbered rule applies here):
//   1. Card frame is set explicitly by the parent grid (`.frame(width:height:)`),
//      so this view never lays out at zero size. We also add a `.frame(minWidth:
//      minHeight:)` floor as belt-and-suspenders.
//   2. Streaming-rate text (the "Last output" snippet) is a plain `Text` —
//      no `.animation(value: text.count)`. The snippet text updates as the
//      conversation message grows; SwiftUI redraws on diff without animation.
//   3. NO `Canvas` / `TimelineView`. The status pill is a static SF Symbol
//      coloured by `MultiSessionStatus`; no per-frame rendering anywhere.
//   4. Snippet is capped at 240 characters BEFORE being handed to `Text(...)`
//      so an unbounded message tail can't blow up TextKit layout. Caps applied
//      to the rendered title (one line + `lineLimit(1)` + `truncationMode(.tail)`)
//      and to the current-task line (single line, same truncation).
//   5. Card content does not mount preview panes or other heavy children
//      inside a thumbnail clip.
//   6. We never forward `manager.objectWillChange` into a parent's
//      `objectWillChange` — the manager is observed directly by the parent
//      `MultiSessionGridView` via `@ObservedObject`.
//
// The host (`MultiSessionGridView`) owns the click action and the "Files
// edited" sheet trigger so this card is a pure leaf.
struct SessionCardView: View {
    /// The session this card renders. Passed by value because `MultiSession`
    /// is a `struct`; the grid view rebuilds on `manager.sessions` change.
    let session: MultiSession
    /// True when this card matches `manager.selectedSessionID` — used to
    /// thicken the border and lift the accent colour so the user can see
    /// which session their next composer send will target.
    let isSelected: Bool
    /// Card-body tap handler. Phase C: wired to expand/collapse the
    /// inline-expanded view (`manager.expand(session.id)` / `expand(nil)`).
    /// Phase B used this for selection; selection is now driven by the
    /// "New session" tile and the expanded view's mini-composer, so this
    /// callback's role narrowed to expand-only.
    let onTap: () -> Void
    /// Files-edited button tap. Phase C: opens the
    /// `SessionFilesEditedSheet` for this session. The button is
    /// embedded inside the card body but its tap MUST NOT propagate up
    /// to the card's `onTap` (which would expand the card instead of
    /// opening the sheet) — we use a `Button` with `.buttonStyle(.plain)`
    /// for that, since `Button` actions consume the tap before the
    /// parent's `.onTapGesture` runs.
    let onShowFiles: () -> Void
    /// Cancel handler — wired by the parent grid to call `manager.cancel(_:)`.
    /// Visible only while the session status is `.running`.
    let onCancel: () -> Void
    /// Dismiss handler — wired by the parent grid to call `manager.dismiss(_:)`.
    /// Visible only when the session is in a terminal state.
    let onDismiss: () -> Void

    /// Max characters of the "Last output" snippet rendered into a `Text`.
    /// Hard cap because the parent message could grow unboundedly during
    /// streaming — anti-pattern #5 forbids unbounded `Text` content.
    private static let snippetCharCap = 240

    /// Pre-rendered snippet, capped to `snippetCharCap` characters. Recomputed
    /// per body call (cheap — a single `prefix` + concat); centralising it
    /// here means there's exactly one place we cap, so the cap can't be
    /// silently dropped by a future refactor.
    private var renderedSnippet: String {
        // The snippet sources from the most recent assistant message text.
        // Empty conversations or tool-only assistant messages produce an
        // empty snippet — the view treats empty as "no output yet" and
        // renders a placeholder line.
        let latestAssistantText = session.conversation.messages
            .reversed()
            .first(where: { $0.role == .assistant && !$0.text.isEmpty })?
            .text ?? ""
        let trimmed = latestAssistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        guard trimmed.count > Self.snippetCharCap else { return trimmed }
        return String(trimmed.prefix(Self.snippetCharCap)) + "…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Status row: pill + title (one line). Cancel/dismiss button
            // pinned to the trailing edge so the click target is consistent
            // across cards of varying width.
            HStack(spacing: 8) {
                statusPill
                Text(session.title)
                    .font(DesignSystem.sans(13, weight: .semibold))
                    .foregroundStyle(DesignSystem.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                SessionUsagePillView(summary: session.usageSummary)
                Spacer(minLength: 0)
                trailingActionButton
            }

            // Progress bar. SwiftUI's plain `ProgressView(value:)` is enough
            // here — it's a single horizontal bar with no animation that
            // could thrash. The label below renders the source description.
            //
            // Phase D visual treatment: tint flips between the gold accent
            // (active runs) and the muted hairline tone (idle / completed /
            // failed runs) so a fully-stretched bar on a `completed` card
            // doesn't shout for attention the way a running gold bar does.
            // The `.muted` tint at fraction=1.0 reads as "done, parked" and
            // matches the dimmed status pill on completed cards.
            ProgressView(value: session.progress.fraction.clamped01)
                .progressViewStyle(.linear)
                .tint(progressBarTint)
                .accessibilityLabel(Text("Session progress"))
                .accessibilityValue(Text(accessibilityProgressValue))

            // Progress label. One line, lineLimit(1) so a long phase
            // description doesn't push the card layout. The progress.label
            // is bounded short upstream by the manager but we still cap
            // visually to be defensive.
            Text(progressLabel)
                .font(DesignSystem.sans(11))
                .foregroundStyle(DesignSystem.muted)
                .lineLimit(1)
                .truncationMode(.tail)

            Divider().opacity(0.4)

            // "Last output" header — kept to a single short label so the
            // snippet below can use the remaining vertical space.
            Text("Last output")
                .font(DesignSystem.sans(10, weight: .semibold))
                .foregroundStyle(DesignSystem.muted)
                .textCase(.uppercase)

            // Snippet — the only place in this card where text length could
            // matter. Capped to 240 chars BEFORE the `Text(...)` per
            // anti-pattern #5. No `.animation(value:)` per anti-pattern #2.
            if renderedSnippet.isEmpty {
                Text("Waiting for first response…")
                    .font(DesignSystem.sans(12))
                    .foregroundStyle(DesignSystem.muted)
                    .italic()
            } else {
                Text(renderedSnippet)
                    .font(DesignSystem.sans(12))
                    .foregroundStyle(DesignSystem.ink.opacity(0.85))
                    .lineLimit(4)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            // "Files edited" button. Phase B renders the count; the sheet
            // that lists the files lands in Phase C — for now the button is
            // a static read-only indicator. Disabled when count is zero.
            filesEditedButton
        }
        // Card frame floor — the grid view sets an explicit `.frame(width:,
        // height:)` outside this body, but the floor here defends against
        // a hypothetical zero-sized frame request (anti-pattern #1).
        .frame(minWidth: 220, minHeight: 180, alignment: .topLeading)
        .padding(12)
        .background(DesignSystem.raised)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    isSelected ? DesignSystem.accent : DesignSystem.hairline.opacity(0.45),
                    lineWidth: isSelected ? 1.5 : 0.7
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
        .help(helpString)
    }

    // MARK: - Sub-views

    /// Status pill — color-coded by `MultiSessionStatus`. Static SF Symbol +
    /// background color; NO `.symbolEffect(.pulse)` here (anti-pattern #3:
    /// even tiny animations multiplied across many cards saturate the main
    /// thread during streaming). A future Phase-C iteration may add a pulse
    /// to the *one* selected card only, gated by `isSelected`.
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

    private var trailingActionButton: some View {
        Group {
            switch session.status {
            case .running:
                Button(action: onCancel) {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.red.opacity(0.8))
                }
                .buttonStyle(.plain)
                .help("Cancel this session's in-flight turn.")
            case .completed, .failed:
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(DesignSystem.muted)
                }
                .buttonStyle(.plain)
                .help("Dismiss this session from the grid.")
            case .idle, .awaitingInput:
                // No trailing action while idle / awaiting input — the user
                // shouldn't be cancelling an un-started session, and dismiss
                // is reserved for terminal states only (see
                // `MultiSessionManager.dismiss`).
                EmptyView()
            }
        }
    }

    private var filesEditedButton: some View {
        let count = session.filesEdited.count
        // Phase C: when the session has any edits, the button opens the
        // files-edited sheet via `onShowFiles`. The wrapping `Button` is
        // important — without it the tap would bubble up to the card's
        // `.onTapGesture { onTap() }` and the user would get expand
        // instead of the sheet. `Button` actions consume the tap before
        // the parent gesture sees it; plain HStack + `.onTapGesture`
        // would NOT prevent propagation here because both the card and
        // the inner gesture sit in the same recognition stack.
        //
        // When the count is zero we leave the button disabled (no point
        // opening an empty sheet) and let the tap fall through to the
        // card's expand handler.
        return Button(action: {
            if count > 0 {
                onShowFiles()
            } else {
                // Empty: the host's `onTap` is the right behaviour
                // (expand the card so the user can see what's going on).
                onTap()
            }
        }) {
            HStack(spacing: 4) {
                Image(systemName: "doc.text")
                    .font(.system(size: 10))
                Text(count == 1 ? "1 file edited" : "\(count) files edited")
                    .font(DesignSystem.sans(11))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(count == 0 ? DesignSystem.muted : DesignSystem.ink)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(DesignSystem.paper.opacity(count == 0 ? 0.0 : 0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(DesignSystem.hairline.opacity(0.45), lineWidth: 0.5)
            )
            .opacity(count == 0 ? 0.5 : 1.0)
        }
        .buttonStyle(.plain)
        .help(count == 0
              ? "No files edited yet by this session."
              : "Open the list of files edited by this session.")
    }

    // MARK: - Status mapping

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

    /// Phase D: tint colour for the progress bar.
    /// - `.running` → gold accent (the bar is actively climbing; user
    ///   attention is welcome).
    /// - everything else → muted hairline tone (idle bars and finished bars
    ///   read as ambient state, not a "look here" cue).
    private var progressBarTint: Color {
        switch session.status {
        case .running:
            return DesignSystem.accent
        case .idle, .awaitingInput, .completed, .failed:
            return DesignSystem.muted.opacity(0.6)
        }
    }

    /// Phase D: VoiceOver value for the progress bar — reports the rounded
    /// integer percentage so screen-reader users hear "47 percent complete"
    /// rather than "0.467 progress". Sources the label from the
    /// already-clamped fraction so a malformed agent self-estimate can't
    /// produce "150 percent complete".
    private var accessibilityProgressValue: String {
        let pct = Int((session.progress.fraction.clamped01 * 100).rounded())
        return "\(pct) percent complete"
    }

    private var progressLabel: String {
        let label = session.progress.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty {
            return label
        }
        // Fall back to a synthesized label based on the source so the row
        // never renders empty. The hard cap is enforced upstream; this is
        // a tiny synthesized string.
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

    private var helpString: String {
        let suffix: String
        switch session.status {
        case .idle:           suffix = "Idle"
        case .running:        suffix = "Running"
        case .awaitingInput:  suffix = "Awaiting input"
        case .completed:      suffix = "Completed"
        case .failed:         suffix = "Failed"
        }
        return "\(session.title) — \(suffix). Tap to target this session with your next message."
    }
}

// MARK: - Clamp helper

private extension Double {
    /// Clamp into 0...1. Used by `ProgressView(value:)` and the percentage
    /// renderer so a malformed `progress.fraction` (e.g. an agent reporting
    /// 1.5 from a self-estimate) still renders sensibly.
    var clamped01: Double { min(max(self, 0), 1) }
}
