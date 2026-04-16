import SwiftUI

// MARK: - Budget Pause Banner
//
// Surfaced inside `ChatView` whenever the autonomous loop hits a CostGovernor
// pause. The loop is parked on a continuation while the banner is on screen;
// "Resume anyway?" calls `approveBudgetOverride()` (which records the override
// against the active conversation so the loop doesn't bounce on every
// iteration), and "Stop" calls `rejectBudgetOverride()` (which transitions the
// loop into `.paused`).
//
// Owns its own `@ObservedObject var loop` so the visibility check re-renders
// without the parent ChatView having to republish nested loop state. The view
// returns an `EmptyView` when no pause is pending.

struct BudgetPauseBannerView: View {
    @ObservedObject var loop: AutonomousAgentLoop

    var body: some View {
        if let pause = loop.pendingBudgetPause {
            content(scope: pause.scope, current: pause.current, limit: pause.limit)
        }
    }

    @ViewBuilder
    private func content(scope: String, current: Double, limit: Double) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "dollarsign.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Color(hex: "#C89B3C"))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Budget cap hit")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.primary)
                    Text("\(scope.capitalized) spend \(current.biscuitsCostString) of \(limit.biscuitsCostString) cap. The autonomous loop is paused.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
            }

            HStack(spacing: 8) {
                Button(action: { loop.approveBudgetOverride() }) {
                    Label("Resume anyway", systemImage: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(hex: "#C89B3C"))
                .controlSize(.small)

                Button(role: .destructive, action: { loop.rejectBudgetOverride() }) {
                    Label("Stop", systemImage: "stop.fill")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(hex: "#C89B3C").opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(hex: "#C89B3C").opacity(0.40), lineWidth: 0.5)
        )
    }
}
