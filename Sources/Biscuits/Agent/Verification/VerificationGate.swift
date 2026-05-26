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

// MARK: - Concurrency
//
// `VerificationGate` is `@MainActor`-isolated. All session-lifecycle
// transitions and claim-result writes are serialized by the main actor —
// no torn-state hazard. The hazard is at the SEMANTIC level: there is
// exactly ONE `activeSession` slot. `beginSession(...)` overwrites
// whatever's there, and `runClaims(...)` records the result onto the
// current slot. With the M-X.2 follow-up wiring (2026-05-19), every
// per-session multi-session `AssistantService` now holds a `weak var
// verificationGate` pointing at the SAME singleton owned by
// `AutonomousAgentLoop`. If two sessions both enter verify-completion
// territory simultaneously, the second `beginSession` evicts the first
// and the first session's claim results are lost.
//
// FIXME: multi-session re-entrancy. Mutable state shared across sessions:
//   - `activeSession: VerificationSession?` (the single slot).
//   - `activeSession.results` (claim-result accumulator inside the slot).
// Why these race under concurrent multi-session use: every per-session
// service shares the singleton; concurrent `beginSession` calls clobber
// each other's `activeSession`. `runClaims` always writes to the latest
// `activeSession`, so a session that began earlier but ran claims later
// would record into the WRONG session's accumulator.
// Today this is contained:
//   - The autonomous loop's `runVerificationGate` is the only caller
//     that pairs `beginSession` / `endSession`. Per-session multi-session
//     services do NOT have their own autonomous loop, so they cannot open
//     a session of their own — they can only call `runClaims(...)` via
//     `VerifyCompletionTool`, which records onto the currently-active
//     session if one exists (or returns the Verification without storing
//     it on a session, since `activeSession.record` runs inside the call
//     site that owns the session).
// The correct fix shape mirrors `PersonaManager`'s recommended pattern:
// key the active-session state by `conversationID` (or by the task-local
// `MultiSessionContext.currentSessionID`) so two sessions can run
// verification gates concurrently without clobbering each other. Until
// that lands, treat the gate as "the autonomous loop owns the gate state;
// per-session services hold a read-side pointer for reaching `runClaims`
// only".
// How to apply: anyone planning to give per-session sessions their own
// autonomous loops MUST refactor the active-session slot to a keyed map
// first, or wire each session's loop to a freshly-allocated `VerificationGate`
// instance.
@MainActor
final class VerificationGate: ObservableObject {

    // MARK: Dependencies

    weak var linuxBridge: LinuxBridge?
    weak var eventStore: AgentEventStore?

    // MARK: State

    /// Active sessions keyed by conversationID. The autonomous loop's session
    /// uses the conversation's UUID; a nil-keyed session uses UUID() as fallback.
    /// HIGH fix (deep-bug-hunt): replaced the single `activeSession` slot with
    /// a keyed map so two concurrent autonomous loops (multi-session) don't
    /// clobber each other's verification state.
    @Published private(set) var activeSessions: [UUID: VerificationSession] = [:]

    /// Convenience accessor for the single-session case (backward compat).
    /// Returns the most recently begun session when only one exists.
    var activeSession: VerificationSession? {
        activeSessions.values.first
    }

    init() {}

    // MARK: Session Lifecycle

    /// Open a new verification session keyed by conversationID.
    func beginSession(scope: VerificationScope, conversationID: UUID?) {
        let key = conversationID ?? UUID()
        activeSessions[key] = VerificationSession(scope: scope, conversationID: conversationID)
    }

    /// Drop the session for the given conversationID. Falls back to clearing
    /// the first session if conversationID is nil (single-session compat).
    func endSession(conversationID: UUID? = nil) {
        if let key = conversationID {
            activeSessions.removeValue(forKey: key)
        } else {
            // Legacy single-session: clear the first (and presumably only) session.
            activeSessions.removeAll()
        }
    }

