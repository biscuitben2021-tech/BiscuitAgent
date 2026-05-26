import SwiftUI

// MARK: - Scheduled Tasks View
//
// Accessible from the sidebar or Settings. Shows all scheduled tasks with
// their next run time, enable/disable toggles, and last-run status. Includes
// a sheet for creating new scheduled tasks with a visual schedule picker.

struct ScheduledTasksView: View {
    @ObservedObject var scheduler: TaskScheduler
    @State private var showingCreateSheet = false
    @State private var selectedTask: ScheduledTask?
    @State private var showingDeleteConfirmation = false
    @State private var taskToDelete: ScheduledTask?

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Scheduled Tasks")
                    .font(.title2)
                    .fontWeight(.semibold)

                Spacer()

                if scheduler.runningTaskID != nil {
                    Label("Running", systemImage: "bolt.fill")
                        .font(.caption)
                        .foregroundColor(.green)
                }

                Button {
                    showingCreateSheet = true
                } label: {
                    Label("New Task", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(16)

            Divider()

            if scheduler.tasks.isEmpty {
                emptyState
            } else {
                taskList
            }
        }
        .sheet(isPresented: $showingCreateSheet) {
            CreateScheduledTaskSheet(scheduler: scheduler)
        }
        .alert("Delete Task",
               isPresented: $showingDeleteConfirmation,
               presenting: taskToDelete) { task in
            Button("Delete", role: .destructive) {
                scheduler.remove(id: task.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { task in
            // BUG FIX: cap task name interpolation — user-supplied and
            // could be arbitrarily long.
            Text("Are you sure you want to delete '\(String(task.name.prefix(128)))'? This cannot be undone.")
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "calendar.badge.clock")
                .font(.system(size: 48))
                .foregroundColor(.secondary)

            Text("No scheduled tasks")
                .font(.headline)
                .foregroundColor(.secondary)

            Text("Schedule tasks to run automatically at specific times.\nUse /schedule in chat or click 'New Task' above.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            Spacer()
        }
        .padding(40)
    }

    // MARK: - Task List

    private var taskList: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(scheduler.tasks) { task in
                    taskRow(task)
                }
            }
            .padding(16)
        }
    }

