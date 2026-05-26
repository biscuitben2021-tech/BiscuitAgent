// ApprovalInboxView.swift — Approvals tab inside the Projects hub. Lists
// every parked approval for the active project. Approve / Deny / Cancel-run
// resolve the inbox entry and resume the parked runner.
// Location: Sources/Biscuits/Views/Projects/

import SwiftUI

struct ApprovalInboxView: View {
    let project: Project
    @ObservedObject var inbox: ApprovalInbox
    @ObservedObject var runStore: RoutineRunStore
    @ObservedObject var routineStore: RoutineStore

    var body: some View {
        let pending = inbox.pending(in: project.id)

        VStack(spacing: 0) {
            HStack {
                Text("Pending approvals in \(project.name)")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if pending.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 32))
                        .foregroundColor(.green.opacity(0.7))
                    Text("Nothing waiting")
                        .font(.headline)
                    Text("Risky routine actions will park here for your review.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(pending) { req in
                            ApprovalRow(
                                request: req,
                                routine: routineStore.routine(id: req.routineID),
                                onApprove: {
                                    inbox.resolve(requestID: req.id, decision: .approve)
                                },
                                onDeny: {
                                    inbox.resolve(requestID: req.id, decision: .deny)
                                },
                                onCancelRun: {
                                    inbox.resolve(requestID: req.id, decision: .cancelRun)
                                }
                            )
                        }
                    }
                    .padding(12)
                }
            }
        }
    }
}

private struct ApprovalRow: View {
    let request: ApprovalRequest
    let routine: Routine?
    var onApprove: () -> Void
    var onDeny: () -> Void
    var onCancelRun: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: request.risk.systemImage)
                    .foregroundColor(riskColor(request.risk))
                    .font(.system(size: 14, weight: .semibold))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(routine?.title ?? "(deleted routine)")
                            .font(.subheadline.weight(.semibold))
                        Text("·")
                            .foregroundColor(.secondary.opacity(0.5))
                        Text(request.trigger.displayLabel)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Text(request.risk.displayLabel)
                        .font(.caption.weight(.medium))
                        .foregroundColor(riskColor(request.risk))
                }
                Spacer()
                Text(relative(request.createdAt))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            // BUG FIX (the project guardrails anti-pattern #5): cap unbounded agent-supplied
            // summary. `request.summary` is runtime-derived and could be
            // arbitrarily long (a routine's full prompt, an error blob from a
            // failing tool call); with `.fixedSize(vertical: true)` TextKit
            // measures the whole string and stalls. Cap to 4 KB; the full
            // value remains on `request.summary` for any export/copy paths.
            Text(cappedSummary(request.summary))
                .font(.callout)
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 22)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel run", role: .destructive, action: onCancelRun)
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                Button("Deny", action: onDeny)
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                Button("Approve", action: onApprove)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(riskColor(request.risk).opacity(0.3), lineWidth: 0.5)
        )
    }

    private func riskColor(_ risk: ApprovalRisk) -> Color {
        switch risk {
        case .credential: return .red
        case .externalSend: return .orange
        case .terminal: return .orange
        case .fileEdit: return .yellow
        case .other: return .secondary
        }
    }

    private func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    /// the project guardrails anti-pattern #5: cap external strings before rendering.
    private func cappedSummary(_ s: String) -> String {
        let cap = 4096
        if s.count <= cap { return s }
        return String(s.prefix(cap)) + "\n\n[Truncated — full value preserved in the approval record]"
    }
}