    // MARK: Claim Execution

    /// Run every claim against the appropriate backend, build a Verification
    /// summary, store it in the active session (if any), and emit one
    /// `.toolCall`-style event per claim plus one rollup event.
    func runClaims(_ claims: [Claim], conversationID: UUID? = nil) async -> Verification {
        // BUG FIX: Cap claim count. Each command runner has a 60s timeout
        // and each URL fetch a 15s deadline; an LLM that submits 100
        // claims would serialize for many minutes and could be used to
        // DoS the gate. 32 claims is well above any realistic completion
        // proof while bounding the worst-case wall time.
        //
        // HIGH fix (deep-bug-hunt): when truncation occurs, force
        // overallPass = false and surface the truncation so the agent
        // knows to submit remaining claims in a follow-up call.
        let maxClaims = 32
        let truncated = claims.count > maxClaims
        let boundedClaims = Array(claims.prefix(maxClaims))

        var results: [ClaimResult] = []
        var artifacts: [String: Bool] = [:]
        var tests: [TestResult] = []
        var acceptance: [AcceptanceResult] = []

        for claim in boundedClaims {
            // HIGH fix (deep-bug-hunt): check for task cancellation
            // between claims so a user pressing Cancel doesn't hang
            // up to 96 minutes waiting for serial claim execution.
            if Task.isCancelled {
                results.append(ClaimResult(
                    claim: claim,
                    passed: false,
                    actual: "cancelled",
                    detail: "Task was cancelled before this claim could run."
                ))
                break
            }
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

        // HIGH fix (deep-bug-hunt): if claims were truncated, append a
        // synthetic failed result and force overallPass = false so the
        // agent cannot declare completion on un-verified work.
        if truncated {
            let dropped = claims.count - maxClaims
            results.append(ClaimResult(
                claim: .fileExists(path: "[truncation-marker]"),
                passed: false,
                actual: "\(dropped) additional claim(s) were not checked",
                detail: "Submit the remaining claims in a follow-up verify_completion call."
            ))
        }
        let overallPass = !truncated && !results.isEmpty && results.allSatisfy { $0.passed }
        let verification = Verification(
            artifactsExist: artifacts,
            testsRun: tests,
            acceptanceChecks: acceptance,
            overallPass: overallPass,
            results: results
        )

        // Record to the correct keyed session.
        let session: VerificationSession? = {
            if let cid = conversationID {
                return activeSessions[cid]
            }
            return activeSessions.values.first
        }()
        session?.record(verification)
        logVerification(verification, session: session)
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
        // SECURITY: `commandSucceeds` used to pass the agent-supplied
        // `cmd` straight into `bridge.exec`. `verify_completion` is now
        // classified as mutating and gated as `.confirm`, but this claim
        // shape is still disabled until a claim-aware permission gate can
        // distinguish pure probes from shell execution.
        _ = bridge  // suppress unused-variable warning for the guard
        return ClaimResult(
            claim: .commandSucceeds(cmd: cmd),
            passed: false,
            actual: "claim type disabled",
            detail: "commandSucceeds claims are disabled because they bypass the permission matrix. Use terminal_run to execute the command, then verify the result with fileExists or fileContains."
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
        // The URL is LLM-controlled (the agent emits `urlReturns` claims via
        // `verify_completion`). Route through `SSRFGuardedFetcher` so DNS is
        // resolved once at preflight and the socket is pinned to that
        // validated IP literal — closing the TOCTOU window URLSession leaves
        // open between preflight resolve and TCP-connect resolve. The fetcher
        // also re-validates redirect targets and rejects private/reserved
        // ranges + cloud-metadata endpoints. Body is discarded; the cap is
        // generous (1 MB) so a typical landing page doesn't trip
        // `responseTooLarge` while we only inspect the status code.
        do {
            let (_, response) = try await SSRFGuardedFetcher.fetch(
                request: request,
                maxBytes: 1 * 1024 * 1024,
                timeout: 15
            )
            let code = response.statusCode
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
            // BUG FIX (MED-9): the previous fallback `|| npm test 2>&1`
            // launched the FULL test suite if the filtered test failed —
            // which is the common case for any single test failure. A non-
            // matching filter would then run an unbounded suite inside the
            // 180-second verification budget. Drop the fallback: if the
            // filtered test fails, return failure (the agent can re-issue
            // with a different filter or fall back to its own retry logic).
            cmd = "npm test -- --testNamePattern='\(escapedFilter)' 2>&1"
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

    private func logVerification(_ verification: Verification, session: VerificationSession? = nil) {
        guard let store = eventStore else { return }
        let effectiveSession = session ?? activeSession
        let metadata: [String: String] = [
            "scope": effectiveSession?.scope.label ?? "unknown",
            "claims": String(verification.results.count),
            "passed": String(verification.results.filter(\.passed).count),
            "failed": String(verification.results.filter { !$0.passed }.count),
            "overall_pass": verification.overallPass ? "true" : "false",
            "attempt": String(effectiveSession?.attemptCount ?? 1)
        ]
        store.log(AgentEvent(
            type: .critique,
            level: .userFacing,
            toolName: "verify_completion",
            outputStatus: verification.overallPass,
            errorCode: verification.overallPass ? nil : "VERIFICATION_FAILED",
            metadata: metadata,
            conversationID: effectiveSession?.conversationID?.uuidString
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

    // MARK: - Phase 2 (Agent Auto) Tightened Gate

    /// Reasons a Level 3 task may fail the tightened final gate. Surfaced
    /// to the autonomous loop so the user-facing failure message can
    /// enumerate the exact misses.
    enum AgentAutoGateMiss: Equatable {
        /// `verify_completion` was never called for this session.
        case missingVerifyCall
        /// The most recent `verify_completion` did not pass.
        case verificationFailed
        /// One or more files claimed to be changed don't exist on disk.
        case missingArtifacts([String])
        /// Code-touching task didn't run any tests/builds, judged by absence
        /// of `terminal_run` or test-runner tool calls in the audit log.
        case noTestsRun
        /// At least one `requireApproval` decision had no follow-up audit
        /// event resolving it to user-approved / auto-approved / denied.
        case unresolvedApprovals(Int)
        /// One or more external actions in the audit log were neither
        /// allowlisted nor approved.
        case externalActionsNotApproved([String])

        var description: String {
            switch self {
            case .missingVerifyCall:
                return "verify_completion was not called for this task"
            case .verificationFailed:
                return "verify_completion did not return overallPass=true"
            case .missingArtifacts(let xs):
                return "claimed artifacts missing: \(xs.joined(separator: ", "))"
            case .noTestsRun:
                return "task involved code changes but no tests / builds ran"
            case .unresolvedApprovals(let n):
                return "\(n) requireApproval decision(s) without a matching resolution"
            case .externalActionsNotApproved(let xs):
                return "external action(s) not approved: \(xs.joined(separator: ", "))"
            }
        }
    }

    /// Result of the tightened Level 3 final gate.
    struct AgentAutoGateResult: Equatable {
        let passed: Bool
        let misses: [AgentAutoGateMiss]
    }

    /// Phase 2 final verification gate for Agent Auto. Tighter than the
    /// chat-turn gate: requires verify_completion to have passed AND every
    /// requireApproval audit event to have a matching resolution AND every
    /// external action to be either pre-approved or user-confirmed.
    ///
    /// The audit-log scan is best-effort — events are matched by
    /// `(toolName, conversationID)` pairing within this session's window.
    /// Callers should treat a `passed == false` result as advisory and
    /// surface the misses to the user so they can resolve each one
    /// individually.
    func runAgentAutoFinalGate(
        eventStore: AgentEventStore?,
        bridge: LinuxBridge?,
        sessionStartedAt: Date,
        codeTaskHeuristic: Bool
    ) async -> AgentAutoGateResult {
        var misses: [AgentAutoGateMiss] = []

        // 1. verify_completion must have run AND passed.
        guard let session = activeSession else {
            return AgentAutoGateResult(passed: false, misses: [.missingVerifyCall])
        }
        guard let last = session.lastResult else {
            misses.append(.missingVerifyCall)
            return AgentAutoGateResult(passed: false, misses: misses)
        }
        if !last.overallPass {
            misses.append(.verificationFailed)
        }

        // 2. Claimed artifacts (fileExists / fileContains) must actually
        //    exist on disk. The verify_completion runner already checked
        //    these — a fresh check defends against the file being deleted
        //    between the verify call and the gate decision.
        if let bridge = bridge {
            var missingPaths: [String] = []
            // HIGH fix (deep-bug-hunt): cap the number of re-checked paths
            // and add cancellation between iterations to avoid blocking the
            // final gate for tens of seconds on large artifact lists.
            let maxArtifactRecheck = 20
            var checkedCount = 0
            for (path, _) in last.artifactsExist {
                if Task.isCancelled { break }
                guard checkedCount < maxArtifactRecheck else { break }
                checkedCount += 1
                do {
                    _ = try await bridge.fileInfo(path)
                } catch {
                    missingPaths.append(path)
                }
            }
            if !missingPaths.isEmpty {
                misses.append(.missingArtifacts(missingPaths))
            }
        }

        // 3. Audit-log scan. Only runs when an event store is wired.
        if let store = eventStore {
            let events = store.query(
                since: sessionStartedAt,
                limit: 5000
            )
            // 3a. Code-task heuristic: at least one terminal_run / test
            //     runner call must appear if codeTaskHeuristic is true.
            if codeTaskHeuristic {
                let testish: Set<String> = [
                    "terminal_run", "ide_test_run",
                ]
                let sawTest = events.contains {
                    if let n = $0.toolName, testish.contains(n) { return true }
                    return false
                }
                if !sawTest {
                    misses.append(.noTestsRun)
                }
            }
            // 3b. Approval reconciliation. Every requireApproval outcome
            //     in the audit log must have been resolved. We use the
            //     metadata `outcome` key written by AutonomyResolver:
            //     `userApproved` / `autoApproved` / `denied` are resolved;
            //     anything else (including a missing key) is unresolved.
            var unresolved = 0
            for ev in events where ev.type == .permissionCheck {
                let meta = decodeMetadata(ev.metadata)
                let outcome = meta["outcome"] ?? ""
                if outcome.isEmpty {
                    unresolved += 1
                }
            }
            if unresolved > 0 {
                misses.append(.unresolvedApprovals(unresolved))
            }
            // 3c. External actions: any audit event with metadata
            //     `risk: medium` or `risk: high` AND a non-approved
            //     outcome. The router writes the autonomy-decision audit
            //     entry with both fields, so we can scan in one pass.
            var notApproved: [String] = []
            for ev in events where ev.type == .permissionCheck {
                let meta = decodeMetadata(ev.metadata)
                let risk = meta["risk"] ?? ""
                let outcome = meta["outcome"] ?? ""
                if (risk == "medium" || risk == "high")
                    && outcome != "userApproved"
                    && outcome != "autoApproved" {
                    notApproved.append(ev.toolName ?? "unknown")
                }
            }
            if !notApproved.isEmpty {
                misses.append(.externalActionsNotApproved(notApproved))
            }
        }

        return AgentAutoGateResult(passed: misses.isEmpty, misses: misses)
    }

    /// Decode the JSON-encoded metadata stored on an AgentEvent.
    private func decodeMetadata(_ raw: String?) -> [String: String] {
        guard let raw = raw,
              let data = raw.data(using: .utf8),
              let dict = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return dict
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
