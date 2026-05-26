import Foundation
import Combine

// MARK: - Autonomous Agent Loop
// Orchestrates multi-task execution: decomposes user input into tasks,
// executes them sequentially, self-corrects on errors, and reports progress.

@MainActor
final class AutonomousAgentLoop: ObservableObject {

    // MARK: - Types

    enum LoopState: Equatable {
        case idle
        case planning
        case executing(taskIndex: Int, total: Int)
        case reviewing
        case awaitingContinueApproval(CritiqueResult)
        /// CostGovernor preflight tripped a `.pause` decision while the autonomous
        /// loop was running. Surfaced to the chat banner so the user can hit
        /// "Resume anyway?" or stop the run; the loop parks on a continuation
        /// until one of `approveBudgetOverride`/`rejectBudgetOverride` fires.
        case awaitingBudgetApproval(scope: String, current: Double, limit: Double)
        case completed
        case failed(String)
        case paused
    }

    struct AgentTask: Identifiable, Equatable {
        let id: UUID
        var description: String
        var status: TaskStatus
        var result: String?
        var errorCount: Int
        var attempts: Int
        var critiqueIterations: Int
        var lastCritique: CritiqueResult?

        enum TaskStatus: String { case pending, inProgress, completed, failed, skipped }

        init(description: String) {
            self.id = UUID()
            self.description = description
            self.status = .pending
            self.result = nil
            self.errorCount = 0
            self.attempts = 0
            self.critiqueIterations = 0
            self.lastCritique = nil
        }

        /// Reconstruct an AgentTask with a specific id (used by the resume
        /// path so persisted task identity round-trips through the snapshot).
        static func rebuild(id: UUID, description: String, status: TaskStatus,
                            result: String?, errorCount: Int, attempts: Int) -> AgentTask {
            AgentTask(id: id, description: description, status: status,
                      result: result, errorCount: errorCount, attempts: attempts)
        }

        private init(id: UUID, description: String, status: TaskStatus,
                     result: String?, errorCount: Int, attempts: Int) {
            self.id = id
            self.description = description
            self.status = status
            self.result = result
            self.errorCount = errorCount
            self.attempts = attempts
            self.critiqueIterations = 0
            self.lastCritique = nil
        }
    }

    // MARK: - Published State

    @Published private(set) var state: LoopState = .idle
    @Published private(set) var tasks: [AgentTask] = []
    @Published private(set) var currentTaskIndex: Int = 0

    // MARK: - Dependencies

    private let assistantService: AssistantService
    private let settingsStore: BiscuitsSettingsStore
    private let critiqueService: SelfCritiqueService
    var taskPlanner: TaskPlanner?
    /// Pre-completion verification. When set, the loop will not let a task
    /// transition to `.completed` until the agent has produced at least one
    /// `Verification` with `overallPass == true` (under `.enforce` strictness)
    /// or until the reminder budget is exhausted (under `.warn`). Wired by
    /// `AppCoordinator`. Optional so unit tests can run without one.
    var verificationGate: VerificationGate?
    /// Optional reference to the cost governor so the loop can call
    /// `acknowledgeOverride(...)` after the user resumes past a budget pause.
    /// Wired by `AppCoordinator`. Optional so unit tests can run without one.
    weak var costGovernor: CostGovernor?
    /// Posts native macOS notifications for individual task completions during
    /// long autonomous runs. Wired by `AppCoordinator`. Optional so unit tests
    /// don't have to stand up the manager.
    weak var notificationManager: LongRunningNotificationManager?
    /// Crash-safe state store. Wired by `AppCoordinator`. Optional so unit tests
    /// can drive the loop without touching the filesystem.
    var persistence: AutonomousStatePersistence?
    /// Optional self-test harness. When wired, the loop runs `runBaseline()`
    /// once per session for any user message that looks like it'll touch code,
    /// and `runDiff()` after every executed task. New failures vs the baseline
    /// trigger a self-correction prompt and treat the task as failed so the
    /// retry loop kicks in. Optional so unit tests don't have to stand it up.
    weak var testHarness: TestHarness?
    /// Manus-style live plan file. When wired, every loop transition mirrors
    /// into `plan.md` so the LLM's system-prompt re-read sees the same state
    /// the loop is acting on, and the user can manually edit the file mid-run
    /// to redirect the agent on its next decision. The loop is the producer
    /// for subtask state; the LLM consumes via `plan_read` and can append
    /// decisions/notes via `plan_log_decision` / `plan_update_subtask`.
    var planFileManager: PlanFileManager?
    /// Hierarchical goal tree. Mirrors `tasks` 1:1 at the top level (root →
    /// N children) and additionally allows the LLM to push deeper sub-goals
    /// at runtime via the `goal_*` tools. The same instance is shared with
    /// `GoalStackProvider`, so model-driven and loop-driven mutations all
    /// hit one source of truth. Driven additively — `tasks` is still the
    /// authoritative sequential queue; the goal stack is overlaid for tree
    /// views and automatic backtrack on error-budget exhaustion.
    let goalStack: GoalStack
    /// Append-only ledger of one-line lessons captured whenever a backtrack
    /// fires (either model-driven via `goal_backtrack` or loop-driven from
    /// auto-backtrack). Best-effort writes — losing a single lesson must
    /// never derail the loop. Wired by `AppCoordinator` post-init.
    weak var backtrackLessonsStore: BacktrackLessonsStore?
    /// Phase 2 (Agent Auto): event store hook for task-control audit events.
    /// Wired by `AppCoordinator`. Optional so unit tests can run without one.
    /// Named distinctly from any other store the loop exposes so the
    /// extension in `AgentAutoTaskControls.swift` can reach it without
    /// shadowing.
    weak var agentAutoEventStore: AgentEventStore?

    /// Phase 2 (Agent Auto): append a fresh `AgentTask` to the queue from
    /// the rerun control. Returns the new task. Lives on the loop because
    /// `tasks` has a private setter — extensions can't mutate it.
    func appendRerunTask(description: String) -> AgentTask {
        let task = AgentTask(description: description)
        tasks.append(task)
        return task
    }

    // Budget constraints
    private let maxErrorsPerTask = 3
    let maxTotalErrors = 10

    // MARK: - Persistence-tracking state
    // The fields below shadow the parameters of the live run so we can rebuild
    // a complete `AutonomousLoopSnapshot` from any state-transition site without
    // threading them through every helper.

    /// The user's literal first message that kicked off this run. Persisted so
    /// the resume flow can show it in the banner and replay it for context.
    private(set) var originalUserRequest: String = ""
    /// Free-text steers the user typed mid-run (e.g. "actually focus on X").
    /// Persisted alongside the plan so a force-quit doesn't lose them.
    private(set) var userRedirections: [String] = []
    /// Cached copy of the planner-derived overall goal. Used by `executeTask`
    /// for the per-task prompt and persisted in the snapshot.
    private var overallGoal: String = ""
    /// The conversation this run belongs to. Captured at start so the resume
    /// flow knows which transcript to load back into the LLM.
    private var conversationID: UUID?
    /// Display title pulled from the conversation when the run started. Stored
    /// here so we can persist it without keeping a reference to the conversation.
    private var conversationTitle: String = ""
    /// Running tally of errors observed across all tasks. Compared against
    /// `maxTotalErrors` and persisted so resume enforces the same budget.
    private var totalErrorsUsed: Int = 0
    /// Wallclock when this run was first started. Frozen across resume so the
    /// banner timestamp doesn't drift.
    private var runStartedAt: Date = Date()

    // Self-critique state
    @Published private(set) var pendingCritique: CritiqueResult? = nil
    @Published private(set) var finalCritique: CritiqueResult? = nil
    private var continueDecisionContinuation: CheckedContinuation<ContinueDecision, Never>?
    private var overallCritiqueIterations: Int = 0

    // Budget pause state. The chat banner reads `pendingBudgetPause` to render
    // the "Resume anyway?" prompt; the continuation is parked while the user
    // decides and resolved by `approveBudgetOverride`/`rejectBudgetOverride`.
    @Published private(set) var pendingBudgetPause: (scope: String, current: Double, limit: Double)? = nil
    private var budgetDecisionContinuation: CheckedContinuation<ContinueDecision, Never>?
    private var cancellationRequested: Bool = false

