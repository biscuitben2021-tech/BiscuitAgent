// SchedulesListView.swift — Schedules tab inside the Projects hub. Lists
// one-time scheduled fires (an agent task that runs once at a specific
// moment) for the active project. Recurring routines live in
// `RoutinesListView` instead — same backing store, distinct UX.
//
// Location: Sources/Biscuits/Views/Projects/

import SwiftUI

struct SchedulesListView: View {
    let project: Project
    @ObservedObject var routineStore: RoutineStore
    @ObservedObject var scheduler: RoutineScheduler

    var onCreate: () -> Void = {}
    var onEdit: (RoutineSchedule, Routine) -> Void = { _, _ in }

    @State private var pendingDelete: RoutineSchedule?

    var body: some View {
        let oneTimeSchedules = scheduler.schedules(in: project.id)
            .filter { $0.cadence.isOneTime }

        VStack(spacing: 0) {
            header

            Divider().opacity(0.4)

            if oneTimeSchedules.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(oneTimeSchedules) { schedule in
                            ScheduleRow(
                                schedule: schedule,
                                routine: routineStore.routine(id: schedule.routineID),
                                nextRun: scheduler.nextRunTime(for: schedule),
                                onTogglePause: {
                                    scheduler.setPaused(schedule.id, paused: !schedule.isPaused)
                                },
                                onEdit: {
                                    if let routine = routineStore.routine(id: schedule.routineID) {
                                        onEdit(schedule, routine)
                                    }
                                },
                                onDelete: { pendingDelete = schedule }
                            )
                        }
                    }
                    .padding(16)
                }
            }
        }
        .alert("Delete schedule?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { schedule in
            Button("Delete", role: .destructive) {
                _ = scheduler.delete(id: schedule.id)
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { schedule in
            Text(schedule.cadence.displayDescription)
        }
    }

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Schedules")
                    .font(AnthropicTheme.sans(15, weight: .semibold))
                    .foregroundColor(AnthropicTheme.ink)
                Text("One-time agent tasks queued to run at a specific moment in \(project.name).")
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(AnthropicTheme.muted)
            }
            Spacer()
            Button(action: onCreate) {
                Label("New schedule", systemImage: "plus")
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
            Image(systemName: "calendar.badge.exclamationmark")
                .font(.system(size: 32))
                .foregroundColor(AnthropicTheme.muted.opacity(0.45))
            Text("No schedules yet")
                .font(AnthropicTheme.sans(15, weight: .semibold))
                .foregroundColor(AnthropicTheme.ink)
            Text("Queue a one-time agent task — fires once at the moment you pick, then auto-pauses.")
                .font(AnthropicTheme.sans(12))
                .foregroundColor(AnthropicTheme.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 360)
            Button("Schedule your first task", action: onCreate)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Row

private struct ScheduleRow: View {
    let schedule: RoutineSchedule
    let routine: Routine?
    let nextRun: Date?
    var onTogglePause: () -> Void
    var onEdit: () -> Void
    var onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: schedule.isPaused ? "pause.fill" : "calendar")
                .foregroundColor(schedule.isPaused ? AnthropicTheme.muted : AnthropicTheme.accent)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill((schedule.isPaused ? AnthropicTheme.muted : AnthropicTheme.accent).opacity(0.12))
                )

            VStack(alignment: .leading, spacing: 6) {
                Text(routine?.title ?? "(missing routine)")
                    .font(AnthropicTheme.sans(14, weight: .semibold))
                    .foregroundColor(AnthropicTheme.ink)
                    .lineLimit(1)

                if let routine, !routine.routineDescription.isEmpty {
                    Text(routine.routineDescription)
                        .font(AnthropicTheme.sans(12))
                        .foregroundColor(AnthropicTheme.muted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    metaPill(icon: "clock", text: schedule.cadence.displayDescription)
                    if let nextRun, !schedule.isPaused, !alreadyFired {
                        metaPill(icon: "clock.arrow.circlepath", text: nextRunLabel(nextRun))
                    }
                    if let last = schedule.lastRunAt {
                        metaPill(icon: "checkmark.circle", text: "Fired \(relative(last))")
                    }
                    if let status = schedule.lastRunStatus {
                        metaPill(icon: status.systemImage, text: status.displayLabel,
                                 tint: statusColor(status))
                    }
                }
            }

            Spacer()

            HStack(spacing: 6) {
                if !alreadyFired {
                    Button(action: onTogglePause) {
                        Label(
                            schedule.isPaused ? "Resume" : "Pause",
                            systemImage: schedule.isPaused ? "play.fill" : "pause.fill"
                        )
                        .font(AnthropicTheme.sans(11, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Menu {
                    // BUG FIX: disable Edit when the routine is missing
                    // (orphan schedule — routine was deleted out from under
                    // it). The list-level handler guards on the routine, so
                    // tapping Edit here is otherwise a silent no-op. Delete
                    // remains enabled so the user can clean up the orphan.
                    Button(action: onEdit) { Label("Edit", systemImage: "pencil") }
                        .disabled(routine == nil)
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
        .opacity(alreadyFired && !schedule.isPaused ? 0.7 : 1.0)
    }

    /// A one-time schedule auto-pauses after firing; surface that as a
    /// distinct visual cue so the user knows the row is historical.
    private var alreadyFired: Bool {
        if case .once(let when) = schedule.cadence,
           when < Date(),
           schedule.lastRunAt != nil {
            return true
        }
        return false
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

    private func nextRunLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        if Calendar.current.isDate(date, inSameDayAs: Date()) {
            return "Today \(f.string(from: date))"
        }
        f.dateStyle = .short
        return f.string(from: date)
    }

    private func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
