import SwiftUI

/// Small read-only usage chip for multi-session headers. The caller passes a
/// computed `MultiSessionUsageSummary`; this view never queries or stores usage.
struct SessionUsagePillView: View {
    let summary: MultiSessionUsageSummary

    var body: some View {
        if summary.hasUsage {
            HStack(spacing: 4) {
                Image(systemName: summary.costUSD > 0 ? "dollarsign.circle" : "number.circle")
                    .font(.system(size: 9, weight: .semibold))
                Text(summary.headerLabel)
                    .font(DesignSystem.sans(10, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(DesignSystem.muted)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(DesignSystem.paper.opacity(0.65))
            )
            .overlay(
                Capsule().stroke(DesignSystem.hairline.opacity(0.45), lineWidth: 0.5)
            )
            .accessibilityLabel(Text(summary.accessibilityLabel))
            .help(summary.accessibilityLabel)
        }
    }
}
