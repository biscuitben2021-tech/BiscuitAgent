import Foundation

// MARK: - Execution Plan Data Models
// Matches the plan format from task-planner.md. Steps have dependencies,
// parallel groups, and confirmation gates.

/// The overall execution plan produced by the TaskPlanner.
struct ExecutionPlan: Codable, Identifiable {
    let id: String
    let goal: String
    var steps: [PlanStep]
    let createdAt: Date

    init(goal: String, steps: [PlanStep]) {
        self.id = UUID().uuidString
        self.goal = goal
        self.steps = steps
        self.createdAt = Date()
    }

    /// Whether the plan requires any user confirmation gates.
    var hasConfirmationGates: Bool {
        steps.contains { $0.confirmationGate }
    }

    /// Steps that are ready to execute (all dependencies met).
    func readySteps(completed: Set<String>) -> [PlanStep] {
        steps.filter { step in
            step.status == .pending &&
            step.dependsOn.allSatisfy { completed.contains($0) }
        }
    }

    /// Steps that can run in parallel (same parallel group, all ready).
    func parallelBatch(completed: Set<String>) -> [PlanStep] {
        let ready = readySteps(completed: completed)
        guard let first = ready.first else { return [] }
        if let group = first.parallelGroup {
            return ready.filter { $0.parallelGroup == group }
        }
        return [first]
    }

    /// Whether all steps are completed.
    var isComplete: Bool {
        steps.allSatisfy { $0.status == .completed || $0.status == .skipped }
    }

    /// Whether any step has failed.
    var hasFailed: Bool {
        steps.contains { $0.status == .failed }
    }

    // BUG FIX: Validate plan integrity before execution. Returns nil if valid,
    // otherwise an explanatory error describing the first defect found. Detects:
    //  - Duplicate step IDs (would silently merge in `completed: Set<String>`
    //    and double-fire under `firstIndex(where:)`).
    //  - `dependsOn` pointing at a non-existent step (would silently stall
    //    `parallelBatch` forever).
    //  - Cycles in the dependency graph (same silent-stall failure mode).
    /// Returns nil if the plan is well-formed, otherwise a human-readable
    /// description of the first defect found. Called by the executor before
    /// the loop starts so we fail loud instead of stalling silently.
    func validateGraph() -> String? {
        // Duplicate IDs.
        var seen = Set<String>()
        for step in steps {
            if !seen.insert(step.id).inserted {
                return "Duplicate step id '\(step.id)' — plan IDs must be unique."
            }
        }
        let validIDs = seen
        // Dangling dependencies.
        for step in steps {
            for dep in step.dependsOn where !validIDs.contains(dep) {
                return "Step '\(step.id)' depends on unknown step id '\(dep)'."
            }
        }
        // Cycle detection (iterative DFS with WHITE/GRAY/BLACK coloring).
        var depMap: [String: [String]] = [:]
        for step in steps { depMap[step.id] = step.dependsOn }
        var color: [String: Int] = [:]  // 0=white, 1=gray, 2=black
        for step in steps where color[step.id] != 2 {
            var stack: [(String, Int)] = [(step.id, 0)]
            color[step.id] = 1
            while let (node, idx) = stack.last {
                let deps = depMap[node] ?? []
                if idx < deps.count {
                    stack[stack.count - 1].1 = idx + 1
                    let next = deps[idx]
                    switch color[next] ?? 0 {
                    case 1: return "Cycle in dependency graph involving step '\(next)'."
                    case 0:
                        color[next] = 1
                        stack.append((next, 0))
                    default: break  // 2/black — already fully explored
                    }
                } else {
                    color[node] = 2
                    stack.removeLast()
                }
            }
        }
        return nil
    }
}

/// A single step in an execution plan.
struct PlanStep: Codable, Identifiable {
    let id: String
    let action: String          // Tool/skill name to invoke
    let description: String     // Human-readable description
    let dependsOn: [String]     // IDs of steps that must complete first
    let parallelGroup: String?  // Steps with same group can run concurrently
    let confirmationGate: Bool  // Requires user approval before execution
    let gateMessage: String?    // Message to show for confirmation

    var status: StepStatus
    var result: StepResult?
    var startedAt: Date?
    var completedAt: Date?

    init(
        id: String? = nil,
        action: String,
        description: String,
        dependsOn: [String] = [],
        parallelGroup: String? = nil,
        confirmationGate: Bool = false,
        gateMessage: String? = nil
    ) {
        // If the caller supplies an explicit ID (e.g. `TaskPlanner.parsePlan`
        // passing through the LLM-authored `"step-1"`, `"step-2"`, ...) we
        // keep it verbatim so that `dependsOn: ["step-1"]` can match against
        // the step it actually refers to. Auto-generating a random UUID here
        // when the LLM-authored plan uses positional IDs was the bug that
        // made `readySteps` / `parallelBatch` never advance past the first
        // independent step: the `completed` set held `step-abc12def` but
        // `dependsOn` held `step-1`, so `allSatisfy { completed.contains }`
        // never returned true.
        self.id = id ?? "step-\(UUID().uuidString.prefix(8))"
        self.action = action
        self.description = description
        self.dependsOn = dependsOn
        self.parallelGroup = parallelGroup
        self.confirmationGate = confirmationGate
        self.gateMessage = gateMessage
        self.status = .pending
        self.result = nil
        self.startedAt = nil
        self.completedAt = nil
    }
}

