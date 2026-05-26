// SchedulePickerSheet.swift — Modal for creating or editing a schedule on a
// routine. Four cadence options — once, daily, weekly, every X hours.
// Location: Sources/Biscuits/Views/Projects/

import SwiftUI

struct SchedulePickerSheet: View {
    let request: SchedulePickerRequest
    @ObservedObject var scheduler: RoutineScheduler
    var onClose: () -> Void

    @State private var cadenceKind: CadenceKind = .daily
    @State private var oneShotDate: Date = Date().addingTimeInterval(60 * 60)
    @State private var hour: Int = 9
    @State private var minute: Int = 0
    @State private var weekday: Int = 2 // Monday
    @State private var everyHours: Int = 6
    // BUG FIX: surface scheduler.create() / update() failures so the user
    // knows the schedule was NOT saved when persistence fails. Previously the
    // sheet ignored the optional return from `scheduler.create` and closed
    // silently, leaving the user thinking the schedule was created.
    @State private var saveError: String?

    private var routine: Routine {
        switch request {
        case .create(let r): return r
        case .edit(_, let r): return r
        }
    }

    private var isEdit: Bool {
        if case .edit = request { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(isEdit ? "Edit schedule" : "Schedule '\(routine.title)'")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("Cadence", selection: $cadenceKind) {
                        ForEach(CadenceKind.allCases) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch cadenceKind {
                    case .once:
                        // BUG FIX: constrain one-shot date to the future so
                        // users can't accidentally schedule a fire in the past
                        // (which would trip the scheduler into running
                        // immediately on the next 30s tick — a surprising
                        // foot-gun for "scheduled" UX).
                        DatePicker("Run at", selection: $oneShotDate, in: Date()...)
                    case .daily:
                        timePicker
                    case .weekdays:
                        timePicker
                        Text("Fires Monday–Friday at the chosen time. Skips Saturday and Sunday.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    case .weekly:
                        Picker("Day of week", selection: $weekday) {
                            ForEach(1...7, id: \.self) { i in
                                Text(weekdayName(i)).tag(i)
                            }
                        }
                        timePicker
                    case .everyHours:
                        Stepper("Every \(everyHours) hour\(everyHours == 1 ? "" : "s")",
                                value: $everyHours, in: 1...168)
                        Text("Counts forward from when you save the schedule. Minimum interval is 1 hour.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding()
            }
            Divider()
            // BUG FIX: surface persistence failures inline so a failed save
            // doesn't silently close the sheet.
            if let saveError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(saveError)
                        .font(.caption)
                        .foregroundColor(.red)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
            }
            HStack {
                Spacer()
                Button("Cancel", action: onClose)
                Button(isEdit ? "Save schedule" : "Create schedule") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding()
        }
        .onAppear {
            if case .edit(let schedule, _) = request {
                switch schedule.cadence {
                case .once(let date):
                    cadenceKind = .once
                    oneShotDate = date
                case .daily(let h, let m):
                    cadenceKind = .daily
                    hour = h
                    minute = m
                case .weekdays(let h, let m):
                    cadenceKind = .weekdays
                    hour = h
                    minute = m
                case .weekly(let dow, let h, let m):
                    cadenceKind = .weekly
                    weekday = dow
                    hour = h
                    minute = m
                case .everyHours(let n):
                    cadenceKind = .everyHours
                    everyHours = n
                }
            }
        }
    }

    private var timePicker: some View {
        HStack {
            Picker("Hour", selection: $hour) {
                ForEach(0..<24) { h in
                    Text(String(format: "%02d", h)).tag(h)
                }
            }
            .frame(width: 80)
            Text(":")
            Picker("Minute", selection: $minute) {
                ForEach([0, 15, 30, 45], id: \.self) { m in
                    Text(String(format: "%02d", m)).tag(m)
                }
            }
            .frame(width: 80)
        }
    }

    private func save() {
        let cadence: RoutineCadence
        switch cadenceKind {
        case .once: cadence = .once(at: oneShotDate)
        case .daily: cadence = .daily(hour: hour, minute: minute)
        case .weekdays: cadence = .weekdays(hour: hour, minute: minute)
        case .weekly: cadence = .weekly(weekday: weekday, hour: hour, minute: minute)
        case .everyHours: cadence = .everyHours(max(1, everyHours))
        }
        switch request {
        case .create(let routine):
            // BUG FIX: don't dismiss the sheet on persistence failure — show
            // the error so the user knows the schedule was NOT created.
            guard scheduler.create(
                routineID: routine.id,
                projectID: routine.projectID,
                cadence: cadence
            ) != nil else {
                saveError = scheduler.lastError ?? "Failed to create schedule."
                return
            }
        case .edit(let schedule, _):
            var updated = schedule
            updated.cadence = cadence
            // BUG FIX: same as above for the edit path.
            guard scheduler.update(updated) else {
                saveError = scheduler.lastError ?? "Failed to update schedule."
                return
            }
        }
        onClose()
    }

    private func weekdayName(_ index: Int) -> String {
        let names = ["", "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        return (index >= 1 && index <= 7) ? names[index] : "Day \(index)"
    }

    private enum CadenceKind: String, CaseIterable, Identifiable {
        case once, daily, weekdays, weekly, everyHours
        var id: String { rawValue }
        var label: String {
            switch self {
            case .once: return "Once"
            case .daily: return "Daily"
            case .weekdays: return "Weekdays"
            case .weekly: return "Weekly"
            case .everyHours: return "Every X hours"
            }
        }
    }
}
