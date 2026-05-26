import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Autonomous Task Runner
//
// Phase-based execution engine for long-running autonomous tasks. Where the
// existing `AutonomousAgentLoop` decomposes a request into flat subtasks and
// executes them one-at-a-time, the runner layers a higher-level state machine
// on top: plan -> execute -> review -> debug -> advance -> complete.
//
// Each phase gets its own AssistantService conversation cycle but carries
// forward the plan state, so the agent has full context of what it's built
// so far. The self-review phase runs the output (build, test, lint) and
// the self-debug phase feeds errors back for up to 3 fix attempts.
//
// Integration:
// - Wraps AutonomousAgentLoop as the per-phase executor.
// - Uses ProcessKeepAlive and BackgroundTaskEngine for power management.
// - Persists state via AutonomousStatePersistence for crash recovery.
// - Respects CostGovernor budget limits.
// - Publishes progress for the AutonomousTaskView UI.

// MARK: - Data Models

/// A phase in the autonomous task execution pipeline.
struct TaskPhase: Identifiable, Equatable {
    // BUG FIX: `id` was `let`, which prevented `restoreFromSnapshot` from
    // preserving the persisted identity across a crash. Making it `var`
    // lets the restore path carry the snapshot's UUID forward; init still
    // assigns a fresh UUID by default so the call sites that allocate new
    // phases remain unchanged.
    var id: UUID
    let index: Int
    var name: String
    var description: String
    var status: PhaseStatus
    var startedAt: Date?
    var completedAt: Date?
    /// Number of debug attempts made during this phase.
    var debugAttempts: Int
    /// Error output from the review step, if any.
    var reviewErrors: String?
    /// Summary of what was accomplished in this phase.
    var result: String?

    init(index: Int, name: String, description: String) {
        self.id = UUID()
        self.index = index
        self.name = name
        self.description = description
        self.status = .pending
        self.startedAt = nil
        self.completedAt = nil
        self.debugAttempts = 0
        self.reviewErrors = nil
        self.result = nil
    }
}

enum PhaseStatus: String, Codable, Equatable {
    case pending
    case executing
    case reviewing
    case debugging
    case completed
    case failed
    case skipped

    var icon: String {
        switch self {
        case .pending: return "circle"
        case .executing: return "play.circle.fill"
        case .reviewing: return "magnifyingglass.circle.fill"
        case .debugging: return "wrench.and.screwdriver.fill"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .skipped: return "forward.fill"
        }
    }

    var isTerminal: Bool {
        self == .completed || self == .failed || self == .skipped
    }
}

/// A single entry in the progress log stream. The UI renders these in a
/// scrolling list for real-time visibility into what the agent is doing.
struct ProgressEntry: Identifiable, Equatable {
    let id: UUID
    let timestamp: Date
    let phaseIndex: Int?
    let category: Category
    let message: String

    enum Category: String, Equatable {
        case planning
        case executing
        case reviewing
        case debugging
        case completed
        case error
        case info
    }

    init(phaseIndex: Int? = nil, category: Category, message: String) {
        self.id = UUID()
        self.timestamp = Date()
        self.phaseIndex = phaseIndex
        self.category = category
        self.message = message
    }
}

/// Snapshot for crash-safe persistence of the runner's state.
struct TaskRunnerSnapshot: Codable, Equatable {
    let originalPrompt: String
    let overallGoal: String
    let phases: [PersistedPhase]
    let currentPhaseIndex: Int
    let state: String
    let conversationID: UUID?
    let startedAt: Date
    let updatedAt: Date
    let totalCostUSD: Double

    struct PersistedPhase: Codable, Equatable {
        let id: UUID
        let index: Int
        let name: String
        let description: String
        let status: String
        let debugAttempts: Int
        let reviewErrors: String?
        let result: String?
    }
}

// MARK: - Autonomous Task Runner

@MainActor
final class AutonomousTaskRunner: ObservableObject {

    // MARK: - Types

    enum RunnerState: Equatable {
        case idle
        case planning
        case executing(phaseIndex: Int, total: Int)
        case reviewing(phaseIndex: Int)
        case debugging(phaseIndex: Int, attempt: Int)
        case advancing
        case paused
        case completed
        case failed(String)
    }

    // MARK: - Published State

