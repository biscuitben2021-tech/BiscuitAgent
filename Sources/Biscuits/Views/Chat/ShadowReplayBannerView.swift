import SwiftUI

// MARK: - Shadow Replay Banner
//
// Feature 15 (shadow mode): once a shadow run ends — i.e. the user has flipped
// shadow mode off after running a destructive-looking task in dry-run — this
// banner gives them a one-click "Replay for real" affordance. The banner reads
// `vmState.lastShadowRun` (a `ShadowRunRecord`) which captures every user
// prompt and the synthetic tool calls the agent emitted while shadow was on.
//
// The replay path re-sends each captured user prompt to the assistant with
// shadow mode disabled — we deliberately do NOT replay the recorded tool calls
// directly, because the agent's plan may differ when faced with real state
// (e.g. files that already exist, network state changed, etc.). Re-running the
// prompts gives the model a chance to re-plan against reality while still
// reproducing the same intent the user already approved.

struct ShadowReplayBannerView: View {
    let run: ShadowRunRecord
    let onReplay: () -> Void
    let onDismiss: () -> Void

    private var promptCount: Int { run.userPrompts.count }
    private var callCount: Int { run.recordedCalls.count }

    private var summaryText: String {
        let p = "\(promptCount) prompt\(promptCount == 1 ? "" : "s")"
        let c = "\(callCount) simulated call\(callCount == 1 ? "" : "s")"
        return "\(p) · \(c)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "eye.slash.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Shadow run finished — nothing was actually executed")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(summaryText)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 8)
            }

            HStack(spacing: 8) {
                Button(action: onReplay) {
                    Label("Replay for real", systemImage: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
                .help("Re-run the same prompts with shadow mode off so the agent actually executes them.")

                Button(role: .cancel, action: onDismiss) {
                    Label("Dismiss", systemImage: "xmark")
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
                .fill(Color.orange.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    Color.orange.opacity(0.5),
                    style: StrokeStyle(lineWidth: 1, dash: [4])
                )
        )
    }
}
