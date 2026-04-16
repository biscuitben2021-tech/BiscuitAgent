import Foundation
import Combine

// MARK: - VerificationGate
//
// Pre-completion verification. Anthropic's harness research (Apr 2026) flagged
// premature completion claims as the #1 failure mode for long-running agents:
// the model sees partial progress and declares the task done. SelfCritiqueService
// grades the OUTPUT but doesn't verify that any of the claimed artifacts actually
// exist or work. The gate closes that loop by forcing the agent to call
// `verify_completion` with concrete claims (file exists, command succeeds, URL
// returns N, etc.) before AutonomousAgentLoop is allowed to mark a task complete.
//
// All claims execute against the live Linux VM via LinuxBridge (file/exec) or
// URLSession (HTTP). Each result is logged to AgentEventStore so eval cases can
// measure false-positive completion rate over time.

// MARK: - Types

/// One verifiable claim the agent makes about a finished task. Encoded by the
/// agent as a JSON object with a `type` discriminator and case-specific fields,
/// decoded by `Claim.decode(from:)` inside `VerifyCompletionTool`.
enum Claim: Equatable {
    case fileExists(path: String)
    case fileContains(path: String, substring: String)
    case commandSucceeds(cmd: String)
    case urlReturns(url: String, statusCode: Int)
    case testPasses(testName: String)

    /// Short label used in event metadata + result formatting.
    var typeLabel: String {
        switch self {
        case .fileExists: return "fileExists"
        case .fileContains: return "fileContains"
        case .commandSucceeds: return "commandSucceeds"
        case .urlReturns: return "urlReturns"
        case .testPasses: return "testPasses"
        }
    }

    /// Human-readable description used in feedback prompts when a claim fails.
    var description: String {
        switch self {
        case .fileExists(let p):
            return "fileExists(\(p))"
        case .fileContains(let p, let s):
            let trimmed = s.count > 40 ? String(s.prefix(40)) + "…" : s
            return "fileContains(\(p), \"\(trimmed)\")"
        case .commandSucceeds(let cmd):
            let trimmed = cmd.count > 80 ? String(cmd.prefix(80)) + "…" : cmd
            return "commandSucceeds(\"\(trimmed)\")"
        case .urlReturns(let url, let code):
            return "urlReturns(\(url), \(code))"
        case .testPasses(let name):
            return "testPasses(\(name))"
        }
    }
}

/// The outcome of running a single claim. `actual` carries whatever the runner
/// observed (exit code, status code, file size, etc.) so a failed claim can
/// feed back useful info to the agent's retry prompt.
struct ClaimResult: Equatable {
    let claim: Claim
    let passed: Bool
    let actual: String
    let detail: String?
}

/// Top-level Verification value. Mirrors the spec's required shape.
struct Verification: Equatable {
    let artifactsExist: [String: Bool]
    let testsRun: [TestResult]
    let acceptanceChecks: [AcceptanceResult]
    let overallPass: Bool
    /// Per-claim results in the order the agent submitted them. Kept alongside
    /// the spec-required buckets so the autonomous loop can build a precise
    /// retry prompt that names each failing claim.
    let results: [ClaimResult]
}

struct TestResult: Equatable {
    let name: String
    let passed: Bool
    let output: String
}

struct AcceptanceResult: Equatable {
    let claim: String
    let passed: Bool
    let actual: String
}

/// What an `AutonomousAgentLoop` is verifying. Just metadata for events today,
/// but lets future eval cases group results by scope.
enum VerificationScope: Equatable {
    case autonomousTask(taskID: UUID, taskDescription: String)
    case autonomousReview(goal: String)
    case chatTurn

    var label: String {
        switch self {
        case .autonomousTask: return "autonomous_task"
        case .autonomousReview: return "autonomous_review"
        case .chatTurn: return "chat_turn"
        }
    }
}

/// Per-run state held by VerificationGate while a verification-required task
/// is in flight. Cleared when the gate transitions to .completed or .canceled.
final class VerificationSession {
    let scope: VerificationScope
    let conversationID: UUID?
    let startedAt: Date
    /// Every Verification produced by `verify_completion` calls during this
    /// session. The autonomous loop reads `last?.overallPass` to decide whether
    /// the gate is satisfied.
    private(set) var results: [Verification] = []

