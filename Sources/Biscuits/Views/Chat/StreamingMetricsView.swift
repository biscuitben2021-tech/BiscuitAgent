import SwiftUI

/// Compact real-time display of streaming token metrics during AI response generation.
struct StreamingMetricsView: View {
    let metrics: StreamingMetrics
    /// Optional cost governor — when supplied, the pill also shows the running
    /// dollar cost for the current turn and the active conversation. Driven by
    /// `@ObservedObject` so the per-turn counter ticks live without resubscribing.
    @ObservedObject var costGovernor: CostGovernor
    /// Optional calibrator metrics — when supplied, the pill also shows the
    /// current ask-rate (% of turns interrupted by an agent question). The
    /// research baseline is ~7%; un-calibrated agents run at ~16%, so this is
    /// the most important number for measuring whether the calibrator is
    /// pulling its weight. Wrapped in `Optional` so callers without a
    /// calibrator wired up (gateway, tests) can still construct the view.
    @ObservedObject var calibratorMetrics: CalibratorMetrics

    init(metrics: StreamingMetrics, costGovernor: CostGovernor, calibratorMetrics: CalibratorMetrics? = nil) {
        self.metrics = metrics
        self.costGovernor = costGovernor
        self.calibratorMetrics = calibratorMetrics ?? CalibratorMetrics()
    }

    var body: some View {
        HStack(spacing: 8) {
            if metrics.tokensPerSecond > 0 {
                metricLabel(
                    icon: "bolt.fill",
                    value: String(format: "%.1f tok/s", metrics.tokensPerSecond)
                )
            }

            if metrics.outputChunksSoFar > 0 {
                metricLabel(
                    icon: "number",
                    value: "~\(metrics.outputChunksSoFar) chunks"
                )
            }

            metricLabel(
                icon: "clock",
                value: String(format: "%.1fs", metrics.elapsedSeconds)
            )

            // Cost-this-turn pill — only shows once a non-zero amount has been
            // billed for the active turn (zero for local/free providers).
            if costGovernor.costThisTurn > 0 {
                metricLabel(
                    icon: "dollarsign.circle",
                    value: "\(costGovernor.costThisTurn.biscuitsCostString) turn"
                )
            }

            // Cost-this-conversation pill — surfaces the running total so the
            // user can see why the autonomous loop is about to pause.
            if costGovernor.costThisConversation > 0 {
                metricLabel(
                    icon: "sum",
                    value: "\(costGovernor.costThisConversation.biscuitsCostString) chat"
                )
            }

            // Calibrator ask-rate pill — only shows once we've scored at least
            // a few turns, otherwise the percentage is dominated by noise.
            // Color shifts from red (high) to gold (target band) to green
            // (better than baseline) so the user can read the calibrator's
            // health at a glance.
            if calibratorMetrics.turnsScored >= 3 {
                let pct = calibratorMetrics.askRatePercent
                askRateLabel(percent: pct, suppressedCount: calibratorMetrics.turnsSuppressed)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.8), in: Capsule())
    }

    private func metricLabel(icon: String, value: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(Color(hex: "#C89B3C"))
            Text(value)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary)
        }
    }

    /// Specialized variant of `metricLabel` for the calibrator ask-rate. Color
    /// is computed from the percentage so the user can tell at a glance
    /// whether the calibrator is in the target band (~7% — matches Anthropic's
    /// human-baseline interrupt rate). Tooltip surfaces the suppression count
    /// so the user can see how many questions never reached them.
    private func askRateLabel(percent: Double, suppressedCount: Int) -> some View {
        let color: Color
        switch percent {
        case 0..<8:    color = Color.green
        case 8..<12:   color = Color(hex: "#C89B3C")
        default:       color = Color.red
        }
        return HStack(spacing: 3) {
            Image(systemName: "questionmark.bubble")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(color)
            Text(String(format: "%.0f%% ask", percent))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(color)
        }
        .help("Calibrator: \(percent.formatted(.number.precision(.fractionLength(0))))% of turns interrupted by an agent question. Anthropic's human baseline is ~7%. The calibrator suppressed \(suppressedCount) questions before they reached you.")
    }
}
