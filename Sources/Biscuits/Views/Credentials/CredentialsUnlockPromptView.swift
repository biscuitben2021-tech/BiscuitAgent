// CredentialsUnlockPromptView.swift — Modal shown when the agent requests
// a credentials-vault unlock. Observes `CredentialsLock.pendingRequest`
// and calls back to `resolveGrant` / `resolveDeny`.
// Location: Sources/Biscuits/v2/Views/Credentials/
//
// UI shape (OS files plan §8.2):
//   - Lock icon.
//   - Title: "Agent wants to access credentials."
//   - Body: the sanitised reason from the tool call.
//   - Segmented control: 1 min / 5 min / 15 min / 1 hour.
//   - Buttons: Deny (default / Escape) / Allow.
//
// Deny is the default so a user who hits Return without thinking sends the
// agent back with a deny rather than unlocking the vault. Only an
// affirmative click on Allow grants the unlock.

import SwiftUI

@MainActor
struct CredentialsUnlockPromptView: View {
    @ObservedObject var lock: CredentialsLock

    /// The request being presented. Driven off `lock.pendingRequest`; this
    /// wrapper view is only instantiated when a request exists.
    let request: CredentialsUnlockRequest

    /// Local copy of the duration selection. Initialised from the
    /// request's `defaultDuration` and kept in sync with user taps.
    @State private var selectedDuration: TimeInterval

    // BUG FIX: a fast double-tap on Allow used to be able to dispatch the
    // grant callback twice. The CredentialsLock model no-ops the second
    // call (the first nils out `pendingRequest`), but the View was still
    // calling into the lock twice, and on slower hosts the second call
    // could race with auto-relock state mutations. Disable both action
    // buttons after the first user decision so the lock sees exactly one
    // dispatch per prompt presentation.
    @State private var resolutionInFlight = false

    init(lock: CredentialsLock, request: CredentialsUnlockRequest) {
        self.lock = lock
        self.request = request
        // BUG FIX: defaultDuration may have been clamped by
        // CredentialsLock.requestUnlock (caller passes `duration:` which
        // is `min(duration, cap)`) to a value that is NOT one of the
        // segmented control's `suggestedDurations`. When that happens
        // the Picker shows no selection but `selectedDuration` still
        // holds the off-list value — the user thinks they're granting
        // (say) 5 min but Allow fires with the clamped-stranger value.
        // Snap to the nearest suggested duration so the segmented
        // control's visible selection always matches what Allow sends.
        let snapped = Self.snap(
            requested: request.defaultDuration,
            choices: request.suggestedDurations
        )
        _selectedDuration = State(initialValue: snapped)
    }

    /// Find the suggested duration nearest to `requested`. Falls back to
    /// `requested` itself if `choices` is empty (preserves behaviour for
    /// future callers that send a custom picker).
    private static func snap(
        requested: TimeInterval,
        choices: [TimeInterval]
    ) -> TimeInterval {
        guard !choices.isEmpty else { return requested }
        if choices.contains(requested) { return requested }
        // Pick the largest choice that is <= requested (defensive: a
        // clamped duration must not silently round UP and re-violate
        // the cap the lock just imposed). If every choice exceeds the
        // requested value, pick the smallest choice.
        let underOrEqual = choices.filter { $0 <= requested }
        if let best = underOrEqual.max() { return best }
        return choices.min() ?? requested
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            reasonBlock
            durationPicker
            actions
        }
        .padding(24)
        .frame(width: 420)
        // BUG FIX: SwiftUI may recycle a View instance when the parent
        // re-presents the prompt with a different request (rare, but
        // possible when CredentialsLock queues a second request while
        // the modal is still mounted in a transition frame). Reset
        // local state to the new request's values so the user can't
        // see one request and grant another, and a stale
        // `resolutionInFlight = true` from the previous request can't
        // leave Allow / Deny permanently disabled.
        .onChange(of: request.id) { _ in
            selectedDuration = Self.snap(
                requested: request.defaultDuration,
                choices: request.suggestedDurations
            )
            resolutionInFlight = false
        }
        // the project guardrails anti-pattern #7: `Spacer(minLength: 0)` inside a VStack
        // with `.frame(width: 420)` and `.background(windowBackgroundColor)`
        // stretched this card to the full window height. In dark mode that
        // produced a 420×window dark-gray strip exactly the same shade as
        // the surrounding CredentialsUnlockOverlay scrim — the prompt was
        // invisible, the scrim intercepted all clicks, and every function
        // appeared "disabled". Removed the Spacer and pinned the card to
        // its intrinsic height with fixedSize so it floats as a proper
        // modal card instead of a full-height wall.
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.35), radius: 24, y: 8)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.fill")
                .font(.system(size: 28))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("Agent wants to access credentials.")
                    .font(.headline)
                Text("The vault is locked by default.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var reasonBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Reason")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Text(request.reason)
                .font(.callout)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(.textBackgroundColor).opacity(0.6))
                )
        }
    }

    private var durationPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Unlock for")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Picker("Duration", selection: $selectedDuration) {
                ForEach(request.suggestedDurations, id: \.self) { duration in
                    Text(label(for: duration)).tag(duration)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private var actions: some View {
        HStack {
            // BUG FIX: file header documents "Deny is the default so a
            // user who hits Return without thinking sends the agent back
            // with a deny rather than unlocking the vault." The code
            // disagreed — Allow carried `.keyboardShortcut(.defaultAction)`,
            // so Return granted the unlock. Wiring Return → Allow is the
            // exact race-bypass class the doc warns about (reflex Return
            // press grants vault access). `.defaultAction` is now bound
            // to Deny so both Escape AND Return resolve to deny. Allow
            // requires an explicit mouse click (no keyboard shortcut at
            // all) — there is no key combo that grants vault access.
            //
            // SwiftUI only honours one `.keyboardShortcut` per view, so
            // we use `.defaultAction` (Return) on Deny and let Escape
            // hit the role: .cancel button by AppKit convention.
            Button("Deny", role: .cancel) {
                guard !resolutionInFlight else { return }
                resolutionInFlight = true
                lock.resolveDeny(requestID: request.id)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(resolutionInFlight)
            Spacer()
            Button("Allow") {
                guard !resolutionInFlight else { return }
                resolutionInFlight = true
                lock.resolveGrant(requestID: request.id, duration: selectedDuration)
            }
            .buttonStyle(.borderedProminent)
            .disabled(resolutionInFlight)
        }
    }

    /// Human-readable label for a duration in seconds. Used by the
    /// segmented control.
    private func label(for seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes >= 60 {
            let hours = minutes / 60
            return "\(hours) hr"
        } else if minutes > 0 {
            return "\(minutes) min"
        } else {
            return "\(Int(seconds)) s"
        }
    }
}