    init(scope: VerificationScope, conversationID: UUID?) {
        self.scope = scope
        self.conversationID = conversationID
        self.startedAt = Date()
    }

    func record(_ verification: Verification) {
        results.append(verification)
    }

    var lastResult: Verification? { results.last }
    var hasPassingResult: Bool { results.contains(where: { $0.overallPass }) }
    var attemptCount: Int { results.count }
}

// MARK: - VerificationGate

/// Stateful service shared by `VerifyCompletionTool` and `AutonomousAgentLoop`.
/// The tool calls `runClaims(_:)` whenever the agent invokes `verify_completion`;
/// the loop calls `beginSession`, `requireVerification`, and `endSession` around
/// the completion path. Both sides observe the same `activeSession`.
@MainActor
final class VerificationGate: ObservableObject {

    // MARK: Dependencies

    weak var linuxBridge: LinuxBridge?
    weak var eventStore: AgentEventStore?
    private let urlSession: URLSession

    // MARK: State

    /// The currently active session, if a verification-required task is in
    /// flight. Published so views can observe gate state for diagnostics.
    @Published private(set) var activeSession: VerificationSession?

    init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    // MARK: Session Lifecycle

    /// Open a new verification session. Replaces any prior session — the loop
    /// is single-threaded per conversation so concurrent sessions aren't a
    /// concern; sub-agents run in their own isolated context.
    func beginSession(scope: VerificationScope, conversationID: UUID?) {
        activeSession = VerificationSession(scope: scope, conversationID: conversationID)
    }

    /// Drop the active session. Called by the loop when the task transitions
    /// to .completed, .failed, or .canceled.
    func endSession() {
        activeSession = nil
    }

    // MARK: Claim Execution

    /// Run every claim against the appropriate backend, build a Verification
    /// summary, store it in the active session (if any), and emit one
    /// `.toolCall`-style event per claim plus one rollup event.
    func runClaims(_ claims: [Claim]) async -> Verification {
        var results: [ClaimResult] = []
        var artifacts: [String: Bool] = [:]
        var tests: [TestResult] = []
        var acceptance: [AcceptanceResult] = []

        for claim in claims {
            let result = await runSingle(claim)
            results.append(result)

            switch claim {
            case .fileExists(let path):
                artifacts[path] = result.passed
            case .fileContains(let path, _):
                artifacts[path] = result.passed
                acceptance.append(AcceptanceResult(
                    claim: claim.description,
                    passed: result.passed,
                    actual: result.actual
                ))
            case .commandSucceeds:
                acceptance.append(AcceptanceResult(
                    claim: claim.description,
                    passed: result.passed,
                    actual: result.actual
                ))
            case .urlReturns:
                acceptance.append(AcceptanceResult(
                    claim: claim.description,
                    passed: result.passed,
                    actual: result.actual
                ))
            case .testPasses(let name):
                tests.append(TestResult(
                    name: name,
                    passed: result.passed,
                    output: result.actual
                ))
            }
        }

        let overallPass = !results.isEmpty && results.allSatisfy { $0.passed }
        let verification = Verification(
            artifactsExist: artifacts,
            testsRun: tests,
            acceptanceChecks: acceptance,
            overallPass: overallPass,
            results: results
        )

        activeSession?.record(verification)
        logVerification(verification)
        return verification
    }

    // MARK: - Single-claim runners

    private func runSingle(_ claim: Claim) async -> ClaimResult {
        switch claim {
        case .fileExists(let path):
            return await checkFileExists(path: path)
        case .fileContains(let path, let substring):
            return await checkFileContains(path: path, substring: substring)
        case .commandSucceeds(let cmd):
            return await checkCommandSucceeds(cmd: cmd)
        case .urlReturns(let url, let expectedCode):
            return await checkURLReturns(url: url, expectedCode: expectedCode)
        case .testPasses(let testName):
            return await checkTestPasses(testName: testName)
        }
    }

