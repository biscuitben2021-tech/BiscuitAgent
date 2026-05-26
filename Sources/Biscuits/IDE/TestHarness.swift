import Foundation
import Combine

// MARK: - TestHarness
// Self-test harness modelled on Anthropic's "test before code" pattern: run the
// project's test suite at session start to record a baseline, then re-run after
// every code edit to catch regressions before the agent claims done.
//
// Discovery is delegated to `IDEWorkspace.detectTestCommand()` so the harness
// stays language-agnostic. Parsing is per-flavour because every test runner
// formats its summary line differently.
//
// The harness is `@MainActor` and `ObservableObject` so the chat header pill
// can observe `baseline` / `lastResult` / `isRunning` directly.

@MainActor
final class TestHarness: ObservableObject {

    // MARK: - Result Types

    /// Pass/fail tally from a single test run plus the raw output for the
    /// audit log. `command` is captured so the chat banner can show what was
    /// actually executed if a user clicks the pill for details.
    struct TestRunResult: Equatable {
        let command: String
        let flavour: IDEWorkspace.DetectedTestCommand.Flavour
        let passed: Int
        let failed: Int
        let skipped: Int
        let exitCode: Int
        let durationMs: Double
        let rawOutput: String
        let timestamp: Date

        var total: Int { passed + failed + skipped }
        var allGreen: Bool { failed == 0 && exitCode == 0 }
    }

    /// Diff against the cached baseline. `netNewFailures` is what the agent
    /// loop checks to decide whether the last edit regressed something.
    struct TestDiff: Equatable {
        let baseline: TestRunResult
        let current: TestRunResult
        let netNewFailures: Int    // current.failed - baseline.failed (clamped >= 0)
        let netFixedFailures: Int  // baseline.failed - current.failed (clamped >= 0)
        let summary: String
    }

    // MARK: - Published State

    /// Baseline captured at the start of a coding session. Nil until
    /// `runBaseline()` succeeds. Cleared on `resetSession()`.
    @Published private(set) var baseline: TestRunResult?
    /// Most recent run (baseline OR diff run). Drives the chat header pill.
    @Published private(set) var lastResult: TestRunResult?
    /// True while a baseline / diff run is in flight so the pill can spin.
    @Published private(set) var isRunning: Bool = false
    /// Latest diff against baseline. Set by `runDiff()` so the system prompt
    /// builder can include "current run vs baseline" in the next turn.
    @Published private(set) var lastDiff: TestDiff?
    /// True after `runBaseline()` has succeeded for the current session, even
    /// if the baseline was later cleared by an error. Lets `ensureBaseline()`
    /// stay idempotent within a session without re-probing the filesystem on
    /// every user message.
    @Published private(set) var sessionBaselineAttempted: Bool = false
    /// True when no marker file was found and detection has been attempted.
    /// Drives the "no test suite" pill state so the agent loop knows to skip
    /// the harness instead of repeatedly probing.
    @Published private(set) var noTestSuiteDetected: Bool = false

    // MARK: - Dependencies

    private let workspace: IDEWorkspace
    private let bridge: LinuxBridge
    /// Optional event store reference. When wired by `AppCoordinator`, every
    /// baseline/diff run logs a `.toolCall` event so the activity panel and
    /// trace view show test runs as first-class agent actions.
    weak var eventStore: AgentEventStore?

    init(workspace: IDEWorkspace, bridge: LinuxBridge) {
        self.workspace = workspace
        self.bridge = bridge
    }

    // MARK: - Public API (the spec's three entry points)

    /// `harness_baseline` — runs the full suite, records pass/fail counts as
    /// the baseline. Idempotent within a session: subsequent calls return the
    /// cached baseline instead of re-running.
    @discardableResult
    func runBaseline(force: Bool = false) async -> TestRunResult? {
        if !force, let cached = baseline { return cached }
        guard let detected = await workspace.detectTestCommand() else {
            noTestSuiteDetected = true
            sessionBaselineAttempted = true
            return nil
        }
        noTestSuiteDetected = false
        let result = await runCommand(detected.command, flavour: detected.flavour)
        baseline = result
        lastResult = result
        sessionBaselineAttempted = true
        logHarnessEvent(name: "harness_baseline", result: result)
        return result
    }