    @Published private(set) var state: RunnerState = .idle
    @Published private(set) var phases: [TaskPhase] = []
    @Published private(set) var currentPhaseIndex: Int = 0
    @Published private(set) var progressLog: [ProgressEntry] = []
    @Published private(set) var startedAt: Date?
    @Published private(set) var totalCostUSD: Double = 0

    /// Estimated time remaining, computed from completed vs. total phases
    /// and the average phase duration so far.
    var estimatedTimeRemaining: TimeInterval? {
        guard let start = startedAt, !phases.isEmpty else { return nil }
        let completedPhases = phases.filter { $0.status.isTerminal }
        guard !completedPhases.isEmpty else { return nil }

        let elapsed = Date().timeIntervalSince(start)
        let avgPerPhase = elapsed / Double(completedPhases.count)
        let remainingPhases = phases.count - completedPhases.count
        return avgPerPhase * Double(remainingPhases)
    }

    /// Formatted string for the estimated time remaining.
    var estimatedTimeRemainingFormatted: String? {
        guard let remaining = estimatedTimeRemaining else { return nil }
        if remaining < 60 { return "< 1 min" }
        if remaining < 3600 {
            return "\(Int(remaining / 60))m remaining"
        }
        let hours = Int(remaining / 3600)
        let mins = Int((remaining.truncatingRemainder(dividingBy: 3600)) / 60)
        return "\(hours)h \(mins)m remaining"
    }

    // MARK: - Dependencies

    /// The existing autonomous agent loop used as the per-phase executor.
    private let autonomousLoop: AutonomousAgentLoop
    private let assistantService: AssistantService
    private let settingsStore: BiscuitsSettingsStore
    private let backgroundEngine: BackgroundTaskEngine
    private var persistence: AutonomousStatePersistence?
    private weak var costGovernor: CostGovernor?
    private weak var verificationGate: VerificationGate?

    /// Callback to create a fresh conversation for each phase or for
    /// scheduled task execution. Set by AppCoordinator.
    var createConversation: (() -> Conversation)?

    /// Callback to save a conversation after modification. Set by AppCoordinator.
    var saveConversation: ((Conversation) -> Void)?

    /// Maximum debug attempts per phase before marking the phase as failed.
    private let maxDebugAttempts = 3

    private var runTask: Task<Void, Never>?
    private var originalPrompt: String = ""
    private var overallGoal: String = ""
    private var activeConversationID: UUID?
    /// One-way pause signal that survives state overwrites inside
    /// `executePhase`. Cleared only by `resume()` or `cancel()`.
    private var pauseRequested: Bool = false

    // MARK: - Init

    init(autonomousLoop: AutonomousAgentLoop,
         assistantService: AssistantService,
         settingsStore: BiscuitsSettingsStore,
         backgroundEngine: BackgroundTaskEngine) {
        self.autonomousLoop = autonomousLoop
        self.assistantService = assistantService
        self.settingsStore = settingsStore
        self.backgroundEngine = backgroundEngine
    }

    /// Wire optional dependencies post-init (mirrors AppCoordinator pattern).
    func configure(persistence: AutonomousStatePersistence?,
                   costGovernor: CostGovernor?,
                   verificationGate: VerificationGate?) {
        self.persistence = persistence
        self.costGovernor = costGovernor
        self.verificationGate = verificationGate
    }

    // MARK: - Entry Point

    /// Whether the runner is currently executing a task (user-initiated or scheduled).
    var isBusy: Bool {
        switch state {
        case .idle, .completed: return false
        case .failed: return false
        default: return true
        }
    }

    /// Start a long-running autonomous task. Decomposes the prompt into phases,
    /// then executes each one with self-review and self-debug cycles.
    func start(prompt: String) {
        guard state == .idle || state == .completed || isTerminalState else {
            logProgress(category: .error, message: "Cannot start: runner is already active (state=\(state))")
            return
        }

        reset()
        originalPrompt = prompt
        startedAt = Date()

        backgroundEngine.taskDidStart(reason: "Autonomous task: \(prompt.prefix(60))")

        runTask = Task { [weak self] in
            guard let self else { return }
            defer { self.backgroundEngine.taskDidEnd() }
            await self.runFullPipeline(prompt: prompt)
        }
    }