    init(assistantService: AssistantService,
         settingsStore: BiscuitsSettingsStore,
         critiqueService: SelfCritiqueService,
         goalStack: GoalStack) {
        self.assistantService = assistantService
        self.settingsStore = settingsStore
        self.critiqueService = critiqueService
        self.goalStack = goalStack
    }

    // MARK: - Entry Points

    /// Analyze user input: if multi-step, decompose and run autonomously.
    /// Returns true if autonomous mode was activated, false if single-step.
    @discardableResult
    func startFromUserInput(text: String, conversation: inout Conversation) async -> Bool {
        // Try to decompose via TaskPlanner
        if let planner = taskPlanner, let plan = await planner.planIfNeeded(message: text) {
            let goals = plan.steps.map(\.description)
            if goals.count > 1 {
                // Persist the structured execution plan so a crash-and-resume
                // can read the dependency graph and parallel groups, not just
                // the flat task list.
                persistence?.savePlan(plan)
                await start(goals: goals, overallGoal: plan.goal, originalRequest: text, conversation: &conversation)
                return true
            }
        }

        // Check for explicit multi-step markers in the text
        let goals = parseExplicitTasks(text)
        if goals.count > 1 {
            await start(goals: goals, overallGoal: text, originalRequest: text, conversation: &conversation)
            return true
        }

        return false // Single-step, caller should use normal send()
    }

    /// Run a list of goals autonomously.
    /// - Parameter originalRequest: the literal user message that triggered the
    ///   run. Persisted so a crash-and-resume can re-prime the LLM with full
    ///   context (independent of the planner-rewritten `overallGoal`).
    func start(goals: [String], overallGoal: String, originalRequest: String? = nil, conversation: inout Conversation) async {
        cancellationRequested = false
        tasks = goals.map { AgentTask(description: $0) }
        currentTaskIndex = 0
        // Capture the run identity used by the persistence layer. These shadow
        // fields stay populated for the lifetime of the run so any state
        // transition can write a complete snapshot without re-plumbing args.
        self.overallGoal = overallGoal
        self.originalUserRequest = originalRequest ?? overallGoal
        self.userRedirections = []
        self.conversationID = conversation.id
        self.conversationTitle = conversation.title
        self.totalErrorsUsed = 0
        self.runStartedAt = Date()

        // Phase 2 (Agent Auto): open a task scope on the router so caps +
        // counters persist across the per-subtask `assistantService.send`
        // boundaries (each send opens its own begin/endTurnAutonomy
        // cycle, which would otherwise zero the counters). The scope is
        // closed on every exit path below.
        let resolvedAutonomy = AutonomyResolver.resolve(
            conversation: conversation,
            project: nil,
            settings: settingsStore.settings
        )
        if resolvedAutonomy == .agentAuto {
            assistantService.toolRouter.beginAgentAutoTask(project: nil)
        }
        defer {
            if resolvedAutonomy == .agentAuto {
                assistantService.toolRouter.endAgentAutoTask()
            }
        }

        // Self-test harness gate. If the run looks like it's going to touch
        // code, run the baseline once before any task executes so the system
        // prompt can include "X pass / Y fail — don't regress" on every turn.
        // For new-feature requests, also nudge the model to write a failing
        // test first so the verification gate has something to hold against.
        await primeTestHarnessIfNeeded(originalRequest: originalRequest ?? overallGoal,
                                       overallGoal: overallGoal,
                                       conversation: &conversation)

        // Bootstrap the Manus-style plan file. The LLM will see this on every
        // turn via the system-prompt re-read injection, and the user can
        // manually edit it mid-run to redirect the agent.
        await planFileManager?.start(goal: overallGoal, subtaskLabels: goals)
        // Bootstrap the hierarchical goal tree to mirror the flat task list.
        // Tasks and goal-stack children are aligned 1:1 by index — the i-th
        // task corresponds to the i-th child of root. We do NOT key the loop
        // by goal id; the existing tasks[i] flow stays the source of truth
        // for sequential execution. The goal stack is overlaid for tree
        // views, LLM tool calls, and auto-backtrack on error-budget
        // exhaustion.
        goalStack.bootstrap(rootDescription: overallGoal, childDescriptions: goals)

        state = .executing(taskIndex: 0, total: tasks.count)
        persistSnapshot()

        for i in tasks.indices {
            guard state != .paused else { break }
            // CRITICAL: `try?` was swallowing CancellationError, so outer-task
            // cancellation (window close, app teardown, chat-level abort) was
            // ignored and the loop kept iterating. Honor cancellation by
            // breaking out of the loop instead.
            if Task.isCancelled || cancellationRequested { break }

            currentTaskIndex = i
            tasks[i].status = .inProgress
            state = .executing(taskIndex: i, total: tasks.count)
            persistence?.updatePlanStep(atIndex: i, status: .inProgress)
            await planFileManager?.updateSubtask(id: i + 1, status: .inProgress)
            if let gid = goalIDForTaskIndex(i) {
                goalStack.markStatus(id: gid, .inProgress)
                goalStack.setCursor(gid)
            }
            persistSnapshot()

            let success = await executeTask(index: i, overallGoal: overallGoal, conversation: &conversation)

            // If the user cancelled mid-task, skip success/failure bookkeeping
            // entirely — cancel() already marked tasks as .skipped and set
            // state = .idle. Writing .failed here would overwrite that.
            if Task.isCancelled || cancellationRequested || state == .idle { break }

            if success {
                tasks[i].status = .completed
                persistence?.updatePlanStep(atIndex: i, status: .completed)
                await planFileManager?.updateSubtask(id: i + 1, status: .completed, note: tasks[i].result)
                if let gid = goalIDForTaskIndex(i) {
                    goalStack.markStatus(id: gid, .completed)
                    if let r = tasks[i].result { goalStack.setResult(id: gid, r) }
                }
            } else {
                tasks[i].status = .failed
                totalErrorsUsed += tasks[i].errorCount
                persistence?.updatePlanStep(atIndex: i, status: .failed)
                await planFileManager?.updateSubtask(
                    id: i + 1,
                    status: .failed,
                    note: "Failed after \(tasks[i].attempts) attempt(s), \(tasks[i].errorCount) error(s)"
                )
                if let gid = goalIDForTaskIndex(i) {
                    goalStack.markStatus(id: gid, .failed)
                }

                if totalErrorsUsed >= maxTotalErrors {
                    state = .paused
                    // Add a system message explaining the pause
                    conversation.append(AssistantMessage(
                        role: .system,
                        text: "Autonomous execution paused: too many errors (\(totalErrorsUsed)). Review and resume or cancel."
                    ))
                    persistSnapshot()
                    break
                }
            }
            persistSnapshot()
        }

        // If the user cancelled, don't enter review/failure branches —
        // cancel() already set state = .idle and cleared the snapshot.
        guard !Task.isCancelled && !cancellationRequested else { return }

        // Review step if we completed all tasks
        if tasks.allSatisfy({ $0.status == .completed || $0.status == .skipped }) {
            state = .reviewing
            persistSnapshot()
            await runReviewStep(overallGoal: overallGoal, conversation: &conversation)
            state = .completed
            // Reaching .completed is a clean exit — drop the snapshot so the
            // banner doesn't reappear next launch.
            clearPersistedSnapshot()
            persistence?.clearPlan()
            await planFileManager?.clear()
        } else if state != .paused {
            let failedTasks = tasks.filter { $0.status == .failed }.map(\.description)
            state = .failed("Failed tasks: \(failedTasks.joined(separator: ", "))")
            // Persistent failure (vs. .paused which is a recoverable stop) —
            // also clear so we don't endlessly re-offer a doomed plan.
            clearPersistedSnapshot()
            persistence?.clearPlan()
            await planFileManager?.clear()
        }
    }

    /// Records a free-text instruction the user typed mid-run. The chat view-model
    /// calls this whenever a message is sent while autonomous mode is active so a
    /// force-quit doesn't lose the steer.
    func recordUserRedirection(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        userRedirections.append(trimmed)
        persistSnapshot()
    }

    /// Pause execution after the current task completes.
    func pause() {
        state = .paused
        persistSnapshot()
    }

