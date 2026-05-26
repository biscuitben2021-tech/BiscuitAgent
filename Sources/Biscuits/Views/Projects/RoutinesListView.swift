// RoutinesListView.swift — Routines tab inside the Projects hub. Lists
// recurring (manual / hourly / daily / weekly) routines for the active
// project. One-time scheduled fires live in `SchedulesListView` instead so
// the two concepts read distinctly even though they share storage.
// Location: Sources/Biscuits/Views/Projects/

import SwiftUI

struct RoutinesListView: View {
    let project: Project
    @ObservedObject var routineStore: RoutineStore
    @ObservedObject var scheduler: RoutineScheduler
    @ObservedObject var runner: RoutineRunner

    var onCreate: () -> Void
    var onEdit: (Routine) -> Void
    var onSchedule: (Routine) -> Void

    @State private var pendingDelete: Routine?

    var body: some View {
        // Routines surface only includes routines whose attached schedules
        // are recurring (or that have no schedule at all = manual). One-time
        // schedules live in `SchedulesListView` so the two read distinctly.
        let routines = recurringRoutines()

        VStack(spacing: 0) {
            header

            Divider().opacity(0.4)

            if routines.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(routines) { routine in
                            RoutineRow(
                                routine: routine,
                                schedules: scheduler.schedules(forRoutine: routine.id)
                                    .filter { !$0.cadence.isOneTime },
                                isRunnerBusy: runner.isRunning,
                                onRunNow: { _ = runner.runNow(routineID: routine.id) },
                                onEdit: { onEdit(routine) },
                                onSchedule: { onSchedule(routine) },
                                onDelete: { pendingDelete = routine }
                            )
                        }
                    }
                    .padding(16)
                }
            }
        }
        .alert("Delete routine?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { routine in
            Button("Delete", role: .destructive) {
                _ = routineStore.delete(id: routine.id)
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { routine in
            Text("'\(routine.title)' and its schedules will be removed. Past run history is preserved.")
        }
    }

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Workflows")
                    .font(AnthropicTheme.sans(15, weight: .semibold))
                    .foregroundColor(AnthropicTheme.ink)
                Text("Repeatable agent workflows with strict steps, tools, triggers, cost, and history inside \(project.name).")
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(AnthropicTheme.muted)
            }
            Spacer()
            Button(action: onCreate) {
                Label("New workflow", systemImage: "plus")
                    .font(AnthropicTheme.sans(12, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "bolt.slash")
                .font(.system(size: 32))
                .foregroundColor(AnthropicTheme.muted.opacity(0.45))
            Text("No workflows yet")
                .font(AnthropicTheme.sans(15, weight: .semibold))
                .foregroundColor(AnthropicTheme.ink)
            Text("Save a repeatable agent workflow, review its steps, then run it manually or on a cadence.")
                .font(AnthropicTheme.sans(12))
                .foregroundColor(AnthropicTheme.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 360)
            Button("Create your first workflow", action: onCreate)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Routines whose attached schedules are all recurring (or that have no
    /// schedule at all = manual). Filters out routines that only exist as
    /// one-time fires — those surface in `SchedulesListView` instead.
    private func recurringRoutines() -> [Routine] {
        routineStore.routines(in: project.id).filter { routine in
            let schedules = scheduler.schedules(forRoutine: routine.id)
            if schedules.isEmpty { return true } // pure manual routine
            return schedules.contains(where: { !$0.cadence.isOneTime })
        }
    }
}

// MARK: - Row

private struct RoutineRow: View {
    let routine: Routine
    let schedules: [RoutineSchedule]
    let isRunnerBusy: Bool
    var onRunNow: () -> Void
    var onEdit: () -> Void
    var onSchedule: () -> Void
    var onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "bolt.fill")
                .foregroundColor(AnthropicTheme.accent)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(AnthropicTheme.accent.opacity(0.12))
                )

            VStack(alignment: .leading, spacing: 6) {
                Text(routine.title)
                    .font(AnthropicTheme.sans(14, weight: .semibold))
                    .foregroundColor(AnthropicTheme.ink)
                    .lineLimit(1)

                if !routine.routineDescription.isEmpty {
                    Text(routine.routineDescription)
                        .font(AnthropicTheme.sans(12))
                        .foregroundColor(AnthropicTheme.muted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    metaPill(icon: "arrow.triangle.branch", text: "\(routine.sortedWorkflowSteps.count) steps")
                    metaPill(icon: "calendar", text: scheduleSummary)
                    if let lastRunAt = routine.lastRunAt {
                        metaPill(icon: "clock", text: "Ran \(relative(lastRunAt))")
                    } else {
                        metaPill(icon: "circle.dashed", text: "Never run")
                    }
                    if routine.isLearnedWorkflow {
                        metaPill(icon: "checkmark.seal", text: "Learned", tint: .green)
                    } else {
                        metaPill(icon: "graduationcap", text: "\(routine.learningProgressCount)/3")
                    }
                    if let trigger = routine.workflowCostTrigger, trigger.maxUSD > 0 {
                        metaPill(icon: "dollarsign.circle", text: String(format: "$%.2f cap", trigger.maxUSD))
                    }
                    if let status = routine.lastRunStatus, status != .completed {
                        metaPill(icon: status.systemImage, text: status.displayLabel,
                                 tint: statusColor(status))
                    }
                }
            }

            Spacer()

            HStack(spacing: 6) {
                Button(action: onRunNow) {
                    Label("Run now", systemImage: "play.fill")
                        .font(AnthropicTheme.sans(11, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isRunnerBusy || routine.prompt.trimmedBiscuitsValue.isEmpty)

                Menu {
                    Button(action: onEdit) { Label("Edit", systemImage: "pencil") }
                    Button(action: onSchedule) { Label("Add schedule…", systemImage: "calendar.badge.plus") }
                    Divider()
                    Button(role: .destructive, action: onDelete) {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AnthropicTheme.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(AnthropicTheme.raised.opacity(0.4))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(AnthropicTheme.hairline.opacity(0.35), lineWidth: 0.6)
        )
    }

    private var scheduleSummary: String {
        if schedules.isEmpty { return "Manual only" }
        if schedules.count == 1 { return schedules[0].cadence.displayDescription }
        return "\(schedules.count) schedules"
    }

    @ViewBuilder
    private func metaPill(icon: String, text: String, tint: Color? = nil) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(text).lineLimit(1)
        }
        .font(AnthropicTheme.sans(11))
        .foregroundColor(tint ?? AnthropicTheme.muted)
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
}