    private func taskRow(_ task: ScheduledTask) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header row: name + toggle + actions
            HStack(alignment: .center, spacing: 8) {
                // Running indicator
                if scheduler.runningTaskID == task.id {
                    ProgressView()
                        .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(task.name)
                        .font(.headline)
                        .foregroundColor(task.isEnabled ? .primary : .secondary)

                    Text(task.schedule.displayDescription)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                // Next run time
                if let nextRun = scheduler.nextRunTime(for: task) {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("Next run")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text(formatRelativeDate(nextRun))
                            .font(.caption)
                            .foregroundColor(.blue)
                    }
                }

                // Enable/disable toggle
                Toggle("", isOn: Binding(
                    get: { task.isEnabled },
                    set: { _ in scheduler.toggleEnabled(id: task.id) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)

                // Delete button
                Button {
                    taskToDelete = task
                    showingDeleteConfirmation = true
                } label: {
                    Image(systemName: "trash")
                        .foregroundColor(.red.opacity(0.7))
                }
                .buttonStyle(.plain)
            }

            // Prompt preview
            // BUG FIX: cap user-supplied prompt rendering to defend
            // against TextKit measuring a long task prompt even when
            // lineLimit(2) clips display. the project guardrails anti-pattern #5.
            Text(String(task.prompt.prefix(2048)))
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(2)

            // Last run result
            if let result = task.lastRunResult {
                lastRunResultRow(result)
            }

            // Cost cap
            if let costCap = task.maxCostPerRun {
                HStack(spacing: 4) {
                    Image(systemName: "dollarsign.circle")
                        .font(.caption2)
                    Text(String(format: "Max $%.2f per run", costCap))
                        .font(.caption2)
                }
                .foregroundColor(.secondary)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(scheduler.runningTaskID == task.id ? Color.green.opacity(0.5) : Color.clear, lineWidth: 1)
        )
    }

    private func lastRunResultRow(_ result: ScheduledTaskResult) -> some View {
        HStack(spacing: 6) {
            Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundColor(result.success ? .green : .red)
                .font(.caption)

            Text("Last run: \(result.success ? "Success" : "Failed")")
                .font(.caption2)
                .foregroundColor(result.success ? .green : .red)

            Text("(\(result.durationFormatted))")
                .font(.caption2)
                .foregroundColor(.secondary)

            if let cost = result.costUSD, cost > 0 {
                Text(String(format: "$%.4f", cost))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Spacer()

            if let lastRun = result.completedAt as Date? {
                Text(formatRelativeDate(lastRun))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Formatting

    private func formatRelativeDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Create Scheduled Task Sheet

struct CreateScheduledTaskSheet: View {
    @ObservedObject var scheduler: TaskScheduler
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var prompt = ""
    @State private var scheduleType: ScheduleType = .daily
    @State private var dailyHour = 8
    @State private var dailyMinute = 0
    @State private var weeklyDay = 2 // Monday
    @State private var weeklyHour = 9
    @State private var weeklyMinute = 0
    @State private var intervalValue = 30
    @State private var intervalUnit: IntervalUnit = .minutes
    @State private var cronExpression = "0 2 * * *"
    @State private var onceDatePicker = Date().addingTimeInterval(3600)
    @State private var maxCost: String = ""
    @State private var notifyOnComplete = true
    @State private var validationError: String?

    enum ScheduleType: String, CaseIterable {
        case daily = "Daily"
        case weekly = "Weekly"
        case interval = "Interval"
        case cron = "Cron"
        case once = "One-time"
    }

    enum IntervalUnit: String, CaseIterable {
        case minutes = "Minutes"
        case hours = "Hours"
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("New Scheduled Task")
                    .font(.title3)
                    .fontWeight(.semibold)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Task details
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Task Details")
                            .font(.headline)

                        TextField("Task name", text: $name)
                            .textFieldStyle(.roundedBorder)

                        Text("What should the agent do?")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        TextEditor(text: $prompt)
                            .font(.body)
                            .frame(minHeight: 80)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                            )
                    }

                    Divider()

                    // Schedule type picker
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Schedule")
                            .font(.headline)

                        Picker("Type", selection: $scheduleType) {
                            ForEach(ScheduleType.allCases, id: \.self) { type in
                                Text(type.rawValue).tag(type)
                            }
                        }
                        .pickerStyle(.segmented)

                        scheduleDetailView
                    }

                    Divider()

                    // Options
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Options")
                            .font(.headline)

                        HStack {
                            Text("Max cost per run (USD)")
                                .font(.caption)
                            TextField("No limit", text: $maxCost)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 100)
                        }

                        Toggle("Notify on completion", isOn: $notifyOnComplete)
                    }

                    if let error = validationError {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
                .padding(16)
            }

            Divider()

            // Footer
            HStack {
                // Preview
                if let schedule = buildSchedule() {
                    Text(schedule.displayDescription)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                Button("Create") {
                    createTask()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                          || prompt.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(16)
        }
        .frame(width: 500, height: 500)
    }

    // MARK: - Schedule Detail Views

    @ViewBuilder
    private var scheduleDetailView: some View {
        switch scheduleType {
        case .daily:
            HStack {
                Text("Run at")
                Picker("Hour", selection: $dailyHour) {
                    ForEach(0..<24, id: \.self) { h in
                        Text(String(format: "%d:00", h)).tag(h)
                    }
                }
                .frame(width: 80)
                Text(":")
                Picker("Minute", selection: $dailyMinute) {
                    ForEach([0, 15, 30, 45], id: \.self) { m in
                        Text(String(format: "%02d", m)).tag(m)
                    }
                }
                .frame(width: 60)
                Text("every day")
            }

        case .weekly:
            HStack {
                Text("Run every")
                Picker("Day", selection: $weeklyDay) {
                    Text("Sunday").tag(1)
                    Text("Monday").tag(2)
                    Text("Tuesday").tag(3)
                    Text("Wednesday").tag(4)
                    Text("Thursday").tag(5)
                    Text("Friday").tag(6)
                    Text("Saturday").tag(7)
                }
                .frame(width: 120)
                Text("at")
                Picker("Hour", selection: $weeklyHour) {
                    ForEach(0..<24, id: \.self) { h in
                        Text(String(format: "%d:00", h)).tag(h)
                    }
                }
                .frame(width: 80)
                Text(":")
                Picker("Minute", selection: $weeklyMinute) {
                    ForEach([0, 15, 30, 45], id: \.self) { m in
                        Text(String(format: "%02d", m)).tag(m)
                    }
                }
                .frame(width: 60)
            }

        case .interval:
            HStack {
                Text("Run every")
                TextField("30", value: $intervalValue, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 60)
                Picker("Unit", selection: $intervalUnit) {
                    ForEach(IntervalUnit.allCases, id: \.self) { unit in
                        Text(unit.rawValue).tag(unit)
                    }
                }
                .frame(width: 100)
            }

        case .cron:
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Cron expression:")
                    TextField("0 2 * * *", text: $cronExpression)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 200)
                }

                Text("Format: minute hour day-of-month month day-of-week")
                    .font(.caption2)
                    .foregroundColor(.secondary)

                // Quick presets
                HStack(spacing: 8) {
                    Text("Presets:")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    cronPresetButton("Midnight", expression: "0 0 * * *")
                    cronPresetButton("6 AM", expression: "0 6 * * *")
                    cronPresetButton("Noon", expression: "0 12 * * *")
                    cronPresetButton("Hourly", expression: "0 * * * *")
                    cronPresetButton("Weekdays 9AM", expression: "0 9 * * 1-5")
                }
            }

        case .once:
            DatePicker("Run at:", selection: $onceDatePicker, in: Date()...)
                .datePickerStyle(.field)
        }
    }

