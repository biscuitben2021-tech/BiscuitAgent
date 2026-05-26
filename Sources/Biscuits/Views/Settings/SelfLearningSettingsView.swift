import SwiftUI

// MARK: - Self-Learning Settings View
//
// Phase 9 of the Self-Learning Loop. Settings panel for the SLL with:
//   - Toggle: Enable/disable self-learning loop
//   - Slider: Trigger threshold (3-10 tool calls)
//   - Slider: Max skills cap (50-500)
//   - Toggle: Auto-evolve degraded skills
//   - Toggle: Require validation before skill promotion
//   - Button: "Run Health Check Now"
//   - List: Skill health dashboard (name, success rate, status badge, last used)

struct SelfLearningSettingsView: View {
    @ObservedObject var settingsStore: BiscuitsSettingsStore
    @ObservedObject var healthMonitor: SkillHealthMonitor

    @State private var isRunningHealthCheck = false

    var body: some View {
        Form {
            // MARK: - Master Toggle
            Section {
                Toggle("Enable Self-Learning Loop", isOn: $settingsStore.settings.selfLearningEnabled)
                    .help("When enabled, the agent autonomously discovers, validates, and evolves reusable skills from task execution.")

                if settingsStore.settings.selfLearningEnabled {
                    Text("The agent will learn from every task and build a library of reusable skills.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } header: {
                Label("Self-Learning", systemImage: "brain.head.profile")
            }

            if settingsStore.settings.selfLearningEnabled {
                // MARK: - Trigger Settings
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Trigger Threshold")
                            Spacer()
                            Text("\(settingsStore.settings.selfLearningTriggerThreshold) tool calls")
                                .foregroundColor(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(settingsStore.settings.selfLearningTriggerThreshold) },
                                set: { settingsStore.settings.selfLearningTriggerThreshold = Int($0) }
                            ),
                            in: 3...10,
                            step: 1
                        )
                        Text("Minimum tool calls in a single task to trigger the complexToolSequence signal.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Max Skills")
                            Spacer()
                            Text("\(settingsStore.settings.selfLearningMaxSkills)")
                                .foregroundColor(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(settingsStore.settings.selfLearningMaxSkills) },
                                set: { settingsStore.settings.selfLearningMaxSkills = Int($0) }
                            ),
                            in: 50...500,
                            step: 10
                        )
                        Text("Maximum total skills in the library. Prevents unbounded growth.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Detection")
                }

                // MARK: - Quality Settings
                Section {
                    Toggle("Auto-Evolve Degraded Skills", isOn: $settingsStore.settings.selfLearningAutoEvolve)
                        .help("Automatically repair skills that degrade over time (3+ consecutive failures or success rate < 40%).")

                    Toggle("Require Validation", isOn: $settingsStore.settings.selfLearningRequireValidation)
                        .help("Run the full 5-step validation pipeline before adding skills to the library. Disable for speed.")

                    Toggle("Auto-test new skills", isOn: $settingsStore.settings.autoTestNewSkills)
                        .help("Run the benchmark harness on each newly created skill before promoting it to the library. Catches regressions early but slows skill creation.")
                } header: {
                    Text("Quality")
                }

                // MARK: - Health Dashboard
                Section {
                    Button(action: runHealthCheck) {
                        HStack {
                            if isRunningHealthCheck {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(isRunningHealthCheck ? "Running..." : "Run Health Check Now")
                        }
                    }
                    .disabled(isRunningHealthCheck)

                    if !healthMonitor.healthReport.isEmpty {
                        ForEach(healthMonitor.healthReport.prefix(10)) { metric in
                            SkillHealthRow(metric: metric)
                        }
                    } else {
                        Text("No skill health data yet. Skills will appear here as they are used.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Skill Health (\(healthMonitor.healthReport.count))")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func runHealthCheck() {
        isRunningHealthCheck = true
        // BUG FIX: explicitly hop to MainActor for @State write — runHealthCheck()
        // may return off the main actor.
        Task { @MainActor in
            await healthMonitor.runHealthCheck()
            isRunningHealthCheck = false
        }
    }
}

// MARK: - Skill Health Row

private struct SkillHealthRow: View {
    let metric: SkillHealthMetrics

    var body: some View {
        HStack {
            statusBadge
            VStack(alignment: .leading, spacing: 2) {
                Text(metric.skillID.uuidString.prefix(8).description)
                    .font(.system(.body, design: .monospaced))
                HStack(spacing: 8) {
                    Text("Rate: \(String(format: "%.0f%%", metric.successRate * 100))")
                        .font(.caption)
                    Text("Used: \(metric.totalApplications)")
                        .font(.caption)
                    if let last = metric.lastApplied {
                        Text(last, style: .relative)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            Spacer()
            if metric.isDegraded {
                Text("Streak: \(metric.degradationStreak)")
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch metric.status {
        case .healthy:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
        case .degraded:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.red)
        case .stale:
            Image(systemName: "clock.fill")
                .foregroundColor(.orange)
        case .unknown:
            Image(systemName: "questionmark.circle")
                .foregroundColor(.secondary)
        }
    }
}