    /// `harness_run(filter?)` — runs a subset. Filter syntax depends on the
    /// detected runner: `--filter` for swift test, `-k` for pytest, etc.
    /// Passing nil runs the full suite without updating the baseline.
    @discardableResult
    func runSubset(filter: String?) async -> TestRunResult? {
        guard let detected = await workspace.detectTestCommand() else { return nil }
        var command = detected.command
        if let filter, !filter.isEmpty {
            command = applyFilter(filter, to: detected)
        }
        let result = await runCommand(command, flavour: detected.flavour)
        lastResult = result
        logHarnessEvent(name: "harness_run", result: result)
        return result
    }

    /// `harness_diff()` — re-runs the suite and compares to baseline, returning
    /// the net new failures count. When no baseline exists yet, this records
    /// one and returns a diff with `netNewFailures = 0`.
    @discardableResult
    func runDiff() async -> TestDiff? {
        guard let detected = await workspace.detectTestCommand() else { return nil }
        // Lazily seed the baseline if the first thing the agent did was a diff
        // call (e.g. user message that landed straight in a code edit).
        if baseline == nil {
            _ = await runBaseline()
            guard let seeded = baseline else { return nil }
            let zeroDiff = TestDiff(
                baseline: seeded,
                current: seeded,
                netNewFailures: 0,
                netFixedFailures: 0,
                summary: "Baseline established: \(seeded.passed) passed / \(seeded.failed) failed"
            )
            lastDiff = zeroDiff
            return zeroDiff
        }
        let current = await runCommand(detected.command, flavour: detected.flavour)
        lastResult = current
        guard let baseline else { return nil }
        let netNew = max(0, current.failed - baseline.failed)
        let netFixed = max(0, baseline.failed - current.failed)
        let summary: String
        if netNew == 0 && netFixed == 0 {
            summary = "No change vs baseline (\(current.passed)/\(current.total) passing)"
        } else if netNew > 0 {
            summary = "Regression: \(netNew) new failure\(netNew == 1 ? "" : "s") vs baseline (\(current.passed)/\(current.total) passing)"
        } else {
            summary = "Improved: \(netFixed) failure\(netFixed == 1 ? "" : "s") fixed (\(current.passed)/\(current.total) passing)"
        }
        let diff = TestDiff(
            baseline: baseline,
            current: current,
            netNewFailures: netNew,
            netFixedFailures: netFixed,
            summary: summary
        )
        lastDiff = diff
        logHarnessEvent(name: "harness_diff", result: current, extra: ["diff": summary])
        return diff
    }

    /// Reset baseline + cached state. Called by the autonomous loop / chat
    /// view-model when the user starts a new conversation so the next coding
    /// session re-baselines instead of comparing against a stale snapshot.
    func resetSession() {
        baseline = nil
        lastResult = nil
        lastDiff = nil
        sessionBaselineAttempted = false
        noTestSuiteDetected = false
    }

    /// Compact one-line summary used by the system prompt builder so the model
    /// knows there's a baseline it must not regress against. Empty string when
    /// no baseline has been recorded.
    func systemPromptSummary() -> String {
        guard let b = baseline else { return "" }
        var line = "Test baseline: \(b.passed) pass / \(b.failed) fail (via `\(b.command)`)."
        if b.failed > 0 {
            line += " You must not introduce additional failures."
        } else {
            line += " You must keep the suite green."
        }
        if let diff = lastDiff, diff.netNewFailures > 0 {
            line += " ⚠ Latest run regressed by \(diff.netNewFailures) failure(s) — fix before continuing."
        }
        return line
    }

    // MARK: - Internal Helpers