    private func checkFileExists(path: String) async -> ClaimResult {
        guard let bridge = linuxBridge else {
            return ClaimResult(
                claim: .fileExists(path: path),
                passed: false,
                actual: "linux bridge unavailable",
                detail: "VerificationGate has no LinuxBridge; cannot check file existence."
            )
        }
        do {
            let info = try await bridge.fileInfo(path)
            return ClaimResult(
                claim: .fileExists(path: path),
                passed: true,
                actual: "exists (\(info.size) bytes)",
                detail: nil
            )
        } catch {
            return ClaimResult(
                claim: .fileExists(path: path),
                passed: false,
                actual: "not found",
                detail: error.localizedDescription
            )
        }
    }

    private func checkFileContains(path: String, substring: String) async -> ClaimResult {
        guard let bridge = linuxBridge else {
            return ClaimResult(
                claim: .fileContains(path: path, substring: substring),
                passed: false,
                actual: "linux bridge unavailable",
                detail: "VerificationGate has no LinuxBridge; cannot read file."
            )
        }
        do {
            let content = try await bridge.readFile(path)
            let found = content.contains(substring)
            return ClaimResult(
                claim: .fileContains(path: path, substring: substring),
                passed: found,
                actual: found ? "match found" : "substring not present",
                detail: found ? nil : "File length: \(content.count) chars."
            )
        } catch {
            return ClaimResult(
                claim: .fileContains(path: path, substring: substring),
                passed: false,
                actual: "read failed",
                detail: error.localizedDescription
            )
        }
    }

    private func checkCommandSucceeds(cmd: String) async -> ClaimResult {
        guard let bridge = linuxBridge else {
            return ClaimResult(
                claim: .commandSucceeds(cmd: cmd),
                passed: false,
                actual: "linux bridge unavailable",
                detail: "VerificationGate has no LinuxBridge; cannot run command."
            )
        }
        let result = await bridge.exec(cmd, timeout: 60)
        let passed = result.exitCode == 0
        // Trim noisy stdout for the actual field — keep the full thing in detail.
        let stdoutTail = String(result.stdout.suffix(160)).trimmingCharacters(in: .whitespacesAndNewlines)
        return ClaimResult(
            claim: .commandSucceeds(cmd: cmd),
            passed: passed,
            actual: "exit \(result.exitCode)",
            detail: stdoutTail.isEmpty ? nil : stdoutTail
        )
    }

    private func checkURLReturns(url: String, expectedCode: Int) async -> ClaimResult {
        guard let parsed = URL(string: url) else {
            return ClaimResult(
                claim: .urlReturns(url: url, statusCode: expectedCode),
                passed: false,
                actual: "invalid url",
                detail: nil
            )
        }
        var request = URLRequest(url: parsed)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        do {
            let (_, response) = try await urlSession.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let passed = code == expectedCode
            return ClaimResult(
                claim: .urlReturns(url: url, statusCode: expectedCode),
                passed: passed,
                actual: "HTTP \(code)",
                detail: passed ? nil : "Expected \(expectedCode), got \(code)."
            )
        } catch {
            return ClaimResult(
                claim: .urlReturns(url: url, statusCode: expectedCode),
                passed: false,
                actual: "request failed",
                detail: error.localizedDescription
            )
        }
    }