    /// Start a task for a scheduled execution context. Uses `.scheduled` mode
    /// and returns a result suitable for TaskScheduler.
    /// Returns a failure result if the runner is already busy with another task.
    func startScheduled(task: ScheduledTask) async -> ScheduledTaskResult {
        guard !isBusy else {
            BiscuitsLog.autonomous.warning("AutonomousTaskRunner: cannot run scheduled task '\(task.name)' — runner is busy")
            return ScheduledTaskResult(
                success: false,
                summary: "Skipped: runner was busy with another task",
                startedAt: Date(),
                completedAt: Date(),
                costUSD: nil
            )
        }

        reset()
        originalPrompt = task.prompt
        startedAt = Date()

        backgroundEngine.taskDidStart(reason: "Scheduled: \(task.name)", isScheduled: true)
        defer { backgroundEngine.taskDidEnd() }

        await runFullPipeline(prompt: task.prompt)

        let success = state == .completed
        let summary = phases.map { phase -> String in
            let icon = phase.status == .completed ? "done" : phase.status.rawValue
            return "[\(icon)] \(phase.name)"
        }.joined(separator: "\n")

        return ScheduledTaskResult(
            success: success,
            summary: summary.isEmpty ? (success ? "Completed successfully" : "Failed") : summary,
            startedAt: startedAt ?? Date(),
            completedAt: Date(),
            costUSD: totalCostUSD
        )
    }

    // MARK: - Controls

    /// Pause execution after the current phase action completes. Sets a
    /// separate `pauseRequested` flag so that state overwrites inside
    /// `executePhase` cannot silently un-pause the runner.
    func pause() {
        guard !isTerminalState else { return }
        pauseRequested = true
        state = .paused
        logProgress(category: .info, message: "Paused by user")
    }

    /// Resume from paused state.
    func resume() {
        guard state == .paused else { return }
        pauseRequested = false
        state = .advancing  // Prevent double-resume race
        logProgress(category: .info, message: "Resumed by user")

        runTask = Task { [weak self] in
            guard let self else { return }
            // Find the first non-terminal phase and continue from there.
            let resumeIndex = self.phases.firstIndex(where: { !$0.status.isTerminal }) ?? self.phases.count
            self.currentPhaseIndex = resumeIndex
            await self.executeRemainingPhases()
        }
    }

    /// Cancel the entire run.
    func cancel() {
        pauseRequested = false
        runTask?.cancel()
        runTask = nil

        for i in phases.indices where !phases[i].status.isTerminal {
            phases[i].status = .skipped
        }

        state = .idle
        backgroundEngine.taskDidEnd()
        logProgress(category: .info, message: "Cancelled by user")
    }

    // MARK: - Pipeline

    /// The full autonomous pipeline: plan -> execute each phase -> complete.
    private func runFullPipeline(prompt: String) async {
        // Phase 1: Planning
        state = .planning
        logProgress(category: .planning, message: "Analyzing task and generating execution plan...")

        let phaseDescriptions = await generatePhases(for: prompt)
        guard !phaseDescriptions.isEmpty else {
            // Simple task — run as a single phase
            phases = [TaskPhase(index: 0, name: "Execute", description: prompt)]
            overallGoal = prompt
            logProgress(category: .planning, message: "Single-phase task detected")
            await executeRemainingPhases()
            return
        }

        phases = phaseDescriptions.enumerated().map { index, desc in
            TaskPhase(index: index, name: "Phase \(index + 1)", description: desc)
        }
        logProgress(category: .planning, message: "Plan created with \(phases.count) phases")

        await executeRemainingPhases()
    }