    private func cronPresetButton(_ label: String, expression: String) -> some View {
        Button(label) {
            cronExpression = expression
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }

    // MARK: - Actions

    private func buildSchedule() -> TaskSchedule? {
        switch scheduleType {
        case .daily:
            return .daily(hour: dailyHour, minute: dailyMinute)
        case .weekly:
            return .weekly(dayOfWeek: weeklyDay, hour: weeklyHour, minute: weeklyMinute)
        case .interval:
            let seconds: TimeInterval
            switch intervalUnit {
            case .minutes: seconds = Double(intervalValue) * 60
            case .hours: seconds = Double(intervalValue) * 3600
            }
            guard seconds >= 60 else { return nil }
            return .interval(seconds: seconds)
        case .cron:
            guard let cron = CronExpression.parse(cronExpression) else { return nil }
            return .recurring(cron)
        case .once:
            return .once(at: onceDatePicker)
        }
    }

    private func createTask() {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespaces)

        guard !trimmedName.isEmpty else {
            validationError = "Name is required"
            return
        }
        guard !trimmedPrompt.isEmpty else {
            validationError = "Prompt is required"
            return
        }
        guard let schedule = buildSchedule() else {
            validationError = "Invalid schedule configuration"
            return
        }
        // BUG FIX: guard one-time tasks against the user sitting on the
        // sheet long enough for the chosen Date to drift into the past.
        // The DatePicker enforces a lower bound at mount time but does not
        // re-validate at submit time. A task scheduled in the past either
        // fires immediately (surprising) or silently never runs.
        if case .once = scheduleType, onceDatePicker <= Date() {
            validationError = "One-time tasks must be scheduled in the future"
            return
        }
        // BUG FIX: validate cost cap parses cleanly when non-empty.
        // Previously `Double("garbage")` returned nil and silently created
        // a task with no cap, contradicting the user's intent.
        let trimmedMaxCost = maxCost.trimmingCharacters(in: .whitespaces)
        let costCap: Double?
        if trimmedMaxCost.isEmpty {
            costCap = nil
        } else {
            guard let parsed = Double(trimmedMaxCost), parsed > 0 else {
                validationError = "Max cost must be a positive number or empty for no limit"
                return
            }
            costCap = parsed
        }

        scheduler.create(
            name: trimmedName,
            prompt: trimmedPrompt,
            schedule: schedule,
            maxCostPerRun: costCap,
            notifyOnComplete: notifyOnComplete
        )

        dismiss()
    }
}