    /// Resume from paused state.
    func resume(conversation: inout Conversation) async {
        guard state == .paused else { return }
        cancellationRequested = false

        let remaining = tasks.enumerated().filter { $0.element.status == .pending }
        guard !remaining.isEmpty else {
            // Only mark .completed if no tasks failed — otherwise an
            // all-failed run gets the success state.
            let anyFailed = tasks.contains { $0.status == .failed }
            if anyFailed {
                let failedTasks = tasks.filter { $0.status == .failed }.map(\.description)
                state = .failed("Failed tasks: \(failedTasks.joined(separator: ", "))")
            } else {
                state = .completed
            }
            clearPersistedSnapshot()
            return
        }

        // Phase 2 (Agent Auto): re-open the task scope on resume so caps
        // + counters keep accumulating across the resumed subtasks. The
        // policy snapshot is rebuilt fresh — any settings edit while the
        // task was paused now applies to the rest of the run.
        let resolvedAutonomy = AutonomyResolver.resolve(
            conversation: conversation,
            project: nil,
            settings: settingsStore.settings
        )
        if resolvedAutonomy == .agentAuto {
            assistantService.toolRouter.beginAgentAutoTask(project: nil)
        }
        defer {
            if resolvedAutonomy == .agentAuto {
                assistantService.toolRouter.endAgentAutoTask()
            }
        }

        let startIdx = remaining.first?.offset ?? 0
        currentTaskIndex = startIdx
        persistSnapshot()

        // Continue executing remaining tasks. Use the cached overallGoal so
        // the per-task prompt matches what the original run would have built —
        // joining `goals.joined(separator: "; ")` was lossy and discarded any
        // planner-derived overall goal.
        let goal = overallGoal.isEmpty
            ? remaining.map(\.element.description).joined(separator: "; ")
            : overallGoal

        for i in startIdx..<tasks.count where tasks[i].status == .pending {
            guard state != .paused else { break }
            if Task.isCancelled || cancellationRequested { break }

            currentTaskIndex = i
            tasks[i].status = .inProgress
            state = .executing(taskIndex: i, total: tasks.count)
            persistence?.updatePlanStep(atIndex: i, status: .inProgress)
            await planFileManager?.updateSubtask(id: i + 1, status: .inProgress)
            if let gid = goalIDForTaskIndex(i) {
                goalStack.markStatus(id: gid, .inProgress)
                goalStack.setCursor(gid)
            }
            persistSnapshot()

            let success = await executeTask(index: i, overallGoal: goal, conversation: &conversation)

            // If cancelled mid-task, skip bookkeeping — cancel() already
            // marked tasks as .skipped.
            if Task.isCancelled || cancellationRequested || state == .idle { break }

            if success {
                tasks[i].status = .completed
                persistence?.updatePlanStep(atIndex: i, status: .completed)
                await planFileManager?.updateSubtask(id: i + 1, status: .completed, note: tasks[i].result)
                if let gid = goalIDForTaskIndex(i) {
                    goalStack.markStatus(id: gid, .completed)
                    if let r = tasks[i].result { goalStack.setResult(id: gid, r) }
                }
            } else {
                tasks[i].status = .failed
                totalErrorsUsed += tasks[i].errorCount
                persistence?.updatePlanStep(atIndex: i, status: .failed)
                await planFileManager?.updateSubtask(
                    id: i + 1,
                    status: .failed,
                    note: "Failed after \(tasks[i].attempts) attempt(s)"
                )
                if let gid = goalIDForTaskIndex(i) {
                    goalStack.markStatus(id: gid, .failed)
                }

                if totalErrorsUsed >= maxTotalErrors {
                    state = .paused
                    conversation.append(AssistantMessage(
                        role: .system,
                        text: "Autonomous execution paused: too many errors (\(totalErrorsUsed)). Review and resume or cancel."
                    ))
                    persistSnapshot()
                    break
                }
            }
            persistSnapshot()
        }

        guard !Task.isCancelled && !cancellationRequested else { return }

        if tasks.allSatisfy({ $0.status == .completed || $0.status == .skipped }) {
            state = .reviewing
            persistSnapshot()
            await runReviewStep(overallGoal: goal, conversation: &conversation)
            state = .completed
            clearPersistedSnapshot()
            persistence?.clearPlan()
            await planFileManager?.clear()
        } else if state != .paused {
            let failedTasks = tasks.filter { $0.status == .failed }.map(\.description)
            state = .failed("Failed tasks: \(failedTasks.joined(separator: ", "))")
            clearPersistedSnapshot()
            persistence?.clearPlan()
            await planFileManager?.clear()
        }
    }

