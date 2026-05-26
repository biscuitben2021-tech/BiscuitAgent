// ScheduleEditorSheet.swift — Modal for creating or editing a one-time
// scheduled agent task. A "Schedule" in the UI is conceptually a routine
// that fires exactly once at a specific datetime, then auto-pauses. The
// underlying persistence still uses `Routine` + `RoutineSchedule` with a
// `.once` cadence, but the UX is presented separately from recurring
// routines because the user thinks of them as distinct things.
//
// Layout mirrors `RoutineEditorSheet` (Name / Description / Instructions /
// approval mode + notify toggles) but replaces the recurring-cadence strip
// with a single DatePicker for the firing moment.
//
// Location: Sources/Biscuits/Views/Projects/

import SwiftUI

struct ScheduleEditorSheet: View {
    let request: ScheduleEditorRequest
    @ObservedObject var routineStore: RoutineStore
    @ObservedObject var scheduler: RoutineScheduler
    var onClose: () -> Void

    @State private var name: String = ""
    @State private var scheduleDescription: String = ""
    @State private var instructions: String = ""
    @State private var approvalMode: RoutineApprovalMode = .inherit
    @State private var notification: Bool = true
    @State private var fireDate: Date = defaultFireDate()

    /// When editing an existing schedule we hold its ID so we update rather
    /// than create a duplicate fire entry.
    @State private var existingScheduleID: UUID? = nil

    private var projectID: UUID {
        switch request {
        case .create(let projectID): return projectID
        case .edit(_, let routine, _): return routine.projectID
        }
    }

