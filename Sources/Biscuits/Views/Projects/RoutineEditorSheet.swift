// RoutineEditorSheet.swift — Modal for creating or editing a Routine.
// Mirrors the Codex / Claude reference layout: Name, Description, Instructions
// (with inline "Ask permissions" + "Select folder / Worktree" controls), then
// a Schedule strip (Manual / Hourly / Daily / Weekdays / Weekly) with an
// inline time picker. One sheet — saves both the routine and its initial
// recurring schedule in a single Create action.
//
// One-time scheduled fires (a single agent task that runs once at a specific
// datetime) live in the sibling `ScheduleEditorSheet`. Here, "Schedule" means
// recurring cadence only — no one-shot variant. The distinction is what the
// user sees: Routines = repeated work, Schedules = one-time at a moment.
//
// Location: Sources/Biscuits/Views/Projects/

import SwiftUI

struct RoutineEditorSheet: View {
    let request: RoutineEditorRequest
    @ObservedObject var routineStore: RoutineStore
    @ObservedObject var runStore: RoutineRunStore
    @ObservedObject var scheduler: RoutineScheduler
    var onClose: () -> Void

    @State private var name: String = ""
    @State private var routineDescription: String = ""
    @State private var instructions: String = ""
    @State private var approvalMode: RoutineApprovalMode = .inherit
    @State private var cadenceKind: RecurringCadenceKind = .daily
    @State private var hour: Int = 9
    @State private var minute: Int = 0
    @State private var weekday: Int = 2 // Monday
    @State private var everyHours: Int = 6
    @State private var workspaceFile: Bool = false
    @State private var notification: Bool = false
    @State private var outputFilePath: String = ""
    @State private var workflowSteps: [RoutineWorkflowStep] = []
    @State private var expandedWorkflowStepIDs: Set<UUID> = []
    @State private var workflowTweak: String = ""
    @State private var costTriggerEnabled: Bool = false
    @State private var costLimitText: String = ""
    @State private var costTriggerAction: RoutineCostTriggerAction = .warn
    @State private var didHydrate: Bool = false

    /// When editing an existing routine that already has a schedule, we
    /// preserve the schedule's ID so we update rather than create.
    @State private var existingScheduleID: UUID? = nil

    private var projectID: UUID {
        switch request {
        case .create(let projectID): return projectID
        case .edit(let routine): return routine.projectID
        }
    }

    private var isEdit: Bool {
        if case .edit = request { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Breadcrumb header — "Workflows / New local workflow".
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundColor(AnthropicTheme.accent)
                Text("Workflows")
                    .foregroundColor(AnthropicTheme.muted)
                Text("/")
                    .foregroundColor(AnthropicTheme.muted.opacity(0.5))
                Text(isEdit ? "Edit workflow" : "New local workflow")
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
                    // Info banner — matches the Claude reference's
                    // "Local routines only run while your computer is awake."
                    HStack(spacing: 8) {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundColor(AnthropicTheme.muted)
                        Text("Workflow routines only run while Biscuits is open. Close the app and cadence triggers pause until you reopen it.")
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
                        TextField("daily-code-review", text: $name)
                            .textFieldStyle(.plain)
                            .font(AnthropicTheme.sans(14))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(AnthropicTheme.raised.opacity(0.45))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(AnthropicTheme.hairline.opacity(0.4), lineWidth: 0.6)
                            )
                    }

                    field(label: "Description", required: true) {
                        TextField("Review yesterday's commits and flag anything concerning", text: $routineDescription)
                            .textFieldStyle(.plain)
                            .font(AnthropicTheme.sans(14))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(AnthropicTheme.raised.opacity(0.45))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(AnthropicTheme.hairline.opacity(0.4), lineWidth: 0.6)
                            )
                    }

                    field(label: "Instructions", required: false) {
                        instructionsCard
                    }

                    workflowSection

