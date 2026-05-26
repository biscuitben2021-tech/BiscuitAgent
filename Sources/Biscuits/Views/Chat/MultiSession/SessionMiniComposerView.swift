import SwiftUI

// MARK: - Session Mini-Composer (Phase C)
//
// Tiny composer (text field + send button) used inside
// `SessionCardExpandedView` and `SessionCardFullscreenView`. Targets ONE
// session — calls `MultiSessionManager.sendMessage(_:targetSessionID:)`
// with the session's id so the message is routed away from the main chat's
// `selectedSessionID` logic.
//
// This view deliberately does NOT re-mount any of the main composer's
// affordances (slash menu, voice button, attach button, autonomy chip,
// etc.). That would double-instantiate the state machines those controls
// rely on — the main composer's `@State` for `showSlashMenu`,
// `stagedAttachments`, etc. cannot be aliased across two mounts. The mini-
// composer is intentionally minimal: type a follow-up, press enter / click
// send, message lands in this session and only this session.
//
// the project guardrails anti-pattern conformance:
//   #1 Frame: explicit `.frame(maxWidth: .infinity)` so the text field
//      stretches; height is intrinsic (TextField is constant-height).
//   #2 No `.animation(value:)` on streamed text — there IS no streamed text
//      in this view.
//   #3 No `Canvas` / `TimelineView`.
//   #4 No unbounded `Text` — only a user-controlled `TextField` (the user
//      can paste arbitrarily long text; SwiftUI's TextField handles this
//      with internal scrolling, no full-width measurement).
//   #6 Empty state: not applicable — the field always renders.
//   #7 Mini-composer doesn't re-mount the main composer's slash menu /
//      voice button — confirmed.
struct SessionMiniComposerView: View {
    /// The session this composer targets. Captured by id (NOT by reference)
    /// so the view doesn't pin the session in memory if the manager removes
    /// it; the `onSend` closure looks the session up by id when the user
    /// presses send.
    let sessionID: UUID
    /// True when the targeted session's status is `.running`. The composer
    /// disables itself while a turn is in flight to mirror the duplicate-
    /// send guard from `MultiSessionManager.sendMessage` (which would reject
    /// a second concurrent send anyway — disabling the UI surfaces this to
    /// the user instead of silently dropping the press).
    let isDisabled: Bool
    /// Send handler. The host (`SessionCardExpandedView` /
    /// `SessionCardFullscreenView`) wires this to
    /// `manager.sendMessage(text, targetSessionID: sessionID)` and reports
    /// the boolean accept/reject back to the caller. We swallow the return
    /// value here — when rejected the manager logs and the host can surface
    /// the error if it wants; the composer's job is just to clear input
    /// when the send was accepted.
    let onSend: (String) -> Bool

    /// Per-session draft string. The host binds this to
    /// `MultiSession.composerDraft` so message actions can load a prompt
    /// back into the correct worker composer.
    @Binding var draft: String
    /// Bound to the TextField's first-responder state so we can return
    /// focus after a successful send.
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            TextField(placeholder, text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(DesignSystem.sans(13))
                .lineLimit(1...5)
                .focused($isFocused)
                .disabled(isDisabled)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(DesignSystem.paper.opacity(0.6))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(DesignSystem.hairline.opacity(0.4), lineWidth: 0.7)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .onSubmit { submitIfReady() }

            Button(action: submitIfReady) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(canSubmit ? DesignSystem.accent : DesignSystem.muted)
                    .frame(width: 32, height: 32)
                    .background(
                        Circle().fill(
                            canSubmit
                                ? DesignSystem.accent.opacity(0.12)
                                : DesignSystem.raised.opacity(0.5)
                        )
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .help(isDisabled
                  ? "This session is currently running. Wait for it to finish."
                  : "Send this message to the targeted session only.")
        }
        // The composer fills the host's width; height is intrinsic.
        .frame(maxWidth: .infinity)
    }

    // MARK: - Helpers

    /// True when there's non-blank input AND the session isn't currently
    /// processing. Drives both the button's enabled state and the visual
    /// accent color so the user gets the same "send is ready" cue from
    /// either path.
    private var canSubmit: Bool {
        !isDisabled && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var placeholder: String {
        isDisabled
            ? "This session is working…"
            : "Send to this session…"
    }

    /// Send the current draft if the send is allowed. The manager's accept/
    /// reject reply tells us whether to clear the input — on reject we keep
    /// the draft so the user can retry. We never log here; the manager logs
    /// its own decision via `BiscuitsLog.assistant`.
    private func submitIfReady() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSubmit else { return }
        let accepted = onSend(trimmed)
        if accepted {
            draft = ""
            // Re-focus the field so the user can keep typing — matches the
            // behaviour of the main composer after a successful send.
            DispatchQueue.main.async { isFocused = true }
        }
    }
}
