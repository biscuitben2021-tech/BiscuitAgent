import SwiftUI
import BiscuitsEvals

// MARK: - Evals View
//
// In-app surface for the agent eval harness. Loads bundled cases (or the
// repo-relative `Evals/Cases/` directory if present), runs them against the
// active `AssistantService`, and shows a per-case pass/fail diff with rubric
// scores. Also surfaces the most recent saved report so the user can compare
// today's run against yesterday's without leaving the app.

struct EvalsView: View {
    @EnvironmentObject var settingsStore: BiscuitsSettingsStore
    let assistantService: AssistantService
    @Environment(\.dismiss) private var dismiss

    @State private var cases: [EvalCase] = []
    @State private var loadError: String?
    @State private var sourcePath: String = ""

    @State private var isRunning: Bool = false
    @State private var progressText: String = ""
    @State private var completed: Int = 0
    @State private var total: Int = 0

    @State private var report: EvalSuiteReport?
    @State private var savedReportURL: URL?
    @State private var diff: EvalReportDiff?
    @State private var selectedResult: EvalResult?
    @State private var runner: EvalRunner?

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                leftPane
                    .frame(minWidth: 320)
                rightPane
                    .frame(minWidth: 360)
            }
        }
        .frame(minWidth: 780, minHeight: 520)
        .onAppear(perform: loadCases)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.seal")
                .foregroundColor(accentGold)
            VStack(alignment: .leading, spacing: 1) {
                Text("Agent Evals").font(.title3.bold())
                Text(headerSubtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            if isRunning {
                Button("Stop", role: .destructive) { runner?.cancel() }
            } else {
                Button {
                    runSuite()
                } label: {
                    Label("Run \(cases.count) cases", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(accentGold)
                .disabled(cases.isEmpty)
            }
            Button("Done") { dismiss() }
        }
        .padding()
    }

    private var headerSubtitle: String {
        if let err = loadError { return err }
        if isRunning { return progressText }
        if let r = report { return r.summaryLine }
        return "\(cases.count) cases  •  source: \(sourcePath)"
    }

    // MARK: - Left Pane (case list)

    private var leftPane: some View {
        VStack(spacing: 0) {
            if isRunning && total > 0 {
                ProgressView(value: Double(completed), total: Double(total))
                    .progressViewStyle(.linear)
                    .tint(accentGold)
                    .padding(.horizontal)
                    .padding(.top, 8)
            }
            List {
                if let r = report {
                    ForEach(r.results) { result in
                        Button { selectedResult = result } label: {
                            resultRow(result)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    ForEach(cases) { c in
                        HStack(spacing: 8) {
                            Image(systemName: "circle.dotted")
                                .foregroundColor(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(c.name).font(.system(size: 12, weight: .medium))
                                if let cat = c.category {
                                    Text(cat).font(.caption2).foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }

    private func resultRow(_ result: EvalResult) -> some View {
        HStack(spacing: 8) {
            Image(systemName: result.passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundColor(result.passed ? .green : .red)
            VStack(alignment: .leading, spacing: 2) {
                Text(result.caseName)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let cat = result.category {
                        Text(cat).font(.caption2).foregroundColor(.secondary)
                    }
                    if let s = result.rubricScore {
                        Text(String(format: "%.1f/10", s))
                            .font(.caption2)
                            .foregroundColor(s >= 7 ? .green : .orange)
                    }
                    Text(String(format: "%.1fs", result.capture.durationSeconds))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
        }
        .padding(.vertical, 2)
    }

    // MARK: - Right Pane (detail / summary)

    private var rightPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let result = selectedResult {
                    detailView(result)
                } else if let r = report {
                    summaryView(r)
                } else {
                    placeholder
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Ready to run").font(.headline)
            Text("This suite measures behavior, not unit-test correctness. Each case runs the prompt against your live agent and grades the result via mechanical checks plus an optional LLM judge.")
                .font(.caption)
                .foregroundColor(.secondary)
            Text("Cases live in `Evals/Cases/` (version-controlled) and are bundled into the .app for release builds. Reports are saved under `\(EvalCaseSource.resultsDirectory().path)`.")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.top, 4)
        }
    }

    private func summaryView(_ report: EvalSuiteReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Run summary").font(.headline)
            statRow("Passed", "\(report.passedCount)/\(report.totalCases)")
            statRow("Failed", "\(report.failedCount)")
            if let avg = report.averageRubricScore {
                statRow("Avg rubric score", String(format: "%.1f / 10", avg))
            }
            statRow("Total duration", String(format: "%.1fs", report.totalDurationSeconds))
            statRow("Provider", "\(report.providerName) — \(report.modelName)")
            if let url = savedReportURL {
                Divider()
                Text("Saved").font(.subheadline.bold())
                Text(url.path).font(.caption).foregroundColor(.secondary).textSelection(.enabled)
            }
            if let diff = diff {
                Divider()
                diffSection(diff)
            }
        }
    }

    private func diffSection(_ diff: EvalReportDiff) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Diff vs last run").font(.subheadline.bold())
            if !diff.newlyFailing.isEmpty {
                Text("Regressions (\(diff.newlyFailing.count))")
                    .font(.caption.bold())
                    .foregroundColor(.red)
                ForEach(diff.newlyFailing, id: \.self) { name in
                    Text("- \(name)").font(.caption).foregroundColor(.red)
                }
            }
            if !diff.newlyPassing.isEmpty {
                Text("Newly passing (\(diff.newlyPassing.count))")
                    .font(.caption.bold())
                    .foregroundColor(.green)
                ForEach(diff.newlyPassing, id: \.self) { name in
                    Text("+ \(name)").font(.caption).foregroundColor(.green)
                }
            }
            if let delta = diff.rubricDelta {
                Text(String(format: "rubric delta: %+.2f", delta)).font(.caption)
            }
            Text(String(format: "pass rate delta: %+d%%", diff.passRateDelta)).font(.caption)
        }
    }

    private func detailView(_ result: EvalResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: result.passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundColor(result.passed ? .green : .red)
                Text(result.caseName).font(.headline)
                Spacer()
                if let s = result.rubricScore {
                    Text(String(format: "%.1f / 10", s))
                        .font(.caption.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(s >= 7 ? Color.green.opacity(0.2) : Color.orange.opacity(0.2)))
                }
            }
            if let category = result.category {
                Text(category).font(.caption).foregroundColor(.secondary)
            }
            if !result.failures.isEmpty {
                Text("Failures").font(.subheadline.bold())
                ForEach(result.failures, id: \.self) { f in
                    Text("• \(f)").font(.caption).foregroundColor(.red)
                }
            }
            if let v = result.rubricVerdict, !v.isEmpty {
                Text("Rubric verdict").font(.subheadline.bold())
                Text(v).font(.caption).textSelection(.enabled)
            }
            Divider()
            Text("Tool sequence").font(.subheadline.bold())
            if result.capture.toolSequence.isEmpty {
                Text("(no tool calls)").font(.caption).foregroundColor(.secondary)
            } else {
                Text(result.capture.toolSequence.joined(separator: " → "))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
            Divider()
            Text("Final assistant text").font(.subheadline.bold())
            // BUG FIX (anti-pattern #5): cap rendered assistant text — eval
            // outputs can run into hundreds of KB and stall TextKit.
            Text(result.capture.finalAssistantText.isEmpty
                 ? "(empty)"
                 : capForRender(result.capture.finalAssistantText))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                statRow("Duration", String(format: "%.2fs", result.capture.durationSeconds))
                statRow("Tokens", "\(result.capture.tokensUsed)")
                statRow("Loops", "\(result.capture.loopCount)")
            }
        }
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.caption).foregroundColor(.secondary)
            Spacer()
            Text(value).font(.caption.monospacedDigit())
        }
    }

    // MARK: - Actions

    private func loadCases() {
        if let dir = EvalCaseSource.defaultCasesDirectory() {
            sourcePath = dir.path
            do {
                cases = try EvalCaseLoader.loadCases(from: dir)
                loadError = nil
            } catch {
                loadError = error.localizedDescription
            }
        } else {
            loadError = "No eval cases found. Add JSON files under Evals/Cases/."
            sourcePath = "—"
        }
    }

    /// the project guardrails anti-pattern #5: cap rendered text so multi-MB outputs can't
    /// stall TextKit. Preserves textSelection for the truncated prefix.
    private func capForRender(_ s: String) -> String {
        let cap = 32_768
        if s.count <= cap { return s }
        return String(s.prefix(cap)) + "\n\n[Truncated — open the saved report for full text]"
    }

    private func runSuite() {
        guard !cases.isEmpty else { return }
        guard settingsStore.settings.isModelConfigured else {
            loadError = "No model configured. Finish setup first."
            return
        }
        isRunning = true
        completed = 0
        total = cases.count
        report = nil
        diff = nil
        savedReportURL = nil
        selectedResult = nil

        let runner = EvalRunner(assistantService: assistantService, settingsStore: settingsStore)
        // BUG FIX: hop to MainActor for @State mutation — the runner invokes
        // this callback from its async task and we must not poke @State off
        // the main actor (purple runtime warnings + visual glitches).
        runner.onCaseComplete = { idx, total, _ in
            Task { @MainActor in
                self.completed = idx
                self.total = total
                self.progressText = "Running \(idx)/\(total)…"
            }
        }
        self.runner = runner

        Task { @MainActor in
            let result = await runner.run(cases: cases)
            self.report = result
            self.savedReportURL = EvalCaseSource.saveReport(result)
            if let baseline = EvalCaseSource.latestReport(excluding: self.savedReportURL) {
                self.diff = EvalReportDiff(baseline: baseline, current: result)
            }
            self.isRunning = false
            self.progressText = ""
        }
    }
}
