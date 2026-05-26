// AgentOSToolbarIdentity.swift — Biscuits wordmark embedded in the
// macOS toolbar as a `.navigation` ToolbarItem. Sits to the left of the
// status pill for a signature app identity.
// Location: Sources/Biscuits/v2/
//
// Why a new file?
//   - Keeps the visual-identity logic in one place so future brand tweaks
//     (wordmark, color, hover behavior) don't touch ContentView.
//   - Lets us test the chrome separately in SwiftUI previews.
//
// Why not a full custom NSWindow chrome?
//   Overriding NSWindow to integrate traffic lights into a custom bar is
//   real engineering (framework-version-fragile, breaks accessibility,
//   hard to revert). A toolbar item with a wordmark gives 80% of the
//   "this app has a voice" feeling at 10% of the risk.

import SwiftUI

@MainActor
struct AgentOSToolbarIdentity: View {
    /// Animates subtly when the agent is actively processing — reinforces
    /// the live-system feeling the golden circle provides in the main
    /// surface, but as a passive, always-visible glyph in the toolbar.
    var isActive: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            // Golden biscuit — the app's signature mascot shape. No letter
            // glyph inside; the disc speaks for itself next to the
            // "Biscuits" wordmark, matching the golden circle in the
            // main chat surface.
            Circle()
                .fill(
                    AnthropicTheme.accent
                )
                .frame(width: 18, height: 18)
                .overlay(
                    Circle()
                        .stroke(AnthropicTheme.ink.opacity(0.12), lineWidth: 0.5)
                )
                .scaleEffect(isActive ? 1.06 : 1.0)
                .animation(
                    isActive
                        ? .easeInOut(duration: 1.4).repeatForever(autoreverses: true)
                        : .default,
                    value: isActive
                )

            Text("Biscuits")
                .font(AnthropicTheme.serif(15))
                .foregroundStyle(AnthropicTheme.ink)
        }
        .padding(.horizontal, 2)
        .help("Biscuits — your AgentOS")
    }
}