    /// Resume from an on-disk snapshot. Used by `ChatViewModel` when the user
    /// clicks the resume banner shown after relaunch. Reconstructs every
    /// persistence-tracking field from the snapshot, replays the original user
    /// request and any redirections back into the LLM as a primer system
    /// message, then drops back into the normal execution loop at
    /// `currentIndex`. The conversation is mutated in place exactly like a
    /// fresh `start(...)` so the caller can save it after.
    func resume(from snapshot: AutonomousLoopSnapshot, conversation: inout Conversation) async {
        cancellationRequested = false
        // Rehydrate the in-memory state from disk. Use `rebuild` so the
        // persisted task UUIDs round-trip — TaskProgressView keys rows by id
        // and we don't want resume to look like a fresh plan.
        self.tasks = snapshot.tasks.map { persisted in
            AgentTask.rebuild(
                id: persisted.id,
                description: persisted.description,
                status: AgentTask.TaskStatus(rawValue: persisted.status) ?? .pending,
                result: persisted.result,
                errorCount: persisted.errorCount,
                attempts: persisted.attempts
            )
        }
        self.currentTaskIndex = snapshot.currentIndex
        self.overallGoal = snapshot.overallGoal
        self.originalUserRequest = snapshot.originalRequest
        self.userRedirections = snapshot.redirections
        self.conversationID = snapshot.conversationID
        self.conversationTitle = snapshot.conversationTitle
        self.totalErrorsUsed = snapshot.totalErrorsUsed
        self.runStartedAt = snapshot.createdAt

        // Refine the resume index using the persisted execution plan when
        // available. The plan carries per-step status that is updated
        // atomically on every transition, so it may be more accurate than
        // the snapshot's `currentIndex` if the crash happened between a
        // plan-step write and the next snapshot write.
        var effectiveResumeIndex = snapshot.currentIndex
        if let plan = persistence?.loadPlan() {
            if let planResumeIdx = plan.steps.firstIndex(where: {
                $0.status != .completed && $0.status != .skipped
            }) {
                effectiveResumeIndex = planResumeIdx
                // Reconcile: if the plan says a task completed but the
                // snapshot says pending/inProgress (stale), trust the plan.
                for (idx, step) in plan.steps.enumerated() where idx < tasks.count {
                    if step.status == .completed && tasks[idx].status != .completed {
                        tasks[idx].status = .completed
                    } else if step.status == .failed && tasks[idx].status != .failed {
                        tasks[idx].status = .failed
                    }
                }
            }
            self.currentTaskIndex = effectiveResumeIndex
        }

        // Compose a single primer message that re-states the goal, the
        // original request, any midway redirections, and a status table of
        // every task. The system role keeps it out of the visible bubble
        // stream while still being included in the LLM history.
        let primer = buildResumePrimer(snapshot: snapshot)
        conversation.append(AssistantMessage(role: .system, text: primer))

        // Inject a plan-aware resume pointer so the LLM knows exactly
        // which step it is picking up from.
        if let plan = persistence?.loadPlan(),
           effectiveResumeIndex < plan.steps.count {
            let step = plan.steps[effectiveResumeIndex]
            let planResumeMsg = "[Plan Recovery] Resuming from step \(effectiveResumeIndex + 1) of \(plan.steps.count): \(step.description)"
            conversation.append(AssistantMessage(role: .system, text: planResumeMsg))
        }

        state = .executing(taskIndex: effectiveResumeIndex, total: tasks.count)
        persistSnapshot()

        // Re-hydrate the plan file too. The on-disk plan.md is the source of
        // truth across crashes — if it exists we keep it, otherwise we
        // bootstrap a fresh one from the snapshot tasks so the LLM has
        // something to re-read on every turn.
        if let pm = planFileManager {
            await pm.loadFromDisk()
            if !pm.hasActivePlan {
                await pm.start(goal: overallGoal, subtaskLabels: tasks.map(\.description))
                // Replay any non-pending statuses so the file matches what we
                // already know about completed/failed work from the snapshot.
                for (idx, t) in tasks.enumerated() where t.status != .pending {
                    let mapped: PlanFileManager.SubtaskStatus
                    switch t.status {
                    case .pending: mapped = .pending
                    case .inProgress: mapped = .inProgress
                    case .completed: mapped = .completed
                    case .failed: mapped = .failed
                    case .skipped: mapped = .skipped
                    }
                    await pm.updateSubtask(id: idx + 1, status: mapped, note: t.result)
                }
            }
        }

        // Re-hydrate the goal stack. New snapshots carry the persisted tree
        // verbatim; legacy snapshots without `rootGoal` get a freshly
        // bootstrapped flat tree synthesised from the snapshot tasks so the
        // tree view doesn't render empty after resume.
        if let persistedTree = snapshot.rootGoal {
            goalStack.restore(from: persistedTree, cursorID: snapshot.cursorGoalID ?? persistedTree.id)
        } else {
            goalStack.bootstrap(rootDescription: overallGoal,
                                childDescriptions: tasks.map(\.description))
            for (idx, t) in tasks.enumerated() where t.status != .pending {
                guard let gid = goalIDForTaskIndex(idx) else { continue }
                let mapped: GoalStack.Goal.Status
                switch t.status {
                case .pending: mapped = .pending
                case .inProgress: mapped = .inProgress
                case .completed: mapped = .completed
                case .failed: mapped = .failed
                case .skipped: mapped = .abandoned
                }
                goalStack.markStatus(id: gid, mapped)
                if let r = t.result { goalStack.setResult(id: gid, r) }
            }
            if let gid = goalIDForTaskIndex(snapshot.currentIndex) {
                goalStack.setCursor(gid)
            }
        }

        // Phase 2 (Agent Auto): re-open the task scope on snapshot resume.
        // The policy snapshot is fresh from settings — any change made
        // since the crash now applies to the rest of the run.
        let resolvedAutonomy = AutonomyResolver.resolve(
            conversation: conversation,
            project: nil,
            settings: settingsStore.settings
        )
        if resolvedAutonomy == .agentAuto {
            assistantService.toolRouter.beginAgentAutoTask(project: nil)
        }
        defer {
            if resolvedAutonomy == .agentAuto {
                assistantService.toolRouter.endAgentAutoTask()
            }
        }

        // Re-execute any task that was in flight (.inProgress at crash time)
        // plus everything still .pending. Completed/failed/skipped tasks are
        // left untouched. Uses the plan-refined `effectiveResumeIndex` so
        // we don't re-run steps the plan already knows completed.
        for i in effectiveResumeIndex..<tasks.count {
            guard tasks[i].status == .pending || tasks[i].status == .inProgress else { continue }
            guard state != .paused else { break }
            // CRITICAL: `try?` was swallowing CancellationError, so outer-task
            // cancellation (window close, app teardown, chat-level abort) was
            // ignored and the loop kept iterating. Honor cancellation by
            // breaking out of the loop instead.
            if Task.isCancelled || cancellationRequested { break }

            currentTaskIndex = i
            tasks[i].status = .inProgress
            state = .executing(taskIndex: i, total: tasks.count)
            persistence?.updatePlanStep(atIndex: i, status: .inProgress)
            await planFileManager?.updateSubtask(id: i + 1, status: .inProgress)
            if let gid = goalIDForTaskIndex(i) {
                goalStack.markStatus(id: gid, .inProgress)
                goalStack.setCursor(gid)
            }
            persistSnapshot()

            let success = await executeTask(index: i, overallGoal: overallGoal, conversation: &conversation)
            if Task.isCancelled || cancellationRequested || state == .idle { break }
            if success {
                tasks[i].status = .completed
                persistence?.updatePlanStep(atIndex: i, status: .completed)
                await planFileManager?.updateSubtask(id: i + 1, status: .completed, note: tasks[i].result)
                if let gid = goalIDForTaskIndex(i) {
                    goalStack.markStatus(id: gid, .completed)
                    if let r = tasks[i].result { goalStack.setResult(id: gid, r) }
                }
            } else {
                tasks[i].status = .failed
                totalErrorsUsed += tasks[i].errorCount
                persistence?.updatePlanStep(atIndex: i, status: .failed)
                await planFileManager?.updateSubtask(
                    id: i + 1,
                    status: .failed,
                    note: "Failed after \(tasks[i].attempts) attempt(s)"
                )
                if let gid = goalIDForTaskIndex(i) {
                    goalStack.markStatus(id: gid, .failed)
                }
                if totalErrorsUsed >= maxTotalErrors {
                    state = .paused
                    conversation.append(AssistantMessage(
                        role: .system,
                        text: "Autonomous execution paused: too many errors (\(totalErrorsUsed)). Review and resume or cancel."
                    ))
                    persistSnapshot()
                    break
                }
            }
            persistSnapshot()
        }

        guard !Task.isCancelled && !cancellationRequested else { return }

        if tasks.allSatisfy({ $0.status == .completed || $0.status == .skipped }) {
            state = .reviewing
            persistSnapshot()
            await runReviewStep(overallGoal: overallGoal, conversation: &conversation)
            state = .completed
            clearPersistedSnapshot()
            persistence?.clearPlan()
            await planFileManager?.clear()
        } else if state != .paused {
            let failedTasks = tasks.filter { $0.status == .failed }.map(\.description)
            state = .failed("Failed tasks: \(failedTasks.joined(separator: ", "))")
            clearPersistedSnapshot()
            persistence?.clearPlan()
            await planFileManager?.clear()
        }
    }

    /// Cancel all remaining tasks.
    func cancel() {
        cancellationRequested = true
        // Phase 2 (Agent Auto): cancel-while-task-scope-open is a hard
        // stop — close the scope so the next chat turn doesn't inherit
        // stale counters. Idempotent on the router so this is safe even
        // when no scope was open.
        assistantService.toolRouter.endAgentAutoTask()
        // Resolve any parked self-critique decision so the awaiting task unblocks
        if let cont = continueDecisionContinuation {
            continueDecisionContinuation = nil
            cont.resume(returning: .stop)
        }
        pendingCritique = nil
        // Same for any parked budget-pause continuation — without this a cancel
        // while the budget banner is on screen would leak the continuation.
        if let cont = budgetDecisionContinuation {
            budgetDecisionContinuation = nil
            cont.resume(returning: .stop)
        }
        pendingBudgetPause = nil
        for i in tasks.indices where tasks[i].status == .pending || tasks[i].status == .inProgress {
            tasks[i].status = .skipped
            if let gid = goalIDForTaskIndex(i) {
                goalStack.markStatus(id: gid, .abandoned)
            }
        }
        // Walk the rest of the tree (any LLM-pushed sub-goals deeper than the
        // top-level mirror) and abandon anything that hadn't already terminated.
        if let rootID = goalStack.rootID {
            for goal in goalStack.subtree(of: rootID) {
                if goal.status == .pending || goal.status == .inProgress {
                    goalStack.markStatus(id: goal.id, .abandoned)
                }
            }
        }
        state = .idle
        assistantService.cancel()
        // Cancel is a hard stop initiated by the user — wipe persistence so
        // the banner doesn't reappear on next launch.
        clearPersistedSnapshot()
        persistence?.clearPlan()
        // Drop the live plan file too — the user has bailed on this run, the
        // next message should start with a clean slate.
        if let pm = planFileManager {
            Task { await pm.clear() }
        }
    }

    // MARK: - Persistence

    /// Build the snapshot struct from the current in-memory loop state.
    /// Returns nil if there's nothing meaningful to persist (e.g. the loop has
    /// never been started, so it has no conversation id).
    private func currentSnapshot() -> AutonomousLoopSnapshot? {
        guard let convID = conversationID else { return nil }
        return AutonomousLoopSnapshot(
            id: convID,
            conversationID: convID,
            conversationTitle: conversationTitle,
            originalRequest: originalUserRequest,
            overallGoal: overallGoal,
            redirections: userRedirections,
            tasks: tasks.map { task in
                AutonomousLoopSnapshot.PersistedTask(
                    id: task.id,
                    description: task.description,
                    status: task.status.rawValue,
                    result: task.result,
                    errorCount: task.errorCount,
                    attempts: task.attempts
                )
            },
            currentIndex: currentTaskIndex,
            totalErrorsUsed: totalErrorsUsed,
            createdAt: runStartedAt,
            updatedAt: Date(),
            rootGoal: goalStack.snapshotPersistedTree(),
            cursorGoalID: goalStack.cursorID
        )
    }

    /// Persist the current loop state. Called from every state transition.
    /// No-op when persistence isn't wired (tests) or when the loop hasn't been
    /// started yet.
    private func persistSnapshot() {
        guard let snapshot = currentSnapshot() else { return }
        persistence?.save(snapshot)
    }