    /// Execute all remaining (non-terminal) phases starting from currentPhaseIndex.
    private func executeRemainingPhases() async {
        for i in currentPhaseIndex..<phases.count {
            guard !Task.isCancelled else { break }
            guard !pauseRequested else { break }

            currentPhaseIndex = i
            let success = await executePhase(index: i)

            // Accumulate cost for this phase's conversation. Each phase
            // creates a fresh conversation (stored in activeConversationID),
            // so query the governor for THAT conversation's total rather
            // than relying on `costThisConversation` which tracks whichever
            // conversation last posted a ledger entry.
            if let phaseConvID = activeConversationID,
               let phaseCost = costGovernor?.costForConversation(phaseConvID) {
                totalCostUSD += max(0, phaseCost)
            }

            // Bug #15 fix: persist snapshot after each phase for crash recovery
            snapshotState()

            if !success && phases[i].status == .failed {
                // BUG FIX: phases[i] is already terminal (.failed) here, so the
                // filter excludes it and `remainingCount` is the count of
                // non-terminal phases AFTER i. The previous `<= 1` check gave
                // up whenever only one non-terminal phase remained — meaning
                // the very last phase was never attempted after any earlier
                // failure. Use `< 1` (i.e. zero) so the runner only gives up
                // when there's truly nothing left to try.
                let remainingCount = phases[i...].filter({ !$0.status.isTerminal }).count
                if remainingCount < 1 {
                    state = .failed("Phase '\(phases[i].name)' failed: \(phases[i].reviewErrors ?? "unknown error")")
                    return
                }
                // Mark as failed but continue to next phase
                logProgress(phaseIndex: i, category: .error,
                           message: "Phase failed, continuing to next phase")
            }

            // Apply inter-call delay from the background engine
            let delay = backgroundEngine.currentMode.interCallDelay
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }

            // Check for system sleep advisory
            if backgroundEngine.consumeShouldSaveAndPause() {
                snapshotState()
                logProgress(category: .info, message: "System going to sleep - saving state and pausing")
                state = .paused
                return
            }
        }

