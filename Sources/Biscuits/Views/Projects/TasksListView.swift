// TasksListView.swift — Task queue tab inside the Projects hub. Shows
// every routine run for the active project; status filter chips at the top.
// Location: Sources/Biscuits/Views/Projects/

import SwiftUI

struct TasksListView: View {
    let project: Project
    @ObservedObject var runStore: RoutineRunStore
    @ObservedObject var routineStore: RoutineStore
    @ObservedObject var runner: RoutineRunner

    @State private var statusFilter: RoutineRunStatus? = nil

    var body: some View {
        let runs = filteredRuns()

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Tasks in \(project.name)")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.secondary)
                Spacer()
                FilterChip(label: "All", isActive: statusFilter == nil) {
                    statusFilter = nil
                }
                ForEach(RoutineRunStatus.allCases.filter(\.isDisplayed), id: \.self) { status in
                    FilterChip(label: status.displayLabel, isActive: statusFilter == status) {
                        statusFilter = status
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if runs.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "tray")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary.opacity(0.4))
                    // BUG FIX: replace force-unwrap with `if let`. Branch
                    // was safe today (ternary guarded nil), but force-unwraps
                    // are fragile under refactor and violate the project's
                    // no-force-unwrap rule.
                    Text({
                        if let filter = statusFilter {
                            return "No \(filter.displayLabel.lowercased()) tasks"
                        }
                        return "No tasks yet"
                    }())
                        .font(.headline)
                    Text("Run a routine or wait for a schedule to fire to see tasks here.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(runs) { run in
                            TaskRow(
                                run: run,
                                routine: routineStore.routine(id: run.routineID),
                                onCancel: { runner.cancelPending(runID: run.id) }
                            )
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func filteredRuns() -> [RoutineRun] {
        let all = runStore.runs(in: project.id)
        guard let filter = statusFilter else { return all }
        return all.filter { $0.status == filter }
    }
}

private struct FilterChip: View {
    let label: String
    let isActive: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Text(label)
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(isActive ? Color(hex: "#C89B3C").opacity(0.18) : Color.clear)
                )
                .overlay(
                    Capsule()
                        .stroke(isActive ? Color(hex: "#C89B3C") : Color.secondary.opacity(0.3),
                                lineWidth: 0.5)
                )
                .foregroundColor(isActive ? Color(hex: "#C89B3C") : .secondary)
        }
        .buttonStyle(.plain)
    }
}

private struct TaskRow: View {
    let run: RoutineRun
    let routine: Routine?
    var onCancel: () -> Void

    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: run.status.systemImage)
                    .foregroundColor(statusColor(run.status))
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(routine?.title ?? "(deleted routine)")
                            .font(.subheadline.weight(.semibold))
                        Text("·")
                            .foregroundColor(.secondary.opacity(0.5))
                        Text(run.trigger.displayLabel)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    HStack(spacing: 12) {
                        Label(relative(run.createdAt), systemImage: "clock")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Label(run.status.displayLabel, systemImage: run.status.systemImage)
                            .font(.caption2)
                            .foregroundColor(statusColor(run.status))
                        if !run.workflowSnapshot.isEmpty {
                            Label("\(run.workflowSnapshot.count) workflow steps", systemImage: "arrow.triangle.branch")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        if let cost = run.actualCostUSD, cost > 0 {
                            Label(String(format: "$%.4f", cost), systemImage: "dollarsign.circle")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    if let pending = run.pendingApprovalSummary {
                        Text("Awaiting approval: \(pending)")
                            .font(.caption2)
                            .foregroundColor(.orange)
                            .lineLimit(2)
                    }
                }
                Spacer()
                if run.status == .waiting {
                    Button("Cancel", action: onCancel)
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                }
                Button {
                    expanded.toggle()
                } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(12)

            if expanded {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    if !run.summary.isEmpty {
                        Text("Result")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                        Text(run.summary.count <= 4096
                             ? run.summary
                             : String(run.summary.prefix(4096)) + "\n\n[truncated]")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    if !run.events.isEmpty {
                        Text("Timeline")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                            .padding(.top, 6)
                        // BUG FIX: was `id: \.offset` over the enumerated
                        // suffix, which means SwiftUI reuses view identity at
                        // a given offset even as the underlying event at that
                        // slot changes (new events appended while the row is
                        // expanded). Compose a stable key from
                        // (timestamp, message) — `RoutineRunEvent` has no
                        // separate ID by design (see ProjectModels.swift) but
                        // that pair is unique within a single run timeline.
                        ForEach(Array(run.events.suffix(20).enumerated()), id: \.element.eventRowID) { _, event in
                            HStack(alignment: .top, spacing: 6) {
                                Text(eventTime(event.timestamp))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .frame(width: 60, alignment: .leading)
                                // BUG FIX (BH1 audit / the project guardrails anti-pattern #5):
                                // event.message can be a long error/output
                                // string. Cap at 4 lines, truncate tail, but
                                // keep `.fixedSize(vertical:)` so SwiftUI
                                // prefers vertical wrap over horizontal
                                // truncation in constrained-width layouts
                                // (this lives inside a LazyVStack inside a
                                // Tasks tab inside a project hub).
                                Text(event.message)
                                    .font(.caption2)
                                    .foregroundColor(.primary)
                                    .lineLimit(4)
                                    .truncationMode(.tail)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if !run.workflowSnapshot.isEmpty {
                        Text("Workflow snapshot")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                            .padding(.top, 6)
                        ForEach(run.workflowSnapshot.sorted { $0.order < $1.order }) { step in
                            HStack(alignment: .top, spacing: 6) {
                                Text("\(step.order)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .frame(width: 18, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(step.title)
                                        .font(.caption2.weight(.semibold))
                                    Text(step.summary)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private func statusColor(_ status: RoutineRunStatus) -> Color {
        switch status {
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        case .running, .needsApproval, .waiting: return .orange
        }
    }

    private func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func eventTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }
}

private extension RoutineRunStatus {
    /// Statuses we surface as filter chips. `.waiting` overlaps with running
    /// in user-visible terms, so we expose the four most useful filters.
    var isDisplayed: Bool {
        switch self {
        case .running, .needsApproval, .completed, .failed:
            return true
        case .waiting, .cancelled:
            return false
        }
    }
}

// BUG FIX: composite stable ID for `RoutineRunEvent`. The model intentionally
// doesn't carry a UUID per event — (runID, timestamp) is documented as the
// natural key — so we synthesize a row-local key from (timestamp, message)
// that's unique within a single run's timeline. Used by the ForEach inside
// `TaskRow` to avoid offset-based identity churn when events append mid-view.
private extension RoutineRunEvent {
    var eventRowID: String {
        "\(timestamp.timeIntervalSince1970)|\(message)"
    }
}