    /// Drop the persisted snapshot. Called on `.completed`, `.failed`, and on
    /// user-initiated `cancel()` / discard.
    private func clearPersistedSnapshot() {
        persistence?.clear()
    }

    /// Compose the system-role primer message injected into the conversation
    /// when resuming from disk. Gives the LLM a single block re-stating the
    /// goal, the original request, any midway redirections, and the per-task
    /// status table — without depending on whatever (potentially partial)
    /// transcript already exists in the conversation.
    private func buildResumePrimer(snapshot: AutonomousLoopSnapshot) -> String {
        var lines: [String] = []
        lines.append("[Autonomous Mode — Resumed]")
        lines.append("This run was interrupted and is now being resumed.")
        lines.append("")
        lines.append("Original request: \(snapshot.originalRequest)")
        lines.append("Overall goal: \(snapshot.overallGoal)")
        if !snapshot.redirections.isEmpty {
            lines.append("")
            lines.append("Mid-run user redirections:")
            for r in snapshot.redirections {
                lines.append("- \(r)")
            }
        }
        lines.append("")
        lines.append("Plan status:")
        for (idx, task) in snapshot.tasks.enumerated() {
            let marker: String
            switch task.status {
            case "completed": marker = "[done]"
            case "failed": marker = "[failed]"
            case "skipped": marker = "[skipped]"
            case "inProgress": marker = "[in-progress]"
            default: marker = "[pending]"
            }
            lines.append("\(idx + 1). \(marker) \(task.description)")
        }
        lines.append("")
        lines.append("Picking up at task \(snapshot.currentIndex + 1). Continue executing the remaining tasks.")
        return lines.joined(separator: "\n")
    }

    // MARK: - Task Execution

    private func executeTask(index: Int, overallGoal: String, conversation: inout Conversation) async -> Bool {
        let task = tasks[index]

        // Open a token-budget task scope that spans the entire subtask — not
        // just the first send() — so the per-task counter accumulates across
        // the initial attempt plus any retry / correction prompts. We classify
        // against the overall goal joined with the subtask description so the
        // keyword heuristic gets a meaningful signal even when the subtask
        // label is terse. The defer guarantees endTask runs even on early
        // returns or thrown errors. No-op when the budget isn't wired (tests).
        if let budget = assistantService.taskTokenBudget {
            let complexity = TaskTokenBudget.classify(
                message: "\(overallGoal) \(task.description)",
                autonomousMode: true
            )
            budget.beginTask(complexity: complexity)
        }
        defer { assistantService.taskTokenBudget?.endTask() }

        // Per-task notification watchdog. Threshold is deliberately longer than
        // the per-turn one because each autonomous task can legitimately take
        // a while; the outer chat-level notification covers the user-facing case.
        let notifID = "autoloop-\(task.id.uuidString)"
        let settings = settingsStore.settings
        if settings.longRunningNotificationsEnabled {
            notificationManager?.begin(
                taskID: notifID,
                title: "Biscuits task: \(task.description.prefix(40))",
                threshold: max(45, settings.longRunningNotificationThreshold * 2)
            )
        }
        defer { notificationManager?.complete(taskID: notifID) }

        // Build context-aware prompt
        let completedSummary = tasks.prefix(index)
            .filter { $0.status == .completed }
            .map { "- \($0.description): Done" }
            .joined(separator: "\n")

        let prompt: String
        if tasks.count > 1 {
            prompt = """
            [Autonomous Mode — Task \(index + 1) of \(tasks.count)]
            Overall goal: \(overallGoal)
            \(completedSummary.isEmpty ? "" : "\nCompleted so far:\n\(completedSummary)\n")
            Current task: \(task.description)

            Execute this task now. Use tools as needed. Be thorough.
            """
        } else {
            prompt = task.description
        }

        // Attempt the task with retries
        for attempt in 0..<maxErrorsPerTask {
            tasks[index].attempts = attempt + 1

            do {
                try await sendWithBudgetGate(prompt, conversation: &conversation)

                // Find the last assistant message. We use last(where:) rather than
                // .last because AssistantService appends a .system warning when the
                // tool loop hits maxLoopsPerSend — in that case .last is .system, not
                // .assistant, and the old guard `lastMsg.role == .assistant` would
                // silently skip finalization on every attempt, producing a dead loop
                // of maxErrorsPerTask × maxLoopsPerSend tool calls with no final reply.
                if let lastMsg = conversation.messages.last(where: { $0.role == .assistant }) {
                    // Scope the error scan to messages after the last assistant message
                    // so we cover all tool results from the final iteration, not just
                    // the nearest suffix(5) which can miss errors when the model called
                    // many tools in one turn.
                    let lastAssistantIdx = conversation.messages.lastIndex(where: { $0.role == .assistant }) ?? 0
                    let hasToolErrors = conversation.messages[lastAssistantIdx...].contains { msg in
                        msg.role == .tool && (msg.toolResult?.isError == true)
                    }

                    if !hasToolErrors {
                        // Self-test harness verification gate. Runs the test
                        // suite + diffs against baseline whenever the harness
                        // is wired AND a baseline exists. New failures count
                        // as a task failure with a self-correction prompt so
                        // the retry loop kicks in instead of letting the
                        // model claim done over a regression.
                        if let regressionPrompt = await checkTestRegressions(taskDescription: task.description) {
                            tasks[index].errorCount += 1
                            if attempt < maxErrorsPerTask - 1 {
                                conversation.append(AssistantMessage(role: .system, text: regressionPrompt))
                                continue
                            }
                            return false
                        }
                        tasks[index].result = String(lastMsg.text.prefix(200))
                        return await finalizeTaskCompletion(taskIndex: index, overallGoal: overallGoal, conversation: &conversation)
                    }

                    // Tool errors detected — retry with correction prompt
                    tasks[index].errorCount += 1
                    if attempt < maxErrorsPerTask - 1 {
                        let correctionPrompt = """
                        The previous attempt had tool errors. Please fix the approach and try again.
                        Task: \(task.description)
                        """
                        try await sendWithBudgetGate(correctionPrompt, conversation: &conversation)

                        // Check again after correction — same wide window as the initial
                        // check so a multi-tool correction attempt isn't missed.
                        let corrLastIdx = conversation.messages.lastIndex(where: { $0.role == .assistant }) ?? 0
                        let stillHasErrors = conversation.messages[corrLastIdx...].contains { msg in
                            msg.role == .tool && (msg.toolResult?.isError == true)
                        }
                        if !stillHasErrors {
                            if let regressionPrompt = await checkTestRegressions(taskDescription: task.description) {
                                tasks[index].errorCount += 1
                                if attempt < maxErrorsPerTask - 1 {
                                    conversation.append(AssistantMessage(role: .system, text: regressionPrompt))
                                    continue
                                }
                                return false
                            }
                            if let correctedMsg = conversation.messages.last(where: { $0.role == .assistant }) {
                                tasks[index].result = String(correctedMsg.text.prefix(200))
                            }
                            return await finalizeTaskCompletion(taskIndex: index, overallGoal: overallGoal, conversation: &conversation)
                        }
                    }
                }
            } catch is CancellationError {
                return false
            } catch {
                tasks[index].errorCount += 1
                if attempt < maxErrorsPerTask - 1 {
                    // Add error context for retry
                    conversation.append(AssistantMessage(
                        role: .system,
                        text: "Task attempt \(attempt + 1) failed: \(error.localizedDescription). Retrying..."
                    ))
                }
            }
        }

        // In-process auto-backtrack. The flat task progression still moves on
        // to the next task as today; the goal-stack walk here is parallel
        // record-keeping. If any ancestor in the tree still has a pending
        // sibling we can pivot to, mark this subtree abandoned and append a
        // one-line lesson so the model sees the dead end on its next turn
        // (via goal_status) and future runs are primed against the same
        // mistake (via the future system-prompt injection in prompt 17).
        if let leafID = goalIDForTaskIndex(index) {
            goalStack.recordError(goalID: leafID)
            if let ancestor = goalStack.nearestSiblingBearingAncestor(of: leafID) {
                let goalLabel = goalStack.goal(id: leafID)?.description ?? "<unknown>"
                let reason = "Goal '\(goalLabel)' failed after \(maxErrorsPerTask) attempts; abandoning to try a different approach."
                _ = goalStack.backtrack(to: ancestor.id, reason: reason)
                backtrackLessonsStore?.appendLesson(category: "auto_backtrack", body: reason)
                conversation.append(AssistantMessage(role: .system, text: "[Auto-backtrack] \(reason)"))
                persistSnapshot()
            }
        }

        return false
    }