        // All phases complete
        if phases.allSatisfy({ $0.status.isTerminal }) {
            let allSucceeded = phases.allSatisfy({ $0.status == .completed || $0.status == .skipped })
            if allSucceeded {
                state = .completed
                logProgress(category: .completed, message: "All phases completed successfully")
            } else {
                let failedNames = phases.filter({ $0.status == .failed }).map(\.name).joined(separator: ", ")
                state = .failed("Failed phases: \(failedNames)")
                logProgress(category: .error, message: "Task completed with failures: \(failedNames)")
            }
            // Clean completion — remove snapshot so it doesn't trigger restore on next launch
            clearSnapshot()
        }
    }

    /// Persist a snapshot of current runner state for crash recovery.
    private func snapshotState() {
        let snapshot = TaskRunnerSnapshot(
            originalPrompt: originalPrompt,
            overallGoal: overallGoal,
            phases: phases.map { phase in
                TaskRunnerSnapshot.PersistedPhase(
                    id: phase.id, index: phase.index, name: phase.name,
                    description: phase.description, status: phase.status.rawValue,
                    debugAttempts: phase.debugAttempts, reviewErrors: phase.reviewErrors,
                    result: phase.result
                )
            },
            currentPhaseIndex: currentPhaseIndex,
            state: "\(state)",
            conversationID: activeConversationID,
            startedAt: startedAt ?? Date(),
            updatedAt: Date(),
            totalCostUSD: totalCostUSD
        )
        // Write the runner-level snapshot to its own file alongside the
        // AutonomousStatePersistence snapshot. Best-effort: errors logged, not thrown.
        do {
            let data = try JSONEncoder().encode(snapshot)
            let url = BiscuitsStorage.directory(named: "v2")
                .appendingPathComponent("TaskRunnerSnapshot.json")
            // TOCTOU guard (matches fixes #91/#103/#104/#110/#111/#112/#113/#114):
            // the atomic-write creates a temp file at the process umask (0022 ->
            // 0644, world-readable) before the OS rename commits it into place.
            // TaskRunnerSnapshot contains the original user prompt, the LLM-
            // authored overall goal, every phase's description and result body,
            // and the active conversation ID — users routinely paste
            // credentials/tokens/PII into autonomous task prompts. Narrow the
            // birth mode to 0600 via umask wrap; belt-and-suspenders setAttributes
            // covers any pre-existing file being overwritten.
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            BiscuitsLog.autonomous.error("AutonomousTaskRunner: snapshot save failed — \(error.localizedDescription)")
        }
    }

    // MARK: - Phase Execution

    /// Execute a single phase through the full cycle: execute -> review -> debug loop.
    private func executePhase(index: Int) async -> Bool {
        guard index < phases.count else { return false }

        phases[index].status = .executing
        phases[index].startedAt = Date()
        state = .executing(phaseIndex: index, total: phases.count)
        logProgress(phaseIndex: index, category: .executing,
                   message: "Starting: \(phases[index].description)")

        // Execute the phase using the autonomous loop
        var conversation = createConversation?() ?? Conversation(title: "Autonomous Phase \(index + 1)")
        activeConversationID = conversation.id

        let phasePrompt = buildPhasePrompt(phaseIndex: index)
        let executeSuccess = await runPhaseExecution(prompt: phasePrompt, conversation: &conversation)

        if !executeSuccess {
            phases[index].status = .failed
            phases[index].completedAt = Date()
            phases[index].reviewErrors = "Execution failed"
            logProgress(phaseIndex: index, category: .error, message: "Execution failed")
            saveConversation?(conversation)
            return false
        }

        // Self-review: run tests/build/lint
        phases[index].status = .reviewing
        state = .reviewing(phaseIndex: index)
        logProgress(phaseIndex: index, category: .reviewing, message: "Self-reviewing output...")

        let reviewResult = await selfReview(phaseIndex: index, conversation: &conversation)

        if reviewResult.passed {
            phases[index].status = .completed
            phases[index].completedAt = Date()
            phases[index].result = reviewResult.summary
            logProgress(phaseIndex: index, category: .completed,
                       message: "Phase completed: \(reviewResult.summary.prefix(100))")
            saveConversation?(conversation)
            return true
        }

        // Self-debug loop: up to maxDebugAttempts. Track the latest review
        // errors so each debug attempt targets the CURRENT failures, not the
        // stale errors from the original review.
        var currentErrors = reviewResult.errors
        phases[index].reviewErrors = currentErrors
        for attempt in 1...maxDebugAttempts {
            guard !Task.isCancelled, !pauseRequested else { break }

            phases[index].status = .debugging
            phases[index].debugAttempts = attempt
            state = .debugging(phaseIndex: index, attempt: attempt)
            logProgress(phaseIndex: index, category: .debugging,
                       message: "Debug attempt \(attempt)/\(maxDebugAttempts): fixing errors...")

            let debugSuccess = await selfDebug(
                phaseIndex: index,
                errors: currentErrors,
                attempt: attempt,
                conversation: &conversation
            )

            if debugSuccess {
                // Re-review after fix
                phases[index].status = .reviewing
                state = .reviewing(phaseIndex: index)
                logProgress(phaseIndex: index, category: .reviewing, message: "Re-reviewing after fix...")

                let reReview = await selfReview(phaseIndex: index, conversation: &conversation)
                if reReview.passed {
                    phases[index].status = .completed
                    phases[index].completedAt = Date()
                    phases[index].result = reReview.summary
                    phases[index].reviewErrors = nil
                    logProgress(phaseIndex: index, category: .completed,
                               message: "Phase completed after \(attempt) debug attempt(s)")
                    saveConversation?(conversation)
                    return true
                }
                currentErrors = reReview.errors
                phases[index].reviewErrors = currentErrors
            }
        }

        // Exhausted debug attempts
        phases[index].status = .failed
        phases[index].completedAt = Date()
        logProgress(phaseIndex: index, category: .error,
                   message: "Failed after \(maxDebugAttempts) debug attempts")
        saveConversation?(conversation)
        return false
    }

    // MARK: - Phase Helpers

    /// Generate execution phases from the user prompt via the TaskPlanner.
    private func generatePhases(for prompt: String) async -> [String] {
        guard let planner = autonomousLoop.taskPlanner else {
            return [prompt]
        }

        do {
            let plan = try await planner.generatePlan(for: prompt)
            overallGoal = plan.goal
            let descriptions = plan.steps.map(\.description)
            return descriptions.count > 1 ? descriptions : []
        } catch {
            BiscuitsLog.autonomous.error("AutonomousTaskRunner: planning failed — \(error.localizedDescription)")
            overallGoal = prompt
            return []
        }
    }

    /// Build the prompt for a specific phase, including context from completed phases.
    private func buildPhasePrompt(phaseIndex: Int) -> String {
        let phase = phases[phaseIndex]
        var parts: [String] = []

        parts.append("[Autonomous Task Runner — Phase \(phaseIndex + 1) of \(phases.count)]")
        parts.append("Overall goal: \(overallGoal)")
        parts.append("")

        // Include completed phase summaries for context
        let completedSummaries = phases.prefix(phaseIndex)
            .filter { $0.status == .completed }
            .map { "- Phase \($0.index + 1) (\($0.name)): \($0.result ?? "done")" }

        if !completedSummaries.isEmpty {
            parts.append("Completed phases:")
            parts.append(contentsOf: completedSummaries)
            parts.append("")
        }

        parts.append("Current phase: \(phase.description)")
        parts.append("")
        parts.append("Execute this phase thoroughly. Use all necessary tools. When done, the output will be automatically reviewed.")

        return parts.joined(separator: "\n")
    }

    /// Run the phase execution using AssistantService.
    private func runPhaseExecution(prompt: String, conversation: inout Conversation) async -> Bool {
        do {
            try await assistantService.send(userText: prompt, conversation: &conversation)
            // Check for tool errors in recent messages
            let hasToolErrors = conversation.messages.suffix(5).contains { msg in
                msg.role == .tool && (msg.toolResult?.isError == true)
            }
            return !hasToolErrors
        } catch {
            BiscuitsLog.autonomous.error("AutonomousTaskRunner: phase execution error — \(error.localizedDescription)")
            return false
        }
    }

    /// Self-review: ask the agent to check its own output by running appropriate
    /// verification commands (build, test, lint) based on the project context.
    private func selfReview(phaseIndex: Int, conversation: inout Conversation) async -> ReviewResult {
        let reviewPrompt = """
        [Self-Review — Phase \(phaseIndex + 1)]
        You just completed: \(phases[phaseIndex].description)

        Now verify your work:
        1. Run the build/compile command if you wrote code (e.g., npm run build, cargo check, python -c "import ...")
        2. Run any tests if they exist (e.g., npm test, pytest, cargo test)
        3. Check for obvious errors in the files you created/modified
        4. Verify the output matches what was requested

        Report what you found. If everything passes, say "REVIEW_PASSED". If there are errors, list them clearly.
        """

        do {
            try await assistantService.send(userText: reviewPrompt, conversation: &conversation)

            // Check the response for pass/fail indicators.
            // Use structured markers: REVIEW_PASSED must appear on its own line
            // to avoid false positives from natural language like "shall come to pass".
            if let response = conversation.messages.last(where: { $0.role == .assistant })?.text {
                let lines = response.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
                let hasExplicitPass = lines.contains(where: {
                    $0 == "REVIEW_PASSED" || $0 == "REVIEW_PASSED." || $0.hasPrefix("REVIEW_PASSED")
                })

                let toolErrors = conversation.messages.suffix(8).contains { msg in
                    msg.role == .tool && (msg.toolResult?.isError == true)
                }

                if hasExplicitPass && !toolErrors {
                    return ReviewResult(passed: true, summary: String(response.prefix(200)), errors: "")
                }

                // Extract error details
                let errorLines = response.components(separatedBy: .newlines)
                    .filter { line in
                        let l = line.lowercased()
                        return l.contains("error") || l.contains("fail") || l.contains("warning")
                            || l.contains("not found") || l.contains("undefined")
                    }
                    .prefix(10)
                    .joined(separator: "\n")

                return ReviewResult(
                    passed: false,
                    summary: String(response.prefix(200)),
                    errors: errorLines.isEmpty ? String(response.prefix(500)) : errorLines
                )
            }

            return ReviewResult(passed: true, summary: "No review output", errors: "")
        } catch {
            return ReviewResult(passed: false, summary: "Review failed", errors: error.localizedDescription)
        }
    }

    /// Self-debug: feed the error output back to the agent and ask it to fix.
    private func selfDebug(phaseIndex: Int, errors: String, attempt: Int,
                          conversation: inout Conversation) async -> Bool {
        let debugPrompt = """
        [Self-Debug — Phase \(phaseIndex + 1), Attempt \(attempt)/\(maxDebugAttempts)]
        The review found errors in your work:

        \(errors)

        Fix these errors now. Focus on the specific issues listed above.
        After fixing, the output will be re-reviewed automatically.
        """

        do {
            try await assistantService.send(userText: debugPrompt, conversation: &conversation)
            let hasToolErrors = conversation.messages.suffix(5).contains { msg in
                msg.role == .tool && (msg.toolResult?.isError == true)
            }
            // Also check if the model itself reported inability to fix
            let modelGaveUp = conversation.messages.suffix(3)
                .filter { $0.role == .assistant }
                .contains { msg in
                    // BUG FIX (LOW-3): `msg.text` is non-optional `String`,
                    // so `?? ""` was dead code that generated a compiler
                    // warning and obscured the type.
                    let lower = msg.text.lowercased()
                    return lower.contains("cannot fix") || lower.contains("unable to fix")
                        || lower.contains("don't know how to fix") || lower.contains("can't fix")
                        || lower.contains("beyond my ability")
                }
            return !hasToolErrors && !modelGaveUp
        } catch {
            BiscuitsLog.autonomous.error("AutonomousTaskRunner: debug attempt failed — \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Progress Logging

    private func logProgress(phaseIndex: Int? = nil, category: ProgressEntry.Category, message: String) {
        let entry = ProgressEntry(phaseIndex: phaseIndex, category: category, message: message)
        progressLog.append(entry)

        // Trim log to prevent unbounded growth (keep last 500 entries)
        if progressLog.count > 500 {
            progressLog = Array(progressLog.suffix(500))
        }

        BiscuitsLog.autonomous.info("AutonomousTaskRunner: [\(category.rawValue)] \(message)")
    }

    // MARK: - State Helpers

    private var isTerminalState: Bool {
        if case .completed = state { return true }
        if case .failed = state { return true }
        return false
    }

    private func reset() {
        runTask?.cancel()
        runTask = nil
        state = .idle
        phases = []
        currentPhaseIndex = 0
        progressLog = []
        startedAt = nil
        totalCostUSD = 0
        originalPrompt = ""
        overallGoal = ""
        activeConversationID = nil
        pauseRequested = false
    }

    // MARK: - Crash Recovery

    /// Path to the runner snapshot file.
    private static let snapshotURL = BiscuitsStorage.directory(named: "v2")
        .appendingPathComponent("TaskRunnerSnapshot.json")

    /// Attempt to restore from a persisted snapshot after a crash. Returns
    /// true if a snapshot was found and the runner state was restored. The
    /// caller should present a "Resume?" prompt to the user.
    @discardableResult
    func restoreFromSnapshot() -> Bool {
        let url = Self.snapshotURL
        guard FileManager.default.fileExists(atPath: url.path) else { return false }

        do {
            let data = try Data(contentsOf: url)
            let snapshot = try JSONDecoder().decode(TaskRunnerSnapshot.self, from: data)

            // Restore phase state
            originalPrompt = snapshot.originalPrompt
            overallGoal = snapshot.overallGoal
            totalCostUSD = snapshot.totalCostUSD
            startedAt = snapshot.startedAt
            activeConversationID = snapshot.conversationID

            phases = snapshot.phases.map { p in
                var phase = TaskPhase(index: p.index, name: p.name, description: p.description)
                // BUG FIX: preserve the snapshot's UUID so SwiftUI's
                // `ForEach(runner.phases)` does not re-mount every row after
                // restore — the previous code generated fresh UUIDs and made
                // identity comparisons across a crash boundary impossible.
                phase.id = p.id
                phase.status = PhaseStatus(rawValue: p.status) ?? .pending
                phase.debugAttempts = p.debugAttempts
                phase.reviewErrors = p.reviewErrors
                phase.result = p.result
                return phase
            }
            // BUG FIX: clamp `currentPhaseIndex` into the valid range so a
            // corrupted snapshot with an out-of-range value cannot trap on
            // the `currentPhaseIndex..<phases.count` range construction in
            // `executeRemainingPhases`. A negative index would also trap.
            currentPhaseIndex = max(0, min(snapshot.currentPhaseIndex, phases.count))

            // Set state to paused so the user can choose to resume
            state = .paused
            logProgress(category: .info,
                       message: "Restored from crash snapshot — \(phases.filter { $0.status == .completed }.count)/\(phases.count) phases completed")

            BiscuitsLog.autonomous.info("AutonomousTaskRunner: restored from snapshot, paused for user confirmation")
            return true
        } catch {
            BiscuitsLog.autonomous.error("AutonomousTaskRunner: failed to restore snapshot — \(error.localizedDescription)")
            clearSnapshot()
            return false
        }
    }

    /// Remove the snapshot file after a clean completion or user discard.
    func clearSnapshot() {
        let url = Self.snapshotURL
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Review Result

private struct ReviewResult {
    let passed: Bool
    let summary: String
    let errors: String
}
