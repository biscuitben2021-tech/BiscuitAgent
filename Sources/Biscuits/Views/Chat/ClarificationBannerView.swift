import SwiftUI

/// Inline banner shown above the chat input bar when the `UncertaintyCalibrator`
/// has scored an agent-emitted clarifying question as `.preferable` (yellow,
/// dismissable) or `.necessary` (red, blocking).
///
/// Wired by `ChatView` to `viewModel.pendingClarification`. The user can
/// either:
///   - Click "Skip & assume" — the assumption is logged to lessons.md and the
///     agent is auto-resent with the assumption as a synthetic user reply.
///   - Click "Dismiss" — clears the banner and lets the user type their own
///     reply.
///   - Just type a reply normally — `ChatViewModel.send()` clears the banner
///     and counts the turn as "answered" for the calibrator's metrics.
struct ClarificationBannerView: View {
    let pending: ChatViewModel.PendingClarification
    let onSkipWithAssumption: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header row — icon + verdict label + close button
            HStack(spacing: 6) {
                Image(systemName: iconName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(accentColor)
                Text(headerLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.primary)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss banner — you can still type a reply")
            }

            // Question text — the literal clarifying question the agent asked
            Text(pending.question)
                .font(.system(size: 12))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(4)

            // Suggested assumption — the calibrator's "what we'd assume if you
            // just want to keep going" hint. Always shown so the user can
            // verify it before clicking Skip.
            if !pending.assumption.isEmpty {
                HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "arrow.right.circle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .padding(.top, 2)
                    Text(pending.assumption)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .italic()
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(3)
                }
            }

            // Calibrator's reasoning — small caption so the user understands
            // why the question survived (or got downgraded).
            if !pending.reasoning.isEmpty {
                Text(pending.reasoning)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(2)
            }

            // Action row — only shows the Skip button for `.preferable`
            // verdicts. `.necessary` verdicts have no shortcut; the user must
            // type a real answer.
            if pending.verdict == .preferable {
                HStack(spacing: 8) {
                    Spacer()
                    Button(action: onSkipWithAssumption) {
                        HStack(spacing: 4) {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 10))
                            Text("Skip & assume")
                                .font(.system(size: 11, weight: .medium))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(accentColor)
                    .help("Proceed with the assumption above. Logged to lessons.md so similar questions get downgraded next time.")
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(accentColor.opacity(0.5), lineWidth: 1)
        )
        .padding(.horizontal, 16)
    }

    // MARK: - Verdict Styling

    private var iconName: String {
        switch pending.verdict {
        case .necessary:   return "exclamationmark.circle.fill"
        case .preferable:  return "questionmark.circle.fill"
        case .unnecessary: return "info.circle"
        }
    }

    private var accentColor: Color {
        switch pending.verdict {
        case .necessary:   return Color.red
        case .preferable:  return Color(hex: "#C89B3C")
        case .unnecessary: return Color.gray
        }
    }

    private var headerLabel: String {
        switch pending.verdict {
        case .necessary:   return "Question — needs your input"
        case .preferable:  return "Question — or skip with default"
        case .unnecessary: return "Question"
        }
    }
}