    /// Execute a command in the Linux VM and parse the output. Wraps the
    /// shared `isRunning` flag so the UI pill can spin during the run.
    private func runCommand(
        _ command: String,
        flavour: IDEWorkspace.DetectedTestCommand.Flavour
    ) async -> TestRunResult {
        isRunning = true
        let start = Date()
        // BUG FIX (cargo/pytest stderr summary): cargo test (and several
        // other Rust/JS runners under `--quiet`) writes its pass/fail
        // summary line to STDERR, not STDOUT. The bridge's `exec` only
        // returns stdout, so parsing missed the summary entirely and the
        // harness fell back to the "exit code 0 = 1 synthetic pass" path.
        // Merge stderr into stdout at the shell level via `2>&1` so the
        // parser sees both streams. Wrap with `sh -c '... 2>&1'` so the
        // user-supplied `command` doesn't have to worry about quoting.
        let mergedCommand = "sh -c '\(command.replacingOccurrences(of: "'", with: "'\\''")) 2>&1'"
        // Tests can take a while; cap at 5 minutes so a hanging suite doesn't
        // freeze the autonomous loop forever. Per-runner timeout knobs would
        // be nicer but this is the safe upper bound.
        let exec = await bridge.exec(mergedCommand, timeout: 300)
        let durationMs = Date().timeIntervalSince(start) * 1000
        let parsed = parseOutput(exec.stdout, flavour: flavour, exitCode: exec.exitCode)
        isRunning = false
        return TestRunResult(
            command: command,
            flavour: flavour,
            passed: parsed.passed,
            failed: parsed.failed,
            skipped: parsed.skipped,
            exitCode: exec.exitCode,
            durationMs: durationMs,
            rawOutput: exec.stdout,
            timestamp: Date()
        )
    }