    /// Resolve the i-th flat task to its mirrored child id under the goal
    /// tree's root. Returns nil before the goal stack has been bootstrapped
    /// (e.g. unit tests that drive the loop directly without an
    /// AppCoordinator) so callers can `if let gid = ...` and skip the mirror
    /// without crashing.
    private func goalIDForTaskIndex(_ i: Int) -> UUID? {
        guard let rootID = goalStack.rootID,
              let root = goalStack.goal(id: rootID),
              i >= 0, i < root.childIDs.count else { return nil }
        return root.childIDs[i]
    }

    // MARK: - Self-Test Harness Helpers

    /// Lightweight keyword heuristic for "is this run going to touch code?"
    /// Used to gate the test baseline so we don't run a 30s `swift test` for
    /// "what's the weather in Tokyo?". False negatives are recoverable —
    /// `checkTestRegressions` will lazily seed the baseline the first time it
    /// runs anyway, so this is purely an optimisation.
    private static let codeIntentKeywords: [String] = [
        "code", "function", "class", "method", "test", "fix", "bug", "refactor",
        "implement", "add", "create", "build", "compile", "lint", "type",
        "swift", "python", "javascript", "typescript", "rust", "go ", "java",
        "module", "package", "library", "import", "export", "feature"
    ]
    /// Sub-keywords that imply "this is a NEW feature, not just a bug fix".
    /// Used to flip on the test-first verification gate so the agent has to
    /// write a failing test before implementing.
    private static let newFeatureKeywords: [String] = [
        "add a", "add an", "add the", "implement", "build a", "build an",
        "create a", "create an", "create the", "new function", "new feature",
        "support for", "introduce"
    ]

    /// Decide whether the run looks code-flavoured. Lowercased substring match
    /// against `codeIntentKeywords`.
    private func messageMentionsCode(_ text: String) -> Bool {
        let lower = text.lowercased()
        return Self.codeIntentKeywords.contains(where: { lower.contains($0) })
    }

    private func messageRequestsNewFeature(_ text: String) -> Bool {
        let lower = text.lowercased()
        return Self.newFeatureKeywords.contains(where: { lower.contains($0) })
    }

    /// Run the test baseline once per session and (for new-feature requests)
    /// inject the test-first verification primer. Both gated by harness
    /// availability AND the keyword heuristic so non-code runs don't pay the
    /// detection / suite-run cost.
    private func primeTestHarnessIfNeeded(originalRequest: String,
                                          overallGoal: String,
                                          conversation: inout Conversation) async {
        guard let harness = testHarness else { return }
        let combined = originalRequest + " " + overallGoal
        guard messageMentionsCode(combined) else { return }

        if !harness.sessionBaselineAttempted {
            _ = await harness.runBaseline()
        }
        // Skip the verification primer when there's no test suite — pestering
        // the model about "write a failing test first" is annoying when the
        // workspace literally can't run tests.
        if harness.noTestSuiteDetected { return }

        if messageRequestsNewFeature(combined), let baseline = harness.baseline {
            let primer = """
            [Test-First Verification Gate]
            This request introduces a new feature. The test harness recorded a baseline of \
            \(baseline.passed) pass / \(baseline.failed) fail before any code changes.
            Workflow: (1) write a failing test that exercises the new behaviour, \
            (2) confirm the test fails, (3) implement until the new test passes, \
            (4) confirm zero net new failures vs the baseline. Do not claim done until \
            all four steps are complete.
            """
            conversation.append(AssistantMessage(role: .system, text: primer))
        }
    }

    /// Run a diff against the test baseline. Returns a self-correction prompt
    /// to inject as a system message when new failures appeared, otherwise
    /// nil. No-op when the harness isn't wired or no baseline exists yet.
    private func checkTestRegressions(taskDescription: String) async -> String? {
        guard let harness = testHarness, harness.baseline != nil else { return nil }
        guard let diff = await harness.runDiff() else { return nil }
        guard diff.netNewFailures > 0 else { return nil }
        // Pull the trailing chunk of failing output so the model has something
        // concrete to debug instead of just "tests broke".
        let snippet = String(diff.current.rawOutput.suffix(600))
        return """
        [Test Harness — Regression Detected]
        \(diff.summary)
        Baseline: \(diff.baseline.passed) pass / \(diff.baseline.failed) fail
        Current : \(diff.current.passed) pass / \(diff.current.failed) fail
        Task    : \(taskDescription)

        Recent test output (truncated):
        \(snippet)

        Fix the regression before continuing. Re-run the harness after your fix.
        """
    }

    // MARK: - Review Step

    private func runReviewStep(overallGoal: String, conversation: inout Conversation) async {
        let summary = tasks.map { task -> String in
            let status = task.status == .completed ? "Done" : "Failed"
            return "- \(task.description): \(status)\(task.result.map { " — \($0)" } ?? "")"
        }.joined(separator: "\n")

        let reviewPrompt = """
        [Autonomous Mode — Review]
        All tasks have been attempted. Here's a summary:

        Goal: \(overallGoal)

        \(summary)

        Please provide a brief summary of what was accomplished and any issues encountered.
        """

        do {
            try await sendWithBudgetGate(reviewPrompt, conversation: &conversation)
        } catch is CancellationError {
            return
        } catch {
            BiscuitsLog.assistant.warning("Review step send failed: \(error.localizedDescription)")
        }

        // Final-pass self-critique on the overall outcome
        await runFinalCritiqueLoop(overallGoal: overallGoal, conversation: &conversation)
    }

    // MARK: - Self-Critique

    /// Runs after a task's normal execution succeeds. Uses the configured self-critique
    /// mode to either pass through (.off), silently iterate (.autoContinue), or pause and
    /// surface a "Continue refining?" decision to the UI (.askToContinue).
    /// Returns true once the task is considered complete.
    private func runCritiqueLoop(taskIndex: Int, overallGoal: String, conversation: inout Conversation) async -> Bool {
        let mode = settingsStore.settings.selfCritiqueMode
        guard mode != .off else { return true }
        // Privacy gate (spec #18): incognito skips self-critique entirely so no
        // extra LLM calls happen and no critique events get recorded.
        if conversation.privacy == .incognito || PrivacyRegistry.shared.isIncognito(conversation.id) {
            return true
        }

        let maxIters = settingsStore.settings.maxCritiqueIterations
        let threshold = settingsStore.settings.critiquePassThreshold
        let taskDescription = tasks[taskIndex].description

        while tasks[taskIndex].critiqueIterations < maxIters {
            // Cancellation should NOT be treated as success — otherwise the
            // caller marks the task `.completed` when the user actually cancelled.
            if Task.isCancelled { return false }
            guard let assistantOutput = conversation.messages.last(where: { $0.role == .assistant })?.text,
                  !assistantOutput.isEmpty else { return true }

            let result: CritiqueResult
            do {
                result = try await critiqueService.critique(
                    kind: .autonomousTask,
                    userGoal: taskDescription,
                    assistantOutput: assistantOutput,
                    recentContext: nil
                )
            } catch is CritiqueError {
                return true   // fail-open
            } catch {
                return true   // fail-open
            }

            tasks[taskIndex].lastCritique = result
            logCritique(result, iteration: tasks[taskIndex].critiqueIterations)
            let effectivelyPassed = result.passed || result.score >= threshold
            if effectivelyPassed { return true }

            switch mode {
            case .off:
                return true

            case .autoContinue:
                tasks[taskIndex].critiqueIterations += 1
                let refinement = critiqueService.buildRefinementPrompt(from: result, originalGoal: taskDescription)
                do {
                    try await sendWithBudgetGate(refinement, conversation: &conversation)
                } catch is CancellationError {
                    return false
                } catch {
                    return true
                }

            case .askToContinue:
                pendingCritique = result
                state = .awaitingContinueApproval(result)
                let decision = await waitForContinueDecision()
                pendingCritique = nil
                // Restore executing state for the active task
                state = .executing(taskIndex: taskIndex, total: tasks.count)
                switch decision {
                case .stop:
                    return true
                case .refine:
                    tasks[taskIndex].critiqueIterations += 1
                    let refinement = critiqueService.buildRefinementPrompt(from: result, originalGoal: taskDescription)
                    do {
                        try await sendWithBudgetGate(refinement, conversation: &conversation)
                    } catch is CancellationError {
                        return false
                    } catch {
                        return true
                    }
                }
            }
        }
        // Hit iteration cap — accept what we have.
        return true
    }

