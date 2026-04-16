import Foundation
import BiscuitsEvals

// MARK: - Eval CLI Driver
//
// Entry point invoked when the Biscuits binary is launched with `--eval`.
// Parses CLI flags, constructs a fresh `AppCoordinator` (which builds the
// full agent stack), runs the suite, prints a per-case report, persists the
// JSON report under `Evals/Results/`, then exits with status 0 (all cases
// passed) or 1 (any case failed).
//
// Usage:
//   biscuits --eval                        # default suite
//   biscuits --eval --cases path/to/dir    # custom case directory
//   biscuits --eval --filter memory        # only cases whose name/category contains the substring
//   biscuits --eval --no-rubric            # skip LLM-as-judge grading
//   biscuits --eval --max N                # cap number of cases
//
// `swift run Biscuits --eval` works for local dev. Release builds can be invoked
// the same way against the binary inside `Biscuits.app/Contents/MacOS/Biscuits`.

@MainActor
enum EvalCLI {

    static func runAndExit(args: [String]) -> Never {
        let opts = parseArgs(args)

        // Spin up the full agent so the suite measures the real behavior path.
        // The coordinator is heavy (memory, plugins, gateway, etc.) but only the
        // assistant service + settings are touched by the runner; the rest comes
        // along for the ride to keep behavior identical to live use.
        let coordinator = AppCoordinator()
        let chat = coordinator.chatVM
        let service = chat.assistantService

        guard coordinator.settingsStore.settings.isModelConfigured else {
            stderr("error: no model configured. Open Biscuits.app, finish setup, then re-run.")
            exit(2)
        }

        // Resolve cases.
        var cases: [EvalCase]
        if let custom = opts.casesDir {
            do { cases = try EvalCaseLoader.loadCases(from: URL(fileURLWithPath: custom)) }
            catch {
                stderr("error: \(error.localizedDescription)")
                exit(2)
            }
        } else {
            cases = EvalCaseSource.loadDefaultCases()
        }

        if let filter = opts.filter {
            cases = cases.filter {
                $0.name.localizedCaseInsensitiveContains(filter)
                || ($0.category ?? "").localizedCaseInsensitiveContains(filter)
            }
        }
        if let max = opts.maxCases {
            cases = Array(cases.prefix(max))
        }
        if opts.skipRubric {
            cases = cases.map {
                var c = $0; c.gradingRubric = nil; return c
            }
        }

        if cases.isEmpty {
            stderr("error: no eval cases matched. Looked in: \(EvalCaseSource.defaultCasesDirectory()?.path ?? "<none>")")
            exit(2)
        }

        print("biscuits-eval: running \(cases.count) cases against \(coordinator.settingsStore.settings.modelProvider.title)/\(coordinator.settingsStore.settings.resolvedModelName)")
        print("")

        // Run the suite — block on the async task using a semaphore so the
        // process stays alive until the runner finishes.
        let semaphore = DispatchSemaphore(value: 0)
        var report: EvalSuiteReport?

        Task { @MainActor in
            let runner = EvalRunner(assistantService: service, settingsStore: coordinator.settingsStore)
            runner.onCaseComplete = { idx, total, result in
                let mark = result.passed ? "PASS" : "FAIL"
                let scoreStr = result.rubricScore.map { String(format: " (%.1f/10)", $0) } ?? ""
                let dur = String(format: "%.1fs", result.capture.durationSeconds)
                print("[\(idx)/\(total)] \(mark) \(result.caseName) — \(dur)\(scoreStr)")
                if !result.passed {
                    for f in result.failures { print("        ! \(f)") }
                }
            }
            report = await runner.run(cases: cases)
            semaphore.signal()
        }
        semaphore.wait()

        guard let finalReport = report else {
            stderr("error: runner produced no report.")
            exit(3)
        }

        print("")
        print("==================================================")
        print("biscuits-eval: \(finalReport.summaryLine)")

        // Save report + diff against the most recent prior run.
        if let url = EvalCaseSource.saveReport(finalReport) {
            print("report saved → \(url.path)")
            if let baseline = EvalCaseSource.latestReport(excluding: url) {
                let diff = EvalReportDiff(baseline: baseline, current: finalReport)
                if !diff.newlyFailing.isEmpty {
                    print("REGRESSIONS (\(diff.newlyFailing.count)):")
                    for name in diff.newlyFailing { print("  - \(name)") }
                }
                if !diff.newlyPassing.isEmpty {
                    print("FIXED (\(diff.newlyPassing.count)):")
                    for name in diff.newlyPassing { print("  + \(name)") }
                }
                if let delta = diff.rubricDelta {
                    print(String(format: "rubric delta: %+.2f", delta))
                }
                print(String(format: "pass rate delta: %+d%%", diff.passRateDelta))
            }
        }

        exit(finalReport.failedCount == 0 ? 0 : 1)
    }

    // MARK: - Arg parsing

    private struct Options {
        var casesDir: String?
        var filter: String?
        var maxCases: Int?
        var skipRubric: Bool = false
    }

    private static func parseArgs(_ args: [String]) -> Options {
        var opts = Options()
        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--cases":
                if i + 1 < args.count { opts.casesDir = args[i + 1]; i += 1 }
            case "--filter":
                if i + 1 < args.count { opts.filter = args[i + 1]; i += 1 }
            case "--max":
                if i + 1 < args.count, let n = Int(args[i + 1]) { opts.maxCases = n; i += 1 }
            case "--no-rubric":
                opts.skipRubric = true
            default:
                break
            }
            i += 1
        }
        return opts
    }

    private static func stderr(_ msg: String) {
        FileHandle.standardError.write(Data((msg + "\n").utf8))
    }
}