/// Status of a plan step.
enum StepStatus: String, Codable {
    case pending
    case awaitingConfirmation
    case inProgress
    case completed
    case failed
    case skipped
}

/// Result of executing a plan step.
struct StepResult: Codable {
    let success: Bool
    let output: String
    let error: String?
    let durationMs: Double
}

// MARK: - Execution Engine

/// Executes an ExecutionPlan step-by-step, respecting dependencies,
/// parallelism, and confirmation gates.
@MainActor
final class PlanExecutionEngine: ObservableObject {
    @Published private(set) var currentPlan: ExecutionPlan?
    @Published private(set) var isExecuting = false

    private let toolRouter: AssistantToolRouter
    private let permissionMatrix: PermissionMatrix?
    private let eventStore: AgentEventStore?

    /// Set by the caller to handle confirmation gates.
    var onConfirmationNeeded: ((PlanStep) async -> Bool)?

    /// Set by the caller to receive step-level progress updates.
    var onStepCompleted: ((PlanStep, StepResult) -> Void)?

    init(toolRouter: AssistantToolRouter, permissionMatrix: PermissionMatrix? = nil, eventStore: AgentEventStore? = nil) {
        self.toolRouter = toolRouter
        self.permissionMatrix = permissionMatrix
        self.eventStore = eventStore
    }

    /// Execute a plan. Returns the final plan state with all results.
    func execute(_ plan: ExecutionPlan) async -> ExecutionPlan {
        var plan = plan
        // BUG FIX: validate dependency graph BEFORE execution. A plan with a
        // cycle, duplicate ID, or dangling `dependsOn` reference would
        // otherwise silently stall (parallelBatch=[] → loop breaks → caller
        // gets a half-done plan with no error signal).
        if let problem = plan.validateGraph() {
            for i in plan.steps.indices where plan.steps[i].status == .pending {
                plan.steps[i].status = .failed
                plan.steps[i].result = StepResult(
                    success: false,
                    output: "",
                    error: "Plan rejected: \(problem)",
                    durationMs: 0
                )
                plan.steps[i].completedAt = Date()
            }
            currentPlan = plan
            logPlanCompletion(plan)
            return plan
        }
        currentPlan = plan
        isExecuting = true
        defer { isExecuting = false }

        var completed: Set<String> = []

        while !plan.isComplete && !plan.hasFailed {
            let batch = plan.parallelBatch(completed: completed)
            if batch.isEmpty {
                // BUG FIX: any pending step here is blocked by upstream
                // failure / skip cascades; mark them skipped with a clear
                // reason so the caller can see why progress stopped instead
                // of receiving a half-done plan with no signal.
                for i in plan.steps.indices where plan.steps[i].status == .pending {
                    plan.steps[i].status = .skipped
                    plan.steps[i].result = StepResult(
                        success: false,
                        output: "",
                        error: "Skipped — upstream dependency failed or was skipped.",
                        durationMs: 0
                    )
                    plan.steps[i].completedAt = Date()
                }
                break
            }

            // Execute batch (parallel if multiple)
            await withTaskGroup(of: (String, StepResult).self) { group in
                for step in batch {
                    let stepID = step.id
                    group.addTask { [self] in
                        let result = await self.executeStep(step, plan: plan)
                        return (stepID, result)
                    }
                }

                for await (stepID, result) in group {
                    if let idx = plan.steps.firstIndex(where: { $0.id == stepID }) {
                        plan.steps[idx].result = result
                        plan.steps[idx].completedAt = Date()
                        plan.steps[idx].status = result.success ? .completed : .failed
                        // Only mark successfully completed steps as completed
                        // so dependent steps don't run on failed dependencies.
                        if result.success {
                            completed.insert(stepID)
                        }
                        onStepCompleted?(plan.steps[idx], result)
                    }
                }
            }

            currentPlan = plan

            // If any step failed, skip dependent steps (transitively).
            // BUG FIX (HIGH, two issues):
            //   1. Only DIRECT dependents were marked `.skipped` because the
            //      cascade set only contained `.failed` IDs. Step C depending on
            //      B (which was `.skipped`, not `.failed`) was left `.pending`.
            //   2. The while-loop short-circuited on `plan.hasFailed` before
            //      the `batch.isEmpty` fallback could sweep remaining pending
            //      steps. Fix: include both `.failed` and `.skipped` in the
            //      cascade set and iterate until no new dependents are found.
            if plan.hasFailed {
                var blockedIDs = Set(plan.steps.filter { $0.status == .failed || $0.status == .skipped }.map(\.id))
                var changed = true
                while changed {
                    changed = false
                    for i in plan.steps.indices {
                        if plan.steps[i].status == .pending &&
                           !Set(plan.steps[i].dependsOn).isDisjoint(with: blockedIDs) {
                            plan.steps[i].status = .skipped
                            plan.steps[i].result = StepResult(
                                success: false,
                                output: "",
                                error: "Skipped — upstream dependency failed or was skipped.",
                                durationMs: 0
                            )
                            plan.steps[i].completedAt = Date()
                            blockedIDs.insert(plan.steps[i].id)
                            changed = true
                        }
                    }
                }
            }
        }

        currentPlan = plan
        logPlanCompletion(plan)
        return plan
    }

