import SwiftUI

// MARK: - Autonomous Task View
//
// Displays the progress of an AutonomousTaskRunner execution in a CI/CD-style
// pipeline view. Shows:
// - Phase list with status indicators (planning, executing, reviewing, debugging)
// - Live streaming progress log
// - Estimated time remaining
// - Cost so far / budget remaining
// - Pause / Cancel / Resume controls
// - Keep-alive and execution mode indicators

struct AutonomousTaskView: View {
    @ObservedObject var runner: AutonomousTaskRunner
    @ObservedObject var backgroundEngine: BackgroundTaskEngine

    @State private var isLogExpanded = true
    @State private var autoScrollLog = true

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            HSplitView {
                phasePipelineView
                    .frame(minWidth: 240, maxWidth: 320)
                progressLogView
                    .frame(minWidth: 300)
            }
            Divider()
            controlBar
        }
        .frame(minWidth: 600, minHeight: 400)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            // State indicator
            stateIndicator

            Spacer()

            // Time estimate
            if let estimate = runner.estimatedTimeRemainingFormatted {
                Label(estimate, systemImage: "clock")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // Cost indicator
            if runner.totalCostUSD > 0 {
                Label(String(format: "$%.4f", runner.totalCostUSD), systemImage: "dollarsign.circle")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // Execution mode badge
            executionModeBadge

            // Keep-alive indicator
            if backgroundEngine.keepAlive.isActive {
                Label("Keep-alive", systemImage: "bolt.shield.fill")
                    .font(.caption2)
                    .foregroundColor(.green)
                    .help("System sleep is prevented while this task runs")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var stateIndicator: some View {
        HStack(spacing: 6) {
            switch runner.state {
            case .idle:
                Image(systemName: "circle")
                    .foregroundColor(.secondary)
                Text("Idle")
                    .foregroundColor(.secondary)

            case .planning:
                ProgressView()
                    .controlSize(.small)
                Text("Planning...")
                    .foregroundColor(.blue)

            case .executing(let phase, let total):
                ProgressView()
                    .controlSize(.small)
                Text("Executing phase \(phase + 1) of \(total)")
                    .foregroundColor(.blue)

            case .reviewing(let phase):
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.orange)
                Text("Reviewing phase \(phase + 1)")
                    .foregroundColor(.orange)

            case .debugging(let phase, let attempt):
                Image(systemName: "wrench.and.screwdriver")
                    .foregroundColor(.yellow)
                Text("Debugging phase \(phase + 1) (attempt \(attempt))")
                    .foregroundColor(.yellow)

            case .advancing:
                Image(systemName: "arrow.right")
                    .foregroundColor(.blue)
                Text("Advancing to next phase")
                    .foregroundColor(.blue)

            case .paused:
                Image(systemName: "pause.circle.fill")
                    .foregroundColor(.orange)
                Text("Paused")
                    .foregroundColor(.orange)

            case .completed:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                Text("Completed")
                    .foregroundColor(.green)

            case .failed(let reason):
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.red)
                Text("Failed")
                    .foregroundColor(.red)
                    // BUG FIX: cap help tooltip text — agent-supplied
                    // reason could be arbitrarily long.
                    .help(String(reason.prefix(512)))
            }
        }
        .font(.headline)
    }

    private var executionModeBadge: some View {
        Label(backgroundEngine.currentMode.displayLabel,
              systemImage: backgroundEngine.currentMode.iconName)
            .font(.caption2)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(executionModeColor.opacity(0.15))
            .cornerRadius(4)
            .foregroundColor(executionModeColor)
    }

    private var executionModeColor: Color {
        switch backgroundEngine.currentMode {
        case .foreground: return .blue
        case .background: return .purple
        case .lowPower: return .green
        case .scheduled: return .orange
        }
    }

    // MARK: - Phase Pipeline

    private var phasePipelineView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(runner.phases) { phase in
                    phaseRow(phase)
                    if phase.index < runner.phases.count - 1 {
                        phaseConnector(isActive: phase.status == .completed)
                    }
                }
            }
            .padding(16)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func phaseRow(_ phase: TaskPhase) -> some View {
        HStack(alignment: .top, spacing: 10) {
            // Status icon
            phaseIcon(phase)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(phase.name)
                        .font(.headline)
                        .foregroundColor(phaseTextColor(phase))

                    if phase.debugAttempts > 0 {
                        Text("(\(phase.debugAttempts) fix\(phase.debugAttempts == 1 ? "" : "es"))")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }

                // BUG FIX: cap agent-supplied text to avoid TextKit measuring
                // the full string even when lineLimit(2) clips display.
                // the project guardrails anti-pattern #5.
                Text(String(phase.description.prefix(2048)))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)

                if let result = phase.result {
                    // BUG FIX: same cap reasoning for phase summary.
                    Text(String(result.prefix(1024)))
                        .font(.caption2)
                        .foregroundColor(.green)
                        .lineLimit(1)
                }

                if let errors = phase.reviewErrors, phase.status == .failed {
                    // BUG FIX: convert Substring to String so SwiftUI binds
                    // a stable type; keep the 100-char cap.
                    Text(String(errors.prefix(100)))
                        .font(.caption2)
                        .foregroundColor(.red)
                        .lineLimit(2)
                }

                if let started = phase.startedAt, let completed = phase.completedAt {
                    let duration = completed.timeIntervalSince(started)
                    Text(formatDuration(duration))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            phase.index == runner.currentPhaseIndex && !phase.status.isTerminal
                ? Color.accentColor.opacity(0.08)
                : Color.clear
        )
        .cornerRadius(6)
    }

    @ViewBuilder
    private func phaseIcon(_ phase: TaskPhase) -> some View {
        switch phase.status {
        case .pending:
            Image(systemName: "circle")
                .foregroundColor(.secondary)
        case .executing:
            ProgressView()
                .controlSize(.small)
        case .reviewing:
            Image(systemName: "magnifyingglass.circle.fill")
                .foregroundColor(.orange)
        case .debugging:
            Image(systemName: "wrench.and.screwdriver.fill")
                .foregroundColor(.yellow)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundColor(.red)
        case .skipped:
            Image(systemName: "forward.fill")
                .foregroundColor(.secondary)
        }
    }

    private func phaseTextColor(_ phase: TaskPhase) -> Color {
        switch phase.status {
        case .pending: return .secondary
        case .executing, .reviewing, .debugging: return .primary
        case .completed: return .green
        case .failed: return .red
        case .skipped: return .secondary
        }
    }

    private func phaseConnector(isActive: Bool) -> some View {
        HStack {
            Spacer().frame(width: 11)
            Rectangle()
                .fill(isActive ? Color.green : Color.secondary.opacity(0.3))
                .frame(width: 2, height: 20)
            Spacer()
        }
    }

    // MARK: - Progress Log

    private var progressLogView: some View {
        VStack(spacing: 0) {
            // Log header
            HStack {
                Text("Activity Log")
                    .font(.headline)

                Spacer()

                Toggle("Auto-scroll", isOn: $autoScrollLog)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            // Log entries
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        // BUG FIX: cap rendered entries at 200 to avoid
                        // unbounded LazyVStack growth on long-running tasks.
                        // Full log is preserved on the runner; the view
                        // only renders the most recent slice (matches
                        // user's mental model of an "activity tail").
                        ForEach(renderedLogEntries) { entry in
                            logEntryRow(entry)
                                .id(entry.id)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: runner.progressLog.count) { _ in
                    if autoScrollLog, let lastID = renderedLogEntries.last?.id {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    /// BUG FIX: bounded slice of the runner's progress log so the
    /// LazyVStack never has to lay out an unbounded list. Cap is generous
    /// (200 entries) and keeps the most recent tail, which is what the
    /// auto-scroll-to-bottom UX cares about.
    private var renderedLogEntries: [ProgressEntry] {
        let cap = 200
        let log = runner.progressLog
        if log.count <= cap { return log }
        return Array(log.suffix(cap))
    }

    private func logEntryRow(_ entry: ProgressEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            // Timestamp
            Text(formatLogTime(entry.timestamp))
                .font(.system(.caption2, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 60, alignment: .trailing)

            // Category indicator
            Circle()
                .fill(logCategoryColor(entry.category))
                .frame(width: 6, height: 6)
                .padding(.top, 4)

            // Message
            // BUG FIX: cap per-message render to 2 KB. Full message is
            // preserved on `entry.message` for copy/export use cases.
            Text(String(entry.message.prefix(2048)))
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(logCategoryColor(entry.category))
                .textSelection(.enabled)

            Spacer()
        }
        .padding(.vertical, 1)
    }

    private func logCategoryColor(_ category: ProgressEntry.Category) -> Color {
        switch category {
        case .planning: return .blue
        case .executing: return .primary
        case .reviewing: return .orange
        case .debugging: return .yellow
        case .completed: return .green
        case .error: return .red
        case .info: return .secondary
        }
    }

    // MARK: - Control Bar

    private var controlBar: some View {
        HStack(spacing: 12) {
            // Phase progress
            if !runner.phases.isEmpty {
                let completed = runner.phases.filter { $0.status == .completed }.count
                Text("\(completed)/\(runner.phases.count) phases")
                    .font(.caption)
                    .foregroundColor(.secondary)

                ProgressView(value: Double(completed), total: Double(runner.phases.count))
                    .frame(width: 100)
            }

            Spacer()

            // Action buttons
            switch runner.state {
            case .idle, .completed, .failed:
                EmptyView()

            case .paused:
                Button("Resume") {
                    runner.resume()
                }
                .buttonStyle(.borderedProminent)

                Button("Cancel") {
                    runner.cancel()
                }
                .buttonStyle(.bordered)

            default:
                Button("Pause") {
                    runner.pause()
                }
                .buttonStyle(.bordered)

                Button("Cancel") {
                    runner.cancel()
                }
                .buttonStyle(.bordered)
                .tint(.red)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    // MARK: - Formatting Helpers

    private func formatDuration(_ seconds: TimeInterval) -> String {
        if seconds < 60 {
            return String(format: "%.0fs", seconds)
        } else if seconds < 3600 {
            return String(format: "%.0fm %.0fs",
                         seconds / 60,
                         seconds.truncatingRemainder(dividingBy: 60))
        } else {
            let hours = Int(seconds / 3600)
            let mins = Int((seconds.truncatingRemainder(dividingBy: 3600)) / 60)
            return "\(hours)h \(mins)m"
        }
    }

    private static let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private func formatLogTime(_ date: Date) -> String {
        Self.logTimeFormatter.string(from: date)
    }
}