    // MARK: - Verification Gate

    /// Wraps `runCritiqueLoop` and `runVerificationGate`. The two callsites in
    /// `executeTask` go through this helper so the gate runs after critique on
    /// every successful task path. Returns true iff the task is allowed to be
    /// marked `.completed`.
    private func finalizeTaskCompletion(taskIndex: Int, overallGoal: String, conversation: inout Conversation) async -> Bool {
        let critiqueOK = await runCritiqueLoop(taskIndex: taskIndex, overallGoal: overallGoal, conversation: &conversation)
        guard critiqueOK else { return false }
        return await runVerificationGate(taskIndex: taskIndex, overallGoal: overallGoal, conversation: &conversation)
    }

    /// Pre-completion verification gate. Reads `verificationStrictness` from
    /// settings and either:
    ///   • `.off` — pass through immediately.
    ///   • `.warn` — open a session, give the agent up to N reminders to call
    ///     `verify_completion`. Failures are logged but don't block completion.
    ///   • `.enforce` — same loop, but failure to produce a passing Verification
    ///     within the reminder budget marks the task failed.
    /// The gate is privacy-aware: incognito conversations skip the gate
    /// entirely so no extra LLM calls or audit events are produced.
    private func runVerificationGate(taskIndex: Int, overallGoal: String, conversation: inout Conversation) async -> Bool {
        let strictness = settingsStore.settings.verificationStrictness
        guard strictness != .off, let gate = verificationGate else {
            // Phase 2: even when the chat-turn verification gate is `.off`,
            // a Level-3 task must still pass the tightened final gate
            // before transitioning to `.completed`. Run it now (no session
            // → final gate flags `.missingVerifyCall` and we surface that
            // to the user instead of silently completing).
            return await runAgentAutoFinalGateIfNeeded(
                taskIndex: taskIndex,
                conversation: &conversation
            )
        }
        if conversation.privacy == .incognito || PrivacyRegistry.shared.isIncognito(conversation.id) {
            return true
        }

        let task = tasks[taskIndex]
        gate.beginSession(
            scope: .autonomousTask(taskID: task.id, taskDescription: task.description),
            conversationID: conversationID
        )
        // Defer is preserved at function exit; the L3 final gate is invoked
        // inline before each `return` so the session is still active when
        // it scans the gate state.

        let maxReminders = max(0, settingsStore.settings.maxVerificationReminders)
        // Reminder budget controls how many times we *re-prompt* the agent;
        // the first iteration of the loop checks whether the agent already
        // called verify_completion during normal execution.
        var remindersUsed = 0
        while true {
            if Task.isCancelled {
                gate.endSession()
                // Cancellation is NOT success — returning true would mark the
                // task `.completed` when the user explicitly cancelled.
                return false
            }

            // Already passed during normal execution — accept.
            if let last = gate.activeSession?.lastResult, last.overallPass {
                let l3OK = await runAgentAutoFinalGateIfNeeded(
                    taskIndex: taskIndex,
                    conversation: &conversation
                )
                gate.endSession()
                return l3OK
            }

            // Out of reminders. Decide based on strictness.
            if remindersUsed >= maxReminders {
                let attemptCount = gate.activeSession?.attemptCount ?? 0
                logVerificationGiveUp(taskIndex: taskIndex, strictness: strictness, attemptCount: attemptCount)
                switch strictness {
                case .off:
                    gate.endSession()
                    return true   // unreachable, guarded above
                case .warn:
                    conversation.append(AssistantMessage(
                        role: .system,
                        text: "[Verification Gate] Warning: task '\(task.description)' completed without a passing verify_completion (\(attemptCount) attempt(s))."
                    ))
                    let l3OK = await runAgentAutoFinalGateIfNeeded(
                        taskIndex: taskIndex,
                        conversation: &conversation
                    )
                    gate.endSession()
                    return l3OK
                case .enforce:
                    conversation.append(AssistantMessage(
                        role: .system,
                        text: "[Verification Gate] Task '\(task.description)' marked failed: verify_completion did not return overallPass=true after \(maxReminders) reminder(s)."
                    ))
                    // L3 gate also runs in enforce mode so the audit log
                    // captures the L3 misses alongside the verify-gate
                    // failure. Return value is unused (we already failed).
                    _ = await runAgentAutoFinalGateIfNeeded(
                        taskIndex: taskIndex,
                        conversation: &conversation
                    )
                    gate.endSession()
                    return false
                }
            }

            // Inject the appropriate reminder/feedback prompt and re-send.
            let prompt: String
            if let last = gate.activeSession?.lastResult, !last.overallPass {
                prompt = VerificationGate.buildFailurePrompt(last)
            } else {
                prompt = VerificationGate.buildMissingVerificationPrompt()
            }
            remindersUsed += 1
            do {
                try await sendWithBudgetGate(prompt, conversation: &conversation)
            } catch is CancellationError {
                gate.endSession()
                return false
            } catch {
                // Any other send failure: in warn mode let the task complete,
                // in enforce mode treat as gate failure.
                logVerificationGiveUp(taskIndex: taskIndex, strictness: strictness, attemptCount: gate.activeSession?.attemptCount ?? 0)
                gate.endSession()
                return strictness != .enforce
            }
        }
    }

    /// Phase 2: Level-3 tightened final gate. Runs only when effective
    /// autonomy was `.agentAuto` for this turn. The verifier's session is
    /// expected to still be active when this fires so the gate can scan
    /// `lastResult.artifactsExist`. Returns true when the task is allowed
    /// to transition to `.completed`; false flags any miss as a system
    /// message and demands user action.
    ///
    /// If the gate misses, we surface the misses, mark the task failed,
    /// and return false. The autonomous loop's existing failure handling
    /// keeps the run paused / visible until the user decides.
    private func runAgentAutoFinalGateIfNeeded(taskIndex: Int,
                                               conversation: inout Conversation) async -> Bool {
        // Only L3 gets the tightened gate. Check `agentAutoTaskScopeOpen`
        // instead of `currentTurnAutonomyLevel` — the per-turn level is
        // reset to `.defaultLevel` by `endTurnAutonomy` in
        // AssistantService.send's defer, so by the time this gate runs
        // the level has already been cleared. The task scope, on the
        // other hand, stays open for the duration of the autonomous run.
        guard assistantService.toolRouter.agentAutoTaskScopeOpen
            else { return true }
        guard let gate = verificationGate else { return true }
        // Code-task heuristic: piggyback off the same keyword scan we use
        // to prime the test harness. Avoids a separate classifier.
        let codeHeuristic = messageMentionsCode(
            tasks[taskIndex].description + " " + originalUserRequest
        )
        let result = await gate.runAgentAutoFinalGate(
            eventStore: assistantService.eventStore,
            bridge: gate.linuxBridge,
            sessionStartedAt: runStartedAt,
            codeTaskHeuristic: codeHeuristic
        )
        if result.passed { return true }
        let body = result.misses.map { "  • \($0.description)" }.joined(separator: "\n")
        conversation.append(AssistantMessage(
            role: .system,
            text: """
            [Agent Auto Final Gate] Task '\(tasks[taskIndex].description)' cannot complete.
            \(body)
            Resolve each item above and re-run, or cancel the task.
            """
        ))
        assistantService.eventStore?.log(AgentEvent(
            type: .critique,
            level: .userFacing,
            toolName: "agent_auto_final_gate",
            outputStatus: false,
            errorCode: "AGENT_AUTO_GATE_FAILED",
            metadata: [
                "task_index": String(taskIndex),
                "misses": result.misses.map(\.description).joined(separator: " | "),
            ],
            conversationID: conversationID?.uuidString
        ))
        return false
    }