    /// Execute a single step.
    private func executeStep(_ step: PlanStep, plan: ExecutionPlan) async -> StepResult {
        let start = Date()

        // Defense in depth: re-check the matrix at dispatch time even when
        // `step.confirmationGate == false`. The planner may have been built
        // without a matrix (or with a stale one), or the user may have
        // tightened permissions between plan-build and plan-execute. Any
        // `.confirm` / `.restricted` tier MUST trigger the confirmation
        // handler — silent auto-run of mutating tools through the planner
        // path would bypass the per-call approval contract that
        // AssistantToolRouter.execute(_:) enforces on the chat path.
        let matrixTier: PermissionLevel? = permissionMatrix?.permissionLevel(
            for: step.action,
            arguments: [:]
        )

        // Blocked tier — never run, regardless of confirmation gate state.
        if let tier = matrixTier, tier == .blocked {
            return StepResult(
                success: false,
                output: "",
                error: "Action '\(step.action)' is blocked by permission policy",
                durationMs: Date().timeIntervalSince(start) * 1000
            )
        }

        // Confirm/restricted tier — require approval even if the LLM did
        // not flag `confirmation_gate`. Restricted tools that bypassed the
        // plan-build gate (no matrix, weaker model, etc.) get caught here.
        // BUG FIX (HIGH): `.background` tier was not included in the
        // needsConfirmation check, allowing background-tier tools to silently
        // auto-run through the planner without the launch-time approval that
        // `.background` semantics require.
        let needsConfirmation = step.confirmationGate
            || (matrixTier.map { $0 == .confirm || $0 == .background || $0 == .restricted } ?? false)

        if needsConfirmation {
            if let handler = onConfirmationNeeded {
                let approved = await handler(step)
                if !approved {
                    return StepResult(
                        success: false,
                        output: "",
                        error: "User declined confirmation: \(step.gateMessage ?? step.description)",
                        durationMs: Date().timeIntervalSince(start) * 1000
                    )
                }
            } else {
                // No confirmation handler wired but the matrix says
                // confirmation is required — refuse rather than silently
                // auto-running a mutating tool.
                return StepResult(
                    success: false,
                    output: "",
                    error: "Action '\(step.action)' requires confirmation but no handler is wired",
                    durationMs: Date().timeIntervalSince(start) * 1000
                )
            }
        }

        // Build tool call from the step
        let call = ToolCall(name: step.action, arguments: [
            "instruction": .string(step.description)
        ])

        let result = await toolRouter.execute(call)
        let durationMs = Date().timeIntervalSince(start) * 1000

        return StepResult(
            success: !result.isError,
            output: result.content,
            error: result.isError ? result.content : nil,
            durationMs: durationMs
        )
    }

    private func logPlanCompletion(_ plan: ExecutionPlan) {
        let successCount = plan.steps.filter { $0.status == .completed }.count
        let failCount = plan.steps.filter { $0.status == .failed }.count
        let totalDuration = plan.steps.compactMap(\.result?.durationMs).reduce(0, +)

        eventStore?.log(AgentEvent(
            type: .workflowExecution,
            level: .userFacing,
            outputStatus: failCount == 0,
            durationMs: totalDuration,
            metadata: [
                "goal": plan.goal,
                "totalSteps": "\(plan.steps.count)",
                "completed": "\(successCount)",
                "failed": "\(failCount)"
            ]
        ))
    }

    /// Generate a human-readable summary of plan execution.
    func planSummary(_ plan: ExecutionPlan) -> String {
        var summary = "Plan: \(plan.goal)\n"
        for step in plan.steps {
            let icon: String
            switch step.status {
            case .completed: icon = "[done]"
            case .failed: icon = "[FAILED]"
            case .skipped: icon = "[skipped]"
            case .inProgress: icon = "[running]"
            case .awaitingConfirmation: icon = "[awaiting]"
            case .pending: icon = "[pending]"
            }
            summary += "  \(icon) \(step.description)"
            if let error = step.result?.error { summary += " - Error: \(error)" }
            summary += "\n"
        }
        return summary
    }
}