                    scheduleSection
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }

            Divider().opacity(0.4)

            HStack {
                Spacer()
                Button("Cancel", action: onClose)
                    .buttonStyle(.bordered)
                Button(isEdit ? "Save" : "Create") {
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
        .onAppear {
            hydrate()
            didHydrate = true
        }
        .onChange(of: name) { _ in regenerateWorkflowIfNeeded() }
        .onChange(of: routineDescription) { _ in regenerateWorkflowIfNeeded() }
        .onChange(of: instructions) { _ in regenerateWorkflowIfNeeded() }
    }

    // MARK: - Sections

    /// Combined instructions text editor with inline approval mode + folder
    /// selector at the bottom (matching the reference card).
    @ViewBuilder
    private var instructionsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextEditor(text: $instructions)
                .scrollContentBackground(.hidden)
                .font(AnthropicTheme.sans(14))
                .frame(minHeight: 160, maxHeight: 260)
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .overlay(alignment: .topLeading) {
                    if instructions.isEmpty {
                        Text("Look at the commits from the last 24 hours. Summarize what changed, call out any risky patterns or missing tests, and note anything worth following up on.")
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
                            // BUG FIX (LOW): replace the conditional
                            // Label/Text with a uniform HStack so both
                            // branches have the same structure. The
                            // original conditional was correct but
                            // fragile — a future refactor reintroducing
                            // `Label(systemImage: "")` for the unselected
                            // row would crash SF Symbol lookup. Rendering
                            // an SF Symbol on both branches (using a
                            // transparent placeholder for unselected
                            // rows) removes the temptation entirely.
                            HStack {
                                Image(systemName: "checkmark")
                                    .opacity(approvalMode == mode ? 1 : 0)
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
                .help("Show a macOS notification when this routine finishes")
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
    private var workflowSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Workflow")
                        .font(AnthropicTheme.sans(13, weight: .semibold))
                        .foregroundColor(AnthropicTheme.ink)
                    Text("The agent follows these steps every run. Schedule only controls when this workflow starts.")
                        .font(AnthropicTheme.sans(11))
                        .foregroundColor(AnthropicTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button {
                    regenerateWorkflow(force: true)
                } label: {
                    Label("Regenerate", systemImage: "arrow.clockwise")
                        .font(AnthropicTheme.sans(11, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                workflowMetaPill(icon: "bolt.horizontal", text: triggerSummary)
                workflowMetaPill(icon: "checkmark.seal", text: learningSummary)
                Spacer(minLength: 8)
            }

            costTriggerRow

            VStack(spacing: 8) {
                ForEach(workflowSteps) { step in
                    workflowStepRow(step)
                }
            }

            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .foregroundColor(AnthropicTheme.muted)
                TextField("Tell Biscuits how to tweak this workflow", text: $workflowTweak)
                    .textFieldStyle(.plain)
                    .font(AnthropicTheme.sans(13))
                Button("Apply") {
                    applyWorkflowTweak()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(workflowTweak.trimmedBiscuitsValue.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(AnthropicTheme.raised.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(AnthropicTheme.hairline.opacity(0.35), lineWidth: 0.6)
            )

            runHistorySection
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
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
    private var costTriggerRow: some View {
        HStack(spacing: 10) {
            Toggle(isOn: $costTriggerEnabled) {
                HStack(spacing: 5) {
                    Image(systemName: "dollarsign.circle")
                    Text("Cost trigger")
                }
                .font(AnthropicTheme.sans(12, weight: .medium))
            }
            .toggleStyle(.switch)
            .controlSize(.mini)

            if costTriggerEnabled {
                TextField("0.50", text: $costLimitText)
                    .textFieldStyle(.plain)
                    .font(AnthropicTheme.sans(12))
                    .frame(width: 64)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(AnthropicTheme.paper, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(AnthropicTheme.hairline.opacity(0.4), lineWidth: 0.6)
                    )

                Picker("", selection: $costTriggerAction) {
                    ForEach(RoutineCostTriggerAction.allCases) { action in
                        Text(action.displayName).tag(action)
                    }
                }
                .labelsHidden()
                .frame(width: 112)
            }

            Spacer()
        }
        .foregroundColor(AnthropicTheme.ink.opacity(0.8))
    }

    private func workflowStepRow(_ step: RoutineWorkflowStep) -> some View {
        DisclosureGroup(isExpanded: workflowExpansionBinding(for: step.id)) {
            VStack(alignment: .leading, spacing: 8) {
                Text(step.summary)
                    .font(AnthropicTheme.sans(12))
                    .foregroundColor(AnthropicTheme.ink.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)

                if !step.inputs.isEmpty {
                    detailLine(label: "Inputs", value: step.inputs.joined(separator: ", "))
                }
                if !step.successCriteria.isEmpty {
                    detailLine(label: "Done when", value: step.successCriteria)
                }
                if !step.tools.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Tools")
                            .font(AnthropicTheme.sans(11, weight: .semibold))
                            .foregroundColor(AnthropicTheme.muted)
                        FlowPills(items: step.tools)
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            HStack(spacing: 8) {
                Text("\(step.order)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(AnthropicTheme.accent)
                    .frame(width: 22, height: 22)
                    .background(AnthropicTheme.accent.opacity(0.12), in: Circle())
                Text(step.title)
                    .font(AnthropicTheme.sans(13, weight: .semibold))
                    .foregroundColor(AnthropicTheme.ink)
                    .lineLimit(1)
                Spacer()
                if !step.tools.isEmpty {
                    Text("\(step.tools.count) tools")
                        .font(AnthropicTheme.sans(11))
                        .foregroundColor(AnthropicTheme.muted)
                }
            }
        }
        .padding(10)
        .background(AnthropicTheme.raised.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(AnthropicTheme.hairline.opacity(0.35), lineWidth: 0.6)
        )
    }

    private var runHistorySection: some View {
        let runs = recentRuns
        return VStack(alignment: .leading, spacing: 8) {
            Text("Run history")
                .font(AnthropicTheme.sans(12, weight: .semibold))
                .foregroundColor(AnthropicTheme.ink)
            if runs.isEmpty {
                Text("No runs yet. After three successful runs this becomes a learned workflow.")
                    .font(AnthropicTheme.sans(11))
                    .foregroundColor(AnthropicTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(runs.prefix(4)) { run in
                    HStack(spacing: 8) {
                        Image(systemName: run.status.systemImage)
                            .foregroundColor(statusColor(run.status))
                            .frame(width: 16)
                        Text(run.status.displayLabel)
                            .font(AnthropicTheme.sans(11, weight: .medium))
                            .foregroundColor(AnthropicTheme.ink)
                        Text(relative(run.createdAt))
                            .font(AnthropicTheme.sans(11))
                            .foregroundColor(AnthropicTheme.muted)
                        Spacer()
                        if let cost = run.actualCostUSD, cost > 0 {
                            Text(String(format: "$%.4f", cost))
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(AnthropicTheme.muted)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var scheduleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Schedule")
                .font(AnthropicTheme.sans(13, weight: .semibold))
                .foregroundColor(AnthropicTheme.ink)

            HStack(spacing: 6) {
                ForEach(RecurringCadenceKind.allCases) { kind in
                    CadencePill(
                        label: kind.label,
                        isSelected: cadenceKind == kind,
                        action: { cadenceKind = kind }
                    )
                }
            }

            cadenceDetailRow

            Text(scheduleFootnote)
                .font(AnthropicTheme.sans(11))
                .foregroundColor(AnthropicTheme.muted.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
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
    private var cadenceDetailRow: some View {
        switch cadenceKind {
        case .manual:
            HStack(spacing: 6) {
                Image(systemName: "hand.tap")
                    .foregroundColor(AnthropicTheme.muted)
                Text("Only runs when you click Run now.")
                    .foregroundColor(AnthropicTheme.muted)
            }
            .font(AnthropicTheme.sans(12))
        case .hourly:
            HStack(spacing: 8) {
                Text("Every")
                    .foregroundColor(AnthropicTheme.ink.opacity(0.78))
                Stepper(value: $everyHours, in: 1...168) {
                    Text(everyHours == 1 ? "hour" : "\(everyHours) hours")
                        .foregroundColor(AnthropicTheme.ink)
                }
                .controlSize(.small)
                .fixedSize()
            }
            .font(AnthropicTheme.sans(13))
        case .daily:
            timeRow
        case .weekdays:
            timeRow
        case .weekly:
            HStack(spacing: 12) {
                weekdayMenu
                timeRow
            }
        }
    }

    @ViewBuilder
    private var timeRow: some View {
        HStack(spacing: 8) {
            Text("At")
                .foregroundColor(AnthropicTheme.ink.opacity(0.78))
                .font(AnthropicTheme.sans(13))
            DatePicker(
                "",
                selection: timeBinding,
                displayedComponents: .hourAndMinute
            )
            .labelsHidden()
            .datePickerStyle(.compact)
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private var weekdayMenu: some View {
        Menu {
            ForEach(1...7, id: \.self) { i in
                Button {
                    weekday = i
                } label: {
                    // BUG FIX: empty systemImage string yields an invalid
                    // SF Symbol lookup. Use Text for unselected weekday rows
                    // so SwiftUI never sees `Image(systemName: "")`.
                    if weekday == i {
                        Label(weekdayName(i), systemImage: "checkmark")
                    } else {
                        Text(weekdayName(i))
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(weekdayName(weekday))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .font(AnthropicTheme.sans(13))
            .foregroundColor(AnthropicTheme.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(AnthropicTheme.raised.opacity(0.5))
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var timeBinding: Binding<Date> {
        Binding(
            get: {
                // BUG FIX: building a Date from only `.hour` + `.minute`
                // produces a date with year=0001 (or fails entirely depending
                // on the calendar), which the macOS DatePicker renders as
                // a blank field. Anchor the picker to today and overlay the
                // chosen hour/minute so the user sees their selection
                // reflected correctly on every redraw.
                let cal = Calendar.current
                let now = Date()
                return cal.date(
                    bySettingHour: clamp(hour, 0, 23),
                    minute: clamp(minute, 0, 59),
                    second: 0,
                    of: now
                ) ?? now
            },
            set: { newValue in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: newValue)
                hour = comps.hour ?? 9
                minute = comps.minute ?? 0
            }
        )
    }

    // MARK: - Field helper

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

    // MARK: - Helpers

    @ViewBuilder
    private func workflowMetaPill(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(text).lineLimit(1)
        }
        .font(AnthropicTheme.sans(11, weight: .medium))
        .foregroundColor(AnthropicTheme.muted)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(AnthropicTheme.raised.opacity(0.45), in: Capsule())
    }

    @ViewBuilder
    private func detailLine(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(AnthropicTheme.sans(11, weight: .semibold))
                .foregroundColor(AnthropicTheme.muted)
            Text(value)
                .font(AnthropicTheme.sans(12))
                .foregroundColor(AnthropicTheme.ink.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var triggerSummary: String {
        switch cadenceKind {
        case .manual:
            return "Manual trigger"
        case .hourly:
            return everyHours == 1 ? "Every hour" : "Every \(everyHours) hours"
        case .daily:
            return String(format: "Daily %02d:%02d", hour, minute)
        case .weekdays:
            return String(format: "Weekdays %02d:%02d", hour, minute)
        case .weekly:
            return "\(weekdayName(weekday)) \(String(format: "%02d:%02d", hour, minute))"
        }
    }

    private var learningSummary: String {
        guard case .edit(let routine) = request else { return "Learning starts after first run" }
        if routine.isLearnedWorkflow { return "Learned workflow" }
        return "Learning \(routine.learningProgressCount)/3"
    }

    private var recentRuns: [RoutineRun] {
        guard case .edit(let routine) = request else { return [] }
        return runStore.runs(in: routine.projectID)
            .filter { $0.routineID == routine.id }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private func workflowExpansionBinding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { expandedWorkflowStepIDs.contains(id) },
            set: { expanded in
                if expanded {
                    expandedWorkflowStepIDs.insert(id)
                } else {
                    expandedWorkflowStepIDs.remove(id)
                }
            }
        )
    }

    private func regenerateWorkflowIfNeeded() {
        guard didHydrate else { return }
        regenerateWorkflow(force: false)
    }

    private func regenerateWorkflow(force: Bool) {
        let generated = RoutineWorkflowPlanner.makeSteps(
            title: name,
            description: routineDescription,
            instructions: instructions
        )
        if force || workflowSteps.isEmpty {
            workflowSteps = generated
            expandedWorkflowStepIDs = Set(generated.prefix(1).map(\.id))
        } else {
            workflowSteps = generated
        }
    }

    private func applyWorkflowTweak() {
        let tweak = workflowTweak.trimmedBiscuitsValue
        guard !tweak.isEmpty else { return }
        workflowSteps = RoutineWorkflowPlanner.applyTweak(tweak, to: workflowSteps)
        if let last = workflowSteps.last {
            expandedWorkflowStepIDs.insert(last.id)
        }
        workflowTweak = ""
    }

    private func costTriggerFromFields() -> RoutineCostTrigger? {
        guard costTriggerEnabled else { return nil }
        let cleaned = costLimitText
            .replacingOccurrences(of: "$", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(cleaned), value > 0 else { return nil }
        return RoutineCostTrigger(maxUSD: value, action: costTriggerAction)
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

    private var canSave: Bool {
        !name.trimmedBiscuitsValue.isEmpty &&
        !routineDescription.trimmedBiscuitsValue.isEmpty
    }

    private var scheduleFootnote: String {
        switch cadenceKind {
        case .manual:
            return "Stays in your routines list ready to fire on demand."
        case .hourly:
            return "Counts forward from when you save. Minimum interval is 1 hour."
        case .daily:
            return "Fires once a day at the chosen local time."
        case .weekdays:
            return "Fires Monday–Friday at the chosen local time. Skips weekends."
        case .weekly:
            return "Fires once a week on the chosen day at the chosen local time."
        }
    }

    private func approvalModeShortLabel(_ mode: RoutineApprovalMode) -> String {
        switch mode {
        case .inherit: return "Ask permissions"
        case .alwaysAuto: return "Always auto-run"
        case .alwaysAsk: return "Always ask"
        }
    }

    private func weekdayName(_ index: Int) -> String {
        let names = ["", "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        return (index >= 1 && index <= 7) ? names[index] : "Day \(index)"
    }

    private func hydrate() {
        guard case .edit(let routine) = request else {
            regenerateWorkflow(force: true)
            return
        }
        name = routine.title
        routineDescription = routine.routineDescription
        instructions = routine.prompt
        approvalMode = routine.approvalMode
        workspaceFile = routine.outputDestinations.contains(.workspaceFile)
        notification = routine.outputDestinations.contains(.notification)
        outputFilePath = routine.outputFilePath
        workflowSteps = routine.sortedWorkflowSteps.isEmpty
            ? RoutineWorkflowPlanner.makeSteps(
                title: routine.title,
                description: routine.routineDescription,
                instructions: routine.prompt
            )
            : routine.sortedWorkflowSteps
        expandedWorkflowStepIDs = Set(workflowSteps.prefix(1).map(\.id))
        if let trigger = routine.workflowCostTrigger, trigger.maxUSD > 0 {
            costTriggerEnabled = true
            costLimitText = String(format: "%.2f", trigger.maxUSD)
            costTriggerAction = trigger.action
        } else {
            costTriggerEnabled = false
            costLimitText = ""
            costTriggerAction = .warn
        }

        // Hydrate cadence from the first non-one-time schedule attached to
        // this routine. One-time fires live in `ScheduleEditorSheet`, so we
        // skip them here and fall back to .manual when none exist.
        let recurring = scheduler.schedules(forRoutine: routine.id)
            .first(where: { !$0.cadence.isOneTime })
        if let schedule = recurring {
            existingScheduleID = schedule.id
            switch schedule.cadence {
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
                cadenceKind = .hourly
                everyHours = n
            case .once:
                // Defensive — filtered above, but keep the switch exhaustive.
                cadenceKind = .manual
            }
        } else {
            cadenceKind = .manual
        }
    }

    private func save() {
        let trimmedName = name.trimmedBiscuitsValue
        let trimmedDescription = routineDescription.trimmedBiscuitsValue
        guard !trimmedName.isEmpty, !trimmedDescription.isEmpty else { return }

        var outputs: Set<RoutineOutputDestination> = [.taskHistory]
        if workspaceFile { outputs.insert(.workspaceFile) }
        if notification { outputs.insert(.notification) }

        let savedRoutine: Routine?
        switch request {
        case .create(let projectID):
            guard let created = routineStore.create(
                projectID: projectID,
                title: trimmedName,
                prompt: instructions,
                routineDescription: trimmedDescription
            ) else { return }
            var updated = created
            updated.approvalMode = approvalMode
            updated.outputDestinations = outputs
            updated.outputFilePath = outputFilePath
            updated.workflowSteps = workflowSteps
            updated.workflowCostTrigger = costTriggerFromFields()
            _ = routineStore.update(updated)
            savedRoutine = updated
        case .edit(let original):
            var updated = original
            updated.title = trimmedName
            updated.routineDescription = trimmedDescription
            updated.prompt = instructions
            updated.approvalMode = approvalMode
            updated.outputDestinations = outputs
            updated.outputFilePath = outputFilePath
            updated.workflowSteps = workflowSteps
            updated.workflowCostTrigger = costTriggerFromFields()
            _ = routineStore.update(updated)
            savedRoutine = updated
        }

        if let routine = savedRoutine {
            applyCadence(to: routine)
        }
        onClose()
    }

    /// Translate the picker state into a `RoutineCadence` (recurring only —
    /// one-shot fires live in `ScheduleEditorSheet`) and persist it. When the
    /// user picked Manual, drop any existing recurring schedule.
    private func applyCadence(to routine: Routine) {
        if cadenceKind == .manual {
            if let id = existingScheduleID {
                _ = scheduler.delete(id: id)
                existingScheduleID = nil
            }
            return
        }

        let cadence: RoutineCadence
        switch cadenceKind {
        case .manual:
            return
        case .hourly:
            cadence = .everyHours(max(1, everyHours))
        case .daily:
            cadence = .daily(hour: clamp(hour, 0, 23), minute: clamp(minute, 0, 59))
        case .weekdays:
            cadence = .weekdays(hour: clamp(hour, 0, 23), minute: clamp(minute, 0, 59))
        case .weekly:
            cadence = .weekly(
                weekday: clamp(weekday, 1, 7),
                hour: clamp(hour, 0, 23),
                minute: clamp(minute, 0, 59)
            )
        }

        if let id = existingScheduleID,
           var schedule = scheduler.schedules.first(where: { $0.id == id }) {
            schedule.cadence = cadence
            _ = scheduler.update(schedule)
        } else if let created = scheduler.create(
            routineID: routine.id,
            projectID: routine.projectID,
            cadence: cadence
        ) {
            existingScheduleID = created.id
        }
    }

    private func clamp(_ value: Int, _ lo: Int, _ hi: Int) -> Int {
        max(lo, min(hi, value))
    }
}

// MARK: - Cadence pill

private struct CadencePill: View {
    let label: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(AnthropicTheme.sans(12, weight: .medium))
                .foregroundColor(isSelected ? AnthropicTheme.ink : AnthropicTheme.muted)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(isSelected ? AnthropicTheme.raised.opacity(0.9) : Color.clear)
                )
                .overlay(
                    Capsule()
                        .stroke(
                            isSelected ? AnthropicTheme.hairline.opacity(0.5) : AnthropicTheme.hairline.opacity(0.25),
                            lineWidth: 0.6
                        )
                )
        }
        .buttonStyle(.plain)
    }
}

private struct FlowPills: View {
    let items: [String]

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 88), spacing: 6)],
            alignment: .leading,
            spacing: 6
        ) {
            ForEach(items, id: \.self) { item in
                Text(item)
                    .font(.caption2.monospaced())
                    .foregroundColor(AnthropicTheme.ink.opacity(0.8))
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AnthropicTheme.paper.opacity(0.8), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(AnthropicTheme.hairline.opacity(0.35), lineWidth: 0.5)
                    )
            }
        }
    }
}

// MARK: - Recurring cadence enum (sheet-only)

/// Which recurring cadence the user picked in the schedule strip. Local to
/// the editor — the persistence layer uses `RoutineCadence`, which has the
/// extra `.once` case that lives in `ScheduleEditorSheet` rather than here.
private enum RecurringCadenceKind: String, CaseIterable, Identifiable {
    case manual, hourly, daily, weekdays, weekly

    var id: String { rawValue }
    var label: String {
        switch self {
        case .manual: return "Manual"
        case .hourly: return "Hourly"
        case .daily: return "Daily"
        case .weekdays: return "Weekdays"
        case .weekly: return "Weekly"
        }
    }
}
