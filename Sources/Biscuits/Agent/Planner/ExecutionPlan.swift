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
        action: String,
        description: String,
        dependsOn: [String] = [],
        parallelGroup: String? = nil,
        confirmationGate: Bool = false,
        gateMessage: String? = nil
    ) {
        self.id = "step-\(UUID().uuidString.prefix(8))"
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
        currentPlan = plan
        isExecuting = true
        defer { isExecuting = false }

        var completed: Set<String> = []

        while !plan.isComplete && !plan.hasFailed {
            let batch = plan.parallelBatch(completed: completed)
            if batch.isEmpty { break }  // No more steps can proceed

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
                        completed.insert(stepID)
                        onStepCompleted?(plan.steps[idx], result)
                    }
                }
            }

            currentPlan = plan

            // If any step failed, skip dependent steps
            if plan.hasFailed {
                let failedIDs = Set(plan.steps.filter { $0.status == .failed }.map(\.id))
                for i in plan.steps.indices {
                    if plan.steps[i].status == .pending &&
                       !Set(plan.steps[i].dependsOn).isDisjoint(with: failedIDs) {
                        plan.steps[i].status = .skipped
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

        // Handle confirmation gate
        if step.confirmationGate {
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
            }
        }

        // Check permission matrix
        if let matrix = permissionMatrix, matrix.isBlocked(for: step.action) {
            return StepResult(
                success: false,
                output: "",
                error: "Action '\(step.action)' is blocked by permission policy",
                durationMs: Date().timeIntervalSince(start) * 1000
            )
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