    /// Records a single audit event when the gate stops trying. Separate from
    /// `VerificationGate.logVerification` so the loop can log the *give-up*
    /// transition without depending on whether a Verification was ever produced.
    private func logVerificationGiveUp(taskIndex: Int, strictness: VerificationStrictness, attemptCount: Int) {
        assistantService.eventStore?.log(AgentEvent(
            type: .critique,
            level: .userFacing,
            toolName: "verify_completion",
            outputStatus: false,
            errorCode: "VERIFICATION_GAVE_UP",
            metadata: [
                "task_index": String(taskIndex),
                "task_description": tasks[taskIndex].description,
                "strictness": strictness.rawValue,
                "attempts": String(attemptCount)
            ],
            conversationID: conversationID?.uuidString
        ))
    }

    /// Final-pass critique that runs after all tasks have been attempted and
    /// `runReviewStep` has produced its summary. Uses the same UI plumbing as
    /// per-task critique but stores its score in `finalCritique` so the UI can
    /// surface it separately if desired.
    private func runFinalCritiqueLoop(overallGoal: String, conversation: inout Conversation) async {
        let mode = settingsStore.settings.selfCritiqueMode
        guard mode != .off else { return }
        // Privacy gate (spec #18): incognito skips the final critique pass too.
        if conversation.privacy == .incognito || PrivacyRegistry.shared.isIncognito(conversation.id) {
            return
        }

        let maxIters = settingsStore.settings.maxCritiqueIterations
        let threshold = settingsStore.settings.critiquePassThreshold
        overallCritiqueIterations = 0

        while overallCritiqueIterations < maxIters {
            if Task.isCancelled { return }
            guard let assistantOutput = conversation.messages.last(where: { $0.role == .assistant })?.text,
                  !assistantOutput.isEmpty else { return }

            let result: CritiqueResult
            do {
                result = try await critiqueService.critique(
                    kind: .autonomousReview,
                    userGoal: overallGoal,
                    assistantOutput: assistantOutput,
                    recentContext: nil
                )
            } catch {
                return
            }

            finalCritique = result
            logCritique(result, iteration: overallCritiqueIterations)
            let effectivelyPassed = result.passed || result.score >= threshold
            if effectivelyPassed { return }

            switch mode {
            case .off:
                return

            case .autoContinue:
                overallCritiqueIterations += 1
                let refinement = critiqueService.buildRefinementPrompt(from: result, originalGoal: overallGoal)
                do {
                    try await sendWithBudgetGate(refinement, conversation: &conversation)
                } catch {
                    return
                }

            case .askToContinue:
                pendingCritique = result
                state = .awaitingContinueApproval(result)
                let decision = await waitForContinueDecision()
                pendingCritique = nil
                state = .reviewing
                switch decision {
                case .stop:
                    return
                case .refine:
                    overallCritiqueIterations += 1
                    let refinement = critiqueService.buildRefinementPrompt(from: result, originalGoal: overallGoal)
                    do {
                        try await sendWithBudgetGate(refinement, conversation: &conversation)
                    } catch {
                        return
                    }
                }
            }
        }
    }

    // MARK: - Event Logging

    private func logCritique(_ result: CritiqueResult, iteration: Int) {
        assistantService.eventStore?.log(AgentEvent(
            type: .critique,
            level: .userFacing,
            outputStatus: result.passed,
            metadata: [
                "kind": result.kind.rawValue,
                "score": String(format: "%.1f", result.score),
                "passed": result.passed ? "true" : "false",
                "reason": result.reason,
                "iteration": String(iteration)
            ]
        ))
    }

    // MARK: - Continue Decision Plumbing

    private func waitForContinueDecision() async -> ContinueDecision {
        await withCheckedContinuation { (cont: CheckedContinuation<ContinueDecision, Never>) in
            self.continueDecisionContinuation = cont
        }
    }

    func approveContinueRefinement() {
        guard let cont = continueDecisionContinuation else { return }
        continueDecisionContinuation = nil
        cont.resume(returning: .refine)
    }

    func rejectContinueRefinement() {
        guard let cont = continueDecisionContinuation else { return }
        continueDecisionContinuation = nil
        cont.resume(returning: .stop)
    }

    // MARK: - Budget Pause Plumbing

    /// Park the loop on a continuation while the user decides whether to
    /// "Resume anyway?" past a CostGovernor pause. Resolved by
    /// `approveBudgetOverride`/`rejectBudgetOverride`.
    private func waitForBudgetDecision() async -> ContinueDecision {
        await withCheckedContinuation { (cont: CheckedContinuation<ContinueDecision, Never>) in
            self.budgetDecisionContinuation = cont
        }
    }

    /// User clicked "Resume anyway?" on the budget banner. Records the override
    /// against the active conversation so subsequent preflight checks degrade to
    /// `.warn`, then unparks the loop so it can retry the failed send.
    func approveBudgetOverride() {
        if let cid = conversationID {
            let scope = pendingBudgetPause?.scope ?? "this conversation"
            costGovernor?.acknowledgeOverride(conversationID: cid, scope: scope)
        }
        guard let cont = budgetDecisionContinuation else { return }
        budgetDecisionContinuation = nil
        cont.resume(returning: .refine)
    }

    /// User clicked "Stop" on the budget banner. Unparks the loop with a stop
    /// decision so the in-flight `executeTask` unwinds and the loop transitions
    /// to `.paused`.
    func rejectBudgetOverride() {
        guard let cont = budgetDecisionContinuation else { return }
        budgetDecisionContinuation = nil
        cont.resume(returning: .stop)
    }

    /// Wraps `assistantService.send` with the budget-pause/resume flow. If the
    /// underlying call throws `AssistantServiceError.budgetPaused`, the loop
    /// transitions to `.awaitingBudgetApproval`, parks on the budget continuation,
    /// and on resume calls `costGovernor.acknowledgeOverride` and retries. On
    /// reject the loop is moved into `.paused` and a `CancellationError` is
    /// thrown so the caller can unwind exactly like a normal cancel.
    private func sendWithBudgetGate(_ prompt: String, conversation: inout Conversation) async throws {
        var isRetry = false
        while true {
            if Task.isCancelled || cancellationRequested { throw CancellationError() }
            do {
                // On a budget-pause retry, remove the duplicate user message
                // that the prior `send` appended before throwing .budgetPaused.
                // Without this, every pause+approve cycle adds another copy of
                // the prompt to the conversation.
                if isRetry,
                   let lastUser = conversation.messages.last(where: { $0.role == .user }),
                   lastUser.text == prompt {
                    conversation.messages.removeAll { $0.id == lastUser.id }
                }
                try await assistantService.send(userText: prompt, conversation: &conversation)
                return
            } catch let err as AssistantServiceError {
                if case .budgetPaused(let scope, let current, let limit) = err {
                    let priorState = state
                    pendingBudgetPause = (scope, current, limit)
                    state = .awaitingBudgetApproval(scope: scope, current: current, limit: limit)
                    persistSnapshot()

                    // Surface a system message so the conversation transcript records
                    // the reason for the pause even after the banner is dismissed.
                    conversation.append(AssistantMessage(
                        role: .system,
                        text: String(format: "Budget cap hit on %@: $%.4f of $%.4f. Awaiting user decision…",
                                     scope, current, limit)
                    ))

                    let decision = await waitForBudgetDecision()
                    pendingBudgetPause = nil
                    // Check cancellation before overwriting state — cancel()
                    // may have already set state = .idle and cleared the snapshot.
                    if Task.isCancelled || cancellationRequested { throw CancellationError() }
                    state = priorState
                    persistSnapshot()

                    switch decision {
                    case .refine:
                        // acknowledgeOverride was already called by approveBudgetOverride().
                        isRetry = true
                        continue
                    case .stop:
                        state = .paused
                        persistSnapshot()
                        throw CancellationError()
                    }
                }
                throw err
            }
        }
    }

    // MARK: - Task Parsing

    /// Parse explicit task lists from user input (numbered lists, semicolons, "then" chains).
    private func parseExplicitTasks(_ text: String) -> [String] {
        // Check for numbered list (1. ... 2. ... 3. ...)
        let numberedPattern = #"(?:^|\n)\s*\d+[.)]\s*(.+)"#
        if let regex = try? NSRegularExpression(pattern: numberedPattern, options: []) {
            let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            if matches.count > 1 {
                return matches.compactMap { match -> String? in
                    guard let range = Range(match.range(at: 1), in: text) else { return nil }
                    return String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        // Check for semicolon-separated tasks
        let semiParts = text.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if semiParts.count > 1 { return semiParts }

        // Check for "then" chains: "do X, then Y, then Z"
        let thenParts = text.components(separatedBy: ", then ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if thenParts.count > 1 { return thenParts }

        return [text]
    }
}
