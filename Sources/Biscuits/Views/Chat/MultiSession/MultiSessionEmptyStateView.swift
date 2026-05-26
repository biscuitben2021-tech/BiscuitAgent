import SwiftUI

// MARK: - Multi-Session Empty State
//
// Shown when Multi-Session Mode is on but no sessions exist yet. The chat
// pane mounts the grid in place of the message list (see `ChatView.swift`);
// when `manager.sessions.isEmpty` is true the grid swaps in this view.
//
// the project guardrails anti-pattern #6 explicitly demands the empty state be "three
// SwiftUI primitives" with NO `Canvas`, `TimelineView`, animations, or
// non-primitive child views. SF Symbol + Text + Button — that's it. Every
// other branch we tried in earlier views regressed into a blank-pane bug
// when one of the decorative children silently failed.
//
// The frame modifier (`.frame(maxWidth: .infinity, maxHeight: .infinity)`)
// is load-bearing: the parent grid is a `GeometryReader` that gives this
// view the full grid container size, but a `VStack` with `Spacer()` does
// NOT automatically fill its parent (anti-pattern #7). We have to pin it
// explicitly so the centred CTA actually centres.
struct MultiSessionEmptyStateView: View {
    /// Closure the host wires to `multiSessionManager.createSession(seedingMessage: nil)`
    /// followed by selecting the new session. We don't import the manager
    /// here directly to keep this view a pure leaf.
    let onCreate: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)

            // Primitive #1 — SF Symbol. No `Canvas` / `TimelineView`,
            // no animations, no `.symbolEffect(...)`. A static glyph.
            Image(systemName: "rectangle.grid.2x2")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(DesignSystem.muted)

            // Primitive #2 — Text. Plain, no `.animation(value:)`,
            // no streaming-rate binding.
            Text("Multitask Mode is on")
                .font(DesignSystem.sans(15, weight: .semibold))
                .foregroundStyle(DesignSystem.ink)

            Text("Type a message below to spawn your first parallel session.")
                .font(DesignSystem.sans(13))
                .foregroundStyle(DesignSystem.muted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            // Primitive #3 — Button. Plain action; no sheet, no menu,
            // no environment-object-dependent state at mount time.
            Button(action: onCreate) {
                Label("New session", systemImage: "plus.circle")
                    .font(DesignSystem.sans(13, weight: .medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(DesignSystem.raised, in: Capsule())
                    .overlay(
                        Capsule().stroke(DesignSystem.hairline.opacity(0.45), lineWidth: 0.7)
                    )
                    .foregroundStyle(DesignSystem.accent)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)
        }
        // The empty state must fill the grid container so the centred CTA
        // ends up in the visual middle of the pane. Without this, the VStack
        // would settle at its intrinsic height and the Spacers would have
        // nothing to push against (the project guardrails anti-pattern #7).
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