    /// Per-flavour pass/fail/skip parser. None of these runners produce JSON
    /// by default so we lean on regex over the trailing summary line. Falls
    /// back to "exit code = success" when the regex misses, which keeps the
    /// harness usable for unknown runners.
    private func parseOutput(
        _ output: String,
        flavour: IDEWorkspace.DetectedTestCommand.Flavour,
        exitCode: Int
    ) -> (passed: Int, failed: Int, skipped: Int) {
        switch flavour {
        case .swift:
            // "Test Suite 'All tests' failed at ..." with detail line like
            // "Executed 42 tests, with 3 failures (0 unexpected) ..."
            if let match = firstMatch(in: output, pattern: #"Executed\s+(\d+)\s+tests?,\s+with\s+(\d+)\s+failures?"#),
               match.count >= 3,
               let total = Int(match[1]), let failed = Int(match[2]) {
                return (passed: max(0, total - failed), failed: failed, skipped: 0)
            }
        case .pytest:
            // "= 5 passed, 1 failed, 2 skipped in 0.42s ="
            let passed = parseNumberBefore(word: "passed", in: output)
            let failed = parseNumberBefore(word: "failed", in: output)
            let errors = parseNumberBefore(word: "error", in: output)
            let skipped = parseNumberBefore(word: "skipped", in: output)
            return (passed: passed, failed: failed + errors, skipped: skipped)
        case .node:
            // jest: "Tests: 1 failed, 5 passed, 6 total"
            // mocha: "5 passing", "1 failing"
            let jestPassed = parseNumberBefore(word: "passed", in: output)
            let jestFailed = parseNumberBefore(word: "failed", in: output)
            if jestPassed + jestFailed > 0 {
                let skipped = parseNumberBefore(word: "skipped", in: output)
                return (passed: jestPassed, failed: jestFailed, skipped: skipped)
            }
            let mochaPassing = parseNumberBefore(word: "passing", in: output)
            let mochaFailing = parseNumberBefore(word: "failing", in: output)
            let mochaPending = parseNumberBefore(word: "pending", in: output)
            if mochaPassing + mochaFailing > 0 {
                return (passed: mochaPassing, failed: mochaFailing, skipped: mochaPending)
            }
        case .cargo:
            // "test result: ok. 12 passed; 0 failed; 0 ignored; 0 measured;"
            if let match = firstMatch(in: output, pattern: #"(\d+)\s+passed;\s*(\d+)\s+failed;\s*(\d+)\s+ignored"#),
               match.count >= 4,
               let p = Int(match[1]), let f = Int(match[2]), let i = Int(match[3]) {
                return (passed: p, failed: f, skipped: i)
            }
        case .go:
            // go test prints "PASS"/"FAIL" per package and "ok" / "FAIL"
            // lines. Count them as a coarse approximation since go test
            // doesn't give a single tally line by default.
            let passes = countOccurrences(of: #"^ok\s"#, in: output, multiline: true)
            let fails = countOccurrences(of: #"^FAIL\s"#, in: output, multiline: true)
            if passes + fails > 0 {
                return (passed: passes, failed: fails, skipped: 0)
            }
        case .ruby:
            // rspec: "5 examples, 1 failure" / "5 examples, 0 failures, 1 pending"
            if let match = firstMatch(in: output, pattern: #"(\d+)\s+examples?,\s+(\d+)\s+failures?(?:,\s*(\d+)\s+pending)?"#),
               match.count >= 3,
               let total = Int(match[1]), let failed = Int(match[2]) {
                let pending = (match.count >= 4) ? (Int(match[3]) ?? 0) : 0
                return (passed: max(0, total - failed - pending), failed: failed, skipped: pending)
            }
        case .generic:
            break
        }
        // Fallback: trust the exit code. Reports a single synthetic test so
        // the pill still has *something* to show even when parsing failed.
        if exitCode == 0 {
            return (passed: 1, failed: 0, skipped: 0)
        } else {
            return (passed: 0, failed: 1, skipped: 0)
        }
    }

    /// Translate a generic test name filter into the right CLI flag for the
    /// detected runner. Unknown flavours fall through to the unmodified
    /// command so the agent can still call `harness_run("foo")` without us
    /// inventing a flag that doesn't exist.
    private func applyFilter(
        _ filter: String,
        to detected: IDEWorkspace.DetectedTestCommand
    ) -> String {
        // Test-name filters are identifier-shaped by every runner we support
        // (swift test --filter, pytest -k, jest -t, cargo test, go test -run,
        // ruby -e). Restrict to a conservative allowlist so a filter value can
        // NEVER escape the single-quoted shell context. Any reject falls back
        // to running the full suite — safer than smuggling shell metachars.
        // The earlier `replacingOccurrences(of: "'", with: "")` was weak:
        // it preserved backticks, `$()`, `;`, `&`, newlines, `|`.
        // This function is not currently wired to any agent tool, but the
        // defence stays with the function in case a future commit exposes it.
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_:.#/-")
        if filter.isEmpty || filter.rangeOfCharacter(from: allowed.inverted) != nil {
            return detected.command
        }
        let safe = filter // already guaranteed to contain no shell metachars
        switch detected.flavour {
        case .swift:  return detected.command + " --filter '\(safe)'"
        case .pytest: return detected.command + " -k '\(safe)'"
        case .node:   return detected.command + " -- -t '\(safe)'"
        case .cargo:  return detected.command + " '\(safe)'"
        case .go:     return detected.command + " -run '\(safe)'"
        case .ruby:   return detected.command + " -e '\(safe)'"
        case .generic: return detected.command
        }
    }

    private func logHarnessEvent(
        name: String,
        result: TestRunResult,
        extra: [String: String] = [:]
    ) {
        guard let store = eventStore else { return }
        var meta: [String: String] = [
            "command": result.command,
            "flavour": result.flavour.rawValue,
            "passed": String(result.passed),
            "failed": String(result.failed),
            "skipped": String(result.skipped),
            "exitCode": String(result.exitCode)
        ]
        for (k, v) in extra { meta[k] = v }
        store.log(AgentEvent(
            type: .toolCall,
            level: .userFacing,
            toolName: name,
            outputStatus: result.allGreen,
            durationMs: result.durationMs,
            errorCode: result.allGreen ? nil : "TEST_FAIL",
            metadata: meta
        ))
    }

    // MARK: - Regex Utilities

    /// Returns the first regex match's capture groups as strings (group 0 +
    /// any named groups). nil when no match.
    private func firstMatch(in text: String, pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        var captures: [String] = []
        for i in 0..<match.numberOfRanges {
            if let r = Range(match.range(at: i), in: text) {
                captures.append(String(text[r]))
            } else {
                captures.append("")
            }
        }
        return captures
    }

    /// Find the largest integer that immediately precedes `word` in the text.
    /// Used for the "5 passed" / "1 failed" style summary lines that pytest,
    /// jest, and mocha all share with minor variation.
    private func parseNumberBefore(word: String, in text: String) -> Int {
        let pattern = #"(\d+)\s+"# + NSRegularExpression.escapedPattern(for: word)
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return 0 }
        let range = NSRange(text.startIndex..., in: text)
        var maxValue = 0
        regex.enumerateMatches(in: text, range: range) { match, _, _ in
            guard let match, let r = Range(match.range(at: 1), in: text), let n = Int(text[r]) else { return }
            if n > maxValue { maxValue = n }
        }
        return maxValue
    }

    private func countOccurrences(of pattern: String, in text: String, multiline: Bool = false) -> Int {
        let opts: NSRegularExpression.Options = multiline ? [.anchorsMatchLines] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: opts) else { return 0 }
        let range = NSRange(text.startIndex..., in: text)
        return regex.numberOfMatches(in: text, range: range)
    }
}
