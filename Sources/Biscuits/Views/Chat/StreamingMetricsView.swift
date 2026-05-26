import SwiftUI

/// Compact real-time display of streaming token metrics during AI response generation.
struct StreamingMetricsView: View {
    let metrics: StreamingMetrics
    /// Optional cost governor — when supplied, the pill also shows the running
    /// dollar cost for the current turn and the active conversation. Driven by
    /// `@ObservedObject` so the per-turn counter ticks live without resubscribing.
    @ObservedObject var costGovernor: CostGovernor
    /// Optional calibrator metrics — when supplied, the pill also shows the
    /// current ask-rate (% of turns interrupted by an agent question).
    let calibratorMetrics: CalibratorMetrics?

    init(metrics: StreamingMetrics, costGovernor: CostGovernor, calibratorMetrics: CalibratorMetrics? = nil) {
        self.metrics = metrics
        self.costGovernor = costGovernor
        self.calibratorMetrics = calibratorMetrics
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

            // Calibrator ask-rate pill
            if let calibratorMetrics = calibratorMetrics {
                CalibratorAskRatePill(metrics: calibratorMetrics)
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
                .foregroundColor(DesignSystem.accent)
            Text(value)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary)
        }
    }
}

private struct CalibratorAskRatePill: View {
    @ObservedObject var metrics: CalibratorMetrics

    var body: some View {
        if metrics.turnsScored >= 3 {
            let pct = metrics.askRatePercent
            askRateLabel(percent: pct, suppressedCount: metrics.turnsSuppressed)
        }
    }

    private func askRateLabel(percent: Double, suppressedCount: Int) -> some View {
        let color: Color
        switch percent {
        case 0..<8:    color = Color.green
        case 8..<12:   color = DesignSystem.accent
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
