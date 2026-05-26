import Foundation
import BiscuitsEvals
#if canImport(Darwin)
import Darwin
#endif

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
//   biscuits --eval --baseline path        # compare against a stored pass/fail map; exit 1 on regression
//   biscuits --eval --write-baseline path  # write the current run's pass/fail map to `path` and exit 0
//   biscuits --eval --lsp-smoke            # spawn every registered LSP server, run handshake, exit; skips eval suite
//
// CI integration: `BISCUITS_EVAL_API_KEY` and `BISCUITS_EVAL_PROVIDER` env
// vars are consumed at startup so a fresh GitHub Actions runner with no
// committed credentials can authenticate with the model provider.
//
// `swift run Biscuits --eval` works for local dev. Release builds can be invoked
// the same way against the binary inside `Biscuits.app/Contents/MacOS/Biscuits`.

@MainActor
enum EvalCLI {

    static func runAndExit(args: [String]) -> Never {
        let opts = parseArgs(args)

        // `--lsp-smoke` short-circuits the entire eval flow. No agent
        // coordinator, no model calls, no rubric — just spawn each
        // language server, run the LSP initialize handshake, and report
        // pass/skip/fail. See `LSPSmokeTest.runAndExit()`.
        if opts.lspSmoke {
            LSPSmokeTest.runAndExit()
        }

        // BUG FIX (env-cred ordering): the previous flow was
        //   1) construct AppCoordinator (which snapshots settings into ~60
        //      subsystems at init time);
        //   2) THEN inject env credentials into the store.
        // The subsystems that read the API key, provider, base URL, etc. at
        // construction time (AssistantService's provider router, gateway,
        // OAuth manager) saw the OLD/empty settings and never re-read after
        // the injection. The `isModelConfigured` check below would pass on
        // the updated settings but the actual LLM calls would route via the
        // stale snapshot.
        //
        // Fix: pre-construct a settings store, apply env credentials,
        // save() so they persist to the same file `BiscuitsSettingsStore()`
        // reads inside AppCoordinator.init, THEN build the coordinator —
        // every subsystem now sees the env-injected state from the moment
        // they're created.
        let preStore = BiscuitsSettingsStore()
        applyEnvCredentials(to: preStore)
        preStore.save()

        // Spin up the full agent so the suite measures the real behavior path.
        // The coordinator is heavy (memory, plugins, gateway, etc.) but only the
        // assistant service + settings are touched by the runner; the rest comes
        // along for the ride to keep behavior identical to live use.
        let coordinator = AppCoordinator()

        // Belt-and-braces: env credentials may have been applied to disk
        // BEFORE the coordinator built its own store, but the encryption
        // path strips the apiKey from the on-disk copy (see
        // BiscuitsSettingsStore.save). Mirror the env injection back onto
        // the coordinator's live store so the in-memory apiKey is also
        // populated.
        applyEnvCredentials(to: coordinator.settingsStore)

        guard coordinator.settingsStore.settings.isModelConfigured else {
            stderr("error: no model configured. Open Biscuits.app, finish setup, then re-run.")
            stderr("       (CI: set BISCUITS_EVAL_API_KEY and BISCUITS_EVAL_PROVIDER env vars)")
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
        //
        // BUG FIX (main-thread deadlock): the previous implementation used
        // `Task { @MainActor in ... }`. Because `runAndExit` is itself
        // `@MainActor`, both the inner Task and the outer `semaphore.wait()`
        // ran on the main thread — the wait blocked the very thread the
        // Task body needed, classic deadlock. `Task.detached` runs the body
        // on the global concurrent executor; main-actor hops within the
        // EvalRunner still work, and the outer wait no longer starves the
        // inner task.
        // Run the eval suite. Use RunLoop-based waiting instead of a
        // DispatchSemaphore so MainActor.run hops inside the detached
        // Task don't deadlock against a blocked main thread.
        final class ReportBox: @unchecked Sendable {
            var value: EvalSuiteReport?
            var done = false
        }
        let reportBox = ReportBox()

        let coord = coordinator
        Task.detached { [reportBox, coord] in
            let runner = await MainActor.run {
                let r = EvalRunner(
                    assistantService: coord.chatVM.assistantService,
                    settingsStore: coord.settingsStore
                )
                r.onCaseComplete = { idx, total, result in
                    let mark = result.passed ? "PASS" : "FAIL"
                    let scoreStr = result.rubricScore.map { String(format: " (%.1f/10)", $0) } ?? ""
                    let dur = String(format: "%.1fs", result.capture.durationSeconds)
                    print("[\(idx)/\(total)] \(mark) \(result.caseName) — \(dur)\(scoreStr)")
                    if !result.passed {
                        for f in result.failures { print("        ! \(f)") }
                    }
                }
                return r
            }
            let result = await runner.run(cases: cases)
            await MainActor.run {
                reportBox.value = result
                reportBox.done = true
            }
        }
        // Spin the RunLoop so MainActor.run hops can complete. A semaphore
        // would deadlock here because we are on @MainActor.
        while !reportBox.done {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        let report = reportBox.value

        guard let finalReport = report else {
            stderr("error: runner produced no report.")
            exit(3)
        }

        print("")
        print("==================================================")
        print("biscuits-eval: \(finalReport.summaryLine)")

        // `--write-baseline` short-circuits the persisted-report flow:
        // serialize a minimal {name → passed} map for CI to commit and exit 0.
        if let path = opts.writeBaseline {
            do {
                try writeBaselineFile(report: finalReport, to: path)
                print("baseline written → \(path)")
                exit(0)
            } catch {
                stderr("error: failed to write baseline: \(error.localizedDescription)")
                exit(2)
            }
        }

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

        // `--baseline` compares the just-completed report against a
        // committed pass/fail map. CI intent: a previously-passing case
        // that now fails is a regression and the workflow must fail.
        if let baselinePath = opts.baseline {
            switch checkBaseline(report: finalReport, baselinePath: baselinePath) {
            case .matched:
                print("baseline check: PASS (\(baselinePath))")
            case .regressed(let cases):
                print("baseline check: REGRESSED (\(cases.count) case\(cases.count == 1 ? "" : "s"))")
                for name in cases { print("  - \(name)") }
                exit(1)
            case .missing:
                print("baseline check: no baseline at \(baselinePath) — informational only")
            case .invalid(let reason):
                stderr("baseline check: invalid baseline file: \(reason)")
                // Treat invalid baseline as informational so a malformed
                // commit doesn't permanently break CI; the regression
                // gate is intentionally fail-closed only on real regressions.
            }
        }

        exit(finalReport.failedCount == 0 ? 0 : 1)
    }

    // MARK: - Env credential injection

    private static func applyEnvCredentials(to store: BiscuitsSettingsStore) {
        let env = ProcessInfo.processInfo.environment
        guard let key = env["BISCUITS_EVAL_API_KEY"]?.trimmedBiscuitsValue,
              !key.isEmpty else { return }
        if let providerToken = env["BISCUITS_EVAL_PROVIDER"]?.trimmedBiscuitsValue,
           !providerToken.isEmpty,
           let provider = matchProvider(providerToken) {
            store.settings.modelProvider = provider
        }
        store.settings.authMethod = .apiKey
        store.settings.apiKey = key
    }

    /// Resolve an `BISCUITS_EVAL_PROVIDER` value (case-insensitive) against
    /// the `ModelProvider` enum's raw values. Accepts `"anthropic"`,
    /// `"openai"` (any case), `"google"`, etc.
    private static func matchProvider(_ token: String) -> ModelProvider? {
        let lower = token.lowercased()
        for provider in ModelProvider.allCases {
            if provider.rawValue.lowercased() == lower { return provider }
        }
        return nil
    }

    // MARK: - Baseline regression gate

    /// Minimal on-disk baseline schema. Stored as JSON so a developer can
    /// hand-edit the file (e.g. to accept an intentional regression after
    /// reviewing the failure mode).
    private struct BaselineFile: Codable {
        struct CaseEntry: Codable { let name: String; let passed: Bool }
        let cases: [CaseEntry]
    }

    private enum BaselineCheckOutcome {
        case matched
        case regressed([String])
        case missing
        case invalid(String)
    }

    private static func writeBaselineFile(report: EvalSuiteReport, to path: String) throws {
        let entries = report.results.map { BaselineFile.CaseEntry(name: $0.caseName, passed: $0.passed) }
        let baseline = BaselineFile(cases: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(baseline)
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // Narrow umask so the atomic-write tempfile is born 0600 directly,
        // closing the rename->chmod TOCTOU window. Belt-and-suspenders
        // setAttributes for any pre-existing file being overwritten.
        // Matches the pattern landed by audits #91 / #103 / #104 / #110-#151.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: url.path
        )
    }

    private static func checkBaseline(report: EvalSuiteReport, baselinePath: String) -> BaselineCheckOutcome {
        let url = URL(fileURLWithPath: baselinePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missing
        }
        do {
            let data = try Data(contentsOf: url)
            let baseline = try JSONDecoder().decode(BaselineFile.self, from: data)
            let baselinePassed = Set(baseline.cases.filter(\.passed).map(\.name))
            let currentByName = Dictionary(uniqueKeysWithValues: report.results.map { ($0.caseName, $0.passed) })
            var regressed: [String] = []
            for name in baselinePassed where currentByName[name] == false {
                regressed.append(name)
            }
            if regressed.isEmpty { return .matched }
            return .regressed(regressed.sorted())
        } catch {
            return .invalid(error.localizedDescription)
        }
    }

    // MARK: - Arg parsing

    private struct Options {
        var casesDir: String?
        var filter: String?
        var maxCases: Int?
        var skipRubric: Bool = false
        var baseline: String?
        var writeBaseline: String?
        var lspSmoke: Bool = false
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
            case "--baseline":
                if i + 1 < args.count { opts.baseline = args[i + 1]; i += 1 }
            case "--write-baseline":
                if i + 1 < args.count { opts.writeBaseline = args[i + 1]; i += 1 }
            case "--lsp-smoke":
                opts.lspSmoke = true
            case "--eval":
                // Top-level dispatch flag — consumed by main.swift. Allow
                // it here so it doesn't trip the unknown-flag warning.
                break
            default:
                // BUG FIX (silent flag swallow): the previous fall-through
                // silently accepted any unknown flag, letting CI typos like
                // `--cse` (instead of `--cases`) run the default suite
                // without complaint. Surface unknown flags to stderr so the
                // operator notices.
                if a.hasPrefix("--") {
                    stderr("warning: unknown flag '\(a)' — see --help for the supported flags")
                }
            }
            i += 1
        }
        return opts
    }

    private static func stderr(_ msg: String) {
        FileHandle.standardError.write(Data((msg + "\n").utf8))
    }
}