    /// Heuristic test runner. Without a project manifest the gate can't know
    /// the right command, so it tries the common ones in order: pytest, npm
    /// test, cargo test, swift test, go test. The `testName` arg is forwarded
    /// to the runner as a filter where the runner supports it.
    private func checkTestPasses(testName: String) async -> ClaimResult {
        guard let bridge = linuxBridge else {
            return ClaimResult(
                claim: .testPasses(testName: testName),
                passed: false,
                actual: "linux bridge unavailable",
                detail: "VerificationGate has no LinuxBridge; cannot run tests."
            )
        }

        // Probe for a project manifest. The first one we find drives the runner
        // selection — we don't try multiple frameworks because that risks running
        // unrelated suites and confusing the agent.
        let probe = await bridge.exec(
            "ls package.json Cargo.toml pytest.ini pyproject.toml Package.swift go.mod 2>/dev/null",
            timeout: 5
        )
        let manifests = probe.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let escapedFilter = testName
            .replacingOccurrences(of: "'", with: "'\\''")

        let cmd: String
        if manifests.contains("package.json") {
            cmd = "npm test -- --testNamePattern='\(escapedFilter)' 2>&1 || npm test 2>&1"
        } else if manifests.contains("Cargo.toml") {
            cmd = "cargo test '\(escapedFilter)' 2>&1"
        } else if manifests.contains("pytest.ini") || manifests.contains("pyproject.toml") {
            cmd = "python3 -m pytest -k '\(escapedFilter)' 2>&1"
        } else if manifests.contains("Package.swift") {
            cmd = "swift test --filter '\(escapedFilter)' 2>&1"
        } else if manifests.contains("go.mod") {
            cmd = "go test -run '\(escapedFilter)' ./... 2>&1"
        } else {
            return ClaimResult(
                claim: .testPasses(testName: testName),
                passed: false,
                actual: "no test runner detected",
                detail: "No package.json/Cargo.toml/pyproject.toml/Package.swift/go.mod found in cwd."
            )
        }

        let result = await bridge.exec(cmd, timeout: 180)
        let passed = result.exitCode == 0
        let tail = String(result.stdout.suffix(400)).trimmingCharacters(in: .whitespacesAndNewlines)
        return ClaimResult(
            claim: .testPasses(testName: testName),
            passed: passed,
            actual: passed ? "tests passed" : "exit \(result.exitCode)",
            detail: tail.isEmpty ? nil : tail
        )
    }

    // MARK: - Event Logging

    private func logVerification(_ verification: Verification) {
        guard let store = eventStore else { return }
        let metadata: [String: String] = [
            "scope": activeSession?.scope.label ?? "unknown",
            "claims": String(verification.results.count),
            "passed": String(verification.results.filter(\.passed).count),
            "failed": String(verification.results.filter { !$0.passed }.count),
            "overall_pass": verification.overallPass ? "true" : "false",
            "attempt": String(activeSession?.attemptCount ?? 1)
        ]
        store.log(AgentEvent(
            type: .critique,
            level: .userFacing,
            toolName: "verify_completion",
            outputStatus: verification.overallPass,
            errorCode: verification.overallPass ? nil : "VERIFICATION_FAILED",
            metadata: metadata,
            conversationID: activeSession?.conversationID?.uuidString
        ))
    }

    // MARK: - Feedback Prompts

    /// Build the retry prompt fed back into the loop when one or more claims
    /// failed. The prompt is intentionally explicit about what was checked and
    /// what the gate observed, so the model can target a fix instead of guessing.
    static func buildFailurePrompt(_ verification: Verification) -> String {
        let failed = verification.results.filter { !$0.passed }
        var lines: [String] = []
        lines.append("[Verification Gate] verify_completion failed.")
        lines.append("\(failed.count) of \(verification.results.count) claim(s) did not pass.")
        lines.append("")
        for (idx, result) in failed.enumerated() {
            lines.append("\(idx + 1). \(result.claim.description) → \(result.actual)")
            if let detail = result.detail {
                lines.append("   detail: \(detail)")
            }
        }
        lines.append("")
        lines.append("Fix each failing claim above, then call verify_completion again with the same claims to re-check. Do not say the task is done until verify_completion returns overallPass=true.")
        return lines.joined(separator: "\n")
    }

    /// Prompt fed back when the agent tried to mark a task complete without
    /// having called verify_completion at all.
    static func buildMissingVerificationPrompt() -> String {
        return """
        [Verification Gate] You must call verify_completion before marking this task complete.

        List the concrete checks that prove the work is done. Each claim must be one of:
          • {"type": "fileExists", "path": "/path/to/file"}
          • {"type": "fileContains", "path": "/path/to/file", "substring": "expected text"}
          • {"type": "commandSucceeds", "cmd": "command to run"}
          • {"type": "urlReturns", "url": "https://...", "statusCode": 200}
          • {"type": "testPasses", "testName": "name or filter"}

        What concrete claims can you verify right now?
        """
    }
}