    private var isEdit: Bool {
        if case .edit = request { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "calendar")
                    .foregroundColor(AnthropicTheme.accent)
                Text("Schedules")
                    .foregroundColor(AnthropicTheme.muted)
                Text("/")
                    .foregroundColor(AnthropicTheme.muted.opacity(0.5))
                Text(isEdit ? "Edit schedule" : "New scheduled task")
                    .foregroundColor(AnthropicTheme.ink)
                Spacer()
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.borderless)
                    .foregroundColor(AnthropicTheme.muted)
            }
            .font(AnthropicTheme.sans(14, weight: .medium))
            .padding(.horizontal, 24)
            .padding(.vertical, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 8) {
                        Image(systemName: "clock.badge")
                            .foregroundColor(AnthropicTheme.muted)
                        Text("Schedules fire exactly once at the moment you pick, then auto-pause. For repeating work, create a Routine instead.")
                            .foregroundColor(AnthropicTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(AnthropicTheme.sans(12))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(AnthropicTheme.raised.opacity(0.55))
                    )

                    field(label: "Name", required: true) {
                        TextField("send-quarterly-report", text: $name)
                            .textFieldStyle(.plain)
                            .font(AnthropicTheme.sans(14))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(filledFieldBackground)
                    }

                    field(label: "Description", required: true) {
                        TextField("Compile the Q4 numbers and email them to the team", text: $scheduleDescription)
                            .textFieldStyle(.plain)
                            .font(AnthropicTheme.sans(14))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(filledFieldBackground)
                    }

                    field(label: "Instructions", required: false) {
                        instructionsCard
                    }

                    field(label: "Fires at", required: true) {
                        firesAtCard
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }

            Divider().opacity(0.4)

            HStack {
                Spacer()
                Button("Cancel", action: onClose)
                    .buttonStyle(.bordered)
                Button(isEdit ? "Save" : "Schedule") {
                    save()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .background(AnthropicTheme.paper)
        .onAppear { hydrate() }
    }

    // MARK: - Subviews

    private var filledFieldBackground: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(AnthropicTheme.raised.opacity(0.45))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(AnthropicTheme.hairline.opacity(0.4), lineWidth: 0.6)
            )
    }

    @ViewBuilder
    private var instructionsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextEditor(text: $instructions)
                .scrollContentBackground(.hidden)
                .font(AnthropicTheme.sans(14))
                .frame(minHeight: 140, maxHeight: 220)
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .overlay(alignment: .topLeading) {
                    if instructions.isEmpty {
                        Text("Spell out exactly what the agent should do at the scheduled moment — files to touch, messages to send, summary format to follow.")
                            .foregroundColor(AnthropicTheme.muted.opacity(0.55))
                            .font(AnthropicTheme.sans(14))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 14)
                            .allowsHitTesting(false)
                    }
                }

            HStack(spacing: 12) {
                Menu {
                    ForEach(RoutineApprovalMode.allCases) { mode in
                        Button {
                            approvalMode = mode
                        } label: {
                            // BUG FIX: empty systemImage string is not a
                            // valid SF Symbol name and produces a console
                            // warning + broken row. Use `Text` for
                            // unselected modes so we never call
                            // `Image(systemName: "")`.
                            if approvalMode == mode {
                                Label(mode.displayName, systemImage: "checkmark")
                            } else {
                                Text(mode.displayName)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "shield")
                        Text(approvalModeShortLabel(approvalMode))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .font(AnthropicTheme.sans(12, weight: .medium))
                    .foregroundColor(AnthropicTheme.ink.opacity(0.78))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Spacer()

                Toggle(isOn: $notification) {
                    HStack(spacing: 4) {
                        Image(systemName: "bell")
                        Text("Notify")
                            .lineLimit(1)
                    }
                    .font(AnthropicTheme.sans(12, weight: .medium))
                    .foregroundColor(AnthropicTheme.ink.opacity(0.78))
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                AnthropicTheme.raised.opacity(0.25)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(AnthropicTheme.hairline.opacity(0.35))
                            .frame(height: 1)
                    }
            )
        }
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(AnthropicTheme.raised.opacity(0.45))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(AnthropicTheme.hairline.opacity(0.4), lineWidth: 0.6)
        )
    }

    @ViewBuilder
    private var firesAtCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            DatePicker(
                "",
                selection: $fireDate,
                in: Date()...,
                displayedComponents: [.date, .hourAndMinute]
            )
            .labelsHidden()
            .datePickerStyle(.compact)

            if fireDate.timeIntervalSinceNow > 0 {
                Text("Fires in \(relativeFromNow(fireDate)).")
                    .font(AnthropicTheme.sans(11))
                    .foregroundColor(AnthropicTheme.muted.opacity(0.85))
            } else {
                Text("Pick a future moment.")
                    .font(AnthropicTheme.sans(11))
                    .foregroundColor(.red.opacity(0.7))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(AnthropicTheme.raised.opacity(0.25))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(AnthropicTheme.hairline.opacity(0.3), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func field<Content: View>(
        label: String,
        required: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 3) {
                Text(label)
                    .font(AnthropicTheme.sans(13, weight: .semibold))
                    .foregroundColor(AnthropicTheme.ink)
                if required {
                    Text("*")
                        .foregroundColor(.red.opacity(0.7))
                }
            }
            content()
        }
    }

    // MARK: - State helpers

    private var canSave: Bool {
        // BUG FIX: tolerate small drift between picker selection and save tap.
        // The DatePicker is bounded `in: Date()...` so the user can't pick a
        // past moment, but Date() in `timeIntervalSinceNow` re-evaluates on
        // each redraw — a picker value chosen a few seconds ago can read as
        // 0 or negative by the time Save fires. The scheduler accepts a past
        // `.once(at:)` and fires it immediately on the next tick, so allow
        // any value the picker emitted (down to ~10s in the past as a grace
        // window for click latency).
        !name.trimmedBiscuitsValue.isEmpty &&
        !scheduleDescription.trimmedBiscuitsValue.isEmpty &&
        fireDate.timeIntervalSinceNow > -10
    }

    private func approvalModeShortLabel(_ mode: RoutineApprovalMode) -> String {
        switch mode {
        case .inherit: return "Ask permissions"
        case .alwaysAuto: return "Always auto-run"
        case .alwaysAsk: return "Always ask"
        }
    }

    private func relativeFromNow(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f.localizedString(for: date, relativeTo: Date())
            .replacingOccurrences(of: "in ", with: "")
    }

    private static func defaultFireDate() -> Date {
        Calendar.current.date(byAdding: .hour, value: 1, to: Date()) ?? Date().addingTimeInterval(3600)
    }

    private func hydrate() {
        guard case .edit(let schedule, let routine, _) = request else { return }
        // BUG FIX: this sheet is for one-time (.once) schedules only. If a
        // recurring schedule somehow got routed here (e.g. caller bug),
        // abort hydration and close the sheet rather than silently presenting
        // an editor whose Save will rewrite the recurring cadence to .once.
        guard case .once(let when) = schedule.cadence else {
            BiscuitsLog.storage.error("ScheduleEditorSheet opened with non-one-time cadence \(String(describing: schedule.cadence), privacy: .public) — aborting hydration")
            onClose()
            return
        }
        name = routine.title
        scheduleDescription = routine.routineDescription
        instructions = routine.prompt
        approvalMode = routine.approvalMode
        notification = routine.outputDestinations.contains(.notification)
        existingScheduleID = schedule.id
        fireDate = when
    }

    private func save() {
        let trimmedName = name.trimmedBiscuitsValue
        let trimmedDescription = scheduleDescription.trimmedBiscuitsValue
        guard !trimmedName.isEmpty, !trimmedDescription.isEmpty else { return }
        // BUG FIX: match the relaxed `canSave` window — accept ~10s of drift
        // (click latency) between picker selection and Save fire. The
        // scheduler's `.once` handler accepts a past date and fires
        // immediately on the next tick, so this is safe.
        guard fireDate.timeIntervalSinceNow > -10 else { return }

        var outputs: Set<RoutineOutputDestination> = [.taskHistory]
        if notification { outputs.insert(.notification) }

        switch request {
        case .create(let projectID):
            guard let routine = routineStore.create(
                projectID: projectID,
                title: trimmedName,
                prompt: instructions,
                routineDescription: trimmedDescription,
                workflowSteps: []
            ) else { return }
            var updated = routine
            updated.approvalMode = approvalMode
            updated.outputDestinations = outputs
            _ = routineStore.update(updated)
            // BUG FIX: if the schedule fails to persist, roll back the
            // routine we just created. Otherwise the user thinks they
            // queued a one-time task and instead has an orphan routine
            // sitting in the Routines list (because `schedules.isEmpty`
            // is treated as a manual routine by `RoutinesListView`).
            guard scheduler.create(
                routineID: routine.id,
                projectID: routine.projectID,
                cadence: .once(at: fireDate)
            ) != nil else {
                _ = routineStore.delete(id: routine.id)
                return
            }
        case .edit(_, let originalRoutine, _):
            var updatedRoutine = originalRoutine
            updatedRoutine.title = trimmedName
            updatedRoutine.routineDescription = trimmedDescription
            updatedRoutine.prompt = instructions
            updatedRoutine.approvalMode = approvalMode
            updatedRoutine.outputDestinations = outputs
            updatedRoutine.workflowSteps = []
            updatedRoutine.workflowCostTrigger = nil
            _ = routineStore.update(updatedRoutine)

            if let id = existingScheduleID,
               var schedule = scheduler.schedules.first(where: { $0.id == id }) {
                schedule.cadence = .once(at: fireDate)
                // Re-arm the schedule in case it had auto-paused after firing.
                schedule.isPaused = false
                _ = scheduler.update(schedule)
            } else {
                _ = scheduler.create(
                    routineID: updatedRoutine.id,
                    projectID: updatedRoutine.projectID,
                    cadence: .once(at: fireDate)
                )
            }
        }
        onClose()
    }
}

/// Request envelope routed through `ProjectsHubView`'s `.sheet(item:)`.
/// Mirrors `RoutineEditorRequest` so the hub's sheet host doesn't need
/// custom navigation glue per editor surface.
enum ScheduleEditorRequest: Identifiable {
    case create(projectID: UUID)
    case edit(schedule: RoutineSchedule, routine: Routine, projectID: UUID)

    var id: String {
        switch self {
        case .create(let projectID): return "create-\(projectID.uuidString)"
        case .edit(let s, _, _): return "edit-\(s.id.uuidString)"
        }
    }
}
