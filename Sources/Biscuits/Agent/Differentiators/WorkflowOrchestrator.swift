import Foundation
import GRDB

// MARK: - Workflow Orchestrator
// Executes cross-app workflows with dependency ordering, parallel batches,
// data transformation between steps, conditional branching, and self-healing.

final class WorkflowOrchestrator {
    private let database: AgentDatabase
    private let toolRouter: AssistantToolRouter
    private let healingExecutor: SelfHealingExecutor?
    private let eventStore: AgentEventStore?

    init(database: AgentDatabase, toolRouter: AssistantToolRouter,
         healingExecutor: SelfHealingExecutor? = nil, eventStore: AgentEventStore? = nil) {
        self.database = database
        self.toolRouter = toolRouter
        self.healingExecutor = healingExecutor
        self.eventStore = eventStore
    }

    // MARK: - Workflow CRUD

    func saveWorkflow(_ workflow: WorkflowDefinition) throws {
        try database.dbPool.write { db in try workflow.save(db) }
    }

    func loadAll() throws -> [WorkflowDefinition] {
        try database.dbPool.read { db in try WorkflowDefinition.fetchAll(db) }
    }

    func loadWorkflow(id: String) throws -> WorkflowDefinition? {
        try database.dbPool.read { db in try WorkflowDefinition.fetchOne(db, key: id) }
    }

    func deleteWorkflow(id: String) throws {
        try database.dbPool.write { db in _ = try WorkflowDefinition.deleteOne(db, key: id) }
    }

    func setEnabled(_ enabled: Bool, id: String) throws {
        try database.dbPool.write { db in
            try db.execute(sql: "UPDATE workflows SET enabled = ?, updatedAt = ? WHERE id = ?",
                          arguments: [enabled, Date(), id])
        }
    }

    // MARK: - Execution

    /// Execute a workflow definition. Returns the execution record.
    func execute(_ workflow: WorkflowDefinition) async -> WorkflowExecution {
        let steps = workflow.steps
        var execution = WorkflowExecution(workflowID: workflow.id)
        var completed: Set<String> = []
        var stepOutputs: [String: String] = [:]  // stepID -> output (for transforms)

        while true {
            let ready = readySteps(steps: steps, completed: completed)
            if ready.isEmpty { break }

            // Group by parallel group
            let batch = parallelBatch(ready)

            // Execute batch
            await withTaskGroup(of: (String, WorkflowStepResult).self) { group in
                for step in batch {
                    let stepID = step.id
                    group.addTask { [self] in
                        let result = await self.executeStep(step, stepOutputs: stepOutputs)
                        return (stepID, result)
                    }
                }

                for await (stepID, result) in group {
                    execution.stepResults[stepID] = result
                    if result.success {
                        completed.insert(stepID)
                        stepOutputs[stepID] = result.output
                    } else {
                        // Check error policy
                        if let step = steps.first(where: { $0.id == stepID }) {
                            switch step.errorPolicy {
                            case .fail:
                                execution.status = .failed
                            case .skip:
                                completed.insert(stepID)
                            case .heal:
                                completed.insert(stepID)  // Self-healing already attempted in executeStep
                            }
                        }
                    }
                }
            }

            if execution.status == .failed { break }
        }

        // Determine final status
        if execution.status != .failed {
            let totalSteps = steps.count
            let completedSteps = completed.count
            if completedSteps == totalSteps {
                execution.status = .completed
            } else {
                execution.status = .partiallyCompleted
            }
        }

        execution.completedAt = Date()
        logWorkflowExecution(workflow: workflow, execution: execution)
        return execution
    }

    // MARK: - Step Execution

    private func executeStep(_ step: WorkflowStep, stepOutputs: [String: String]) async -> WorkflowStepResult {
        let start = Date()

        // Check conditional
        if let condition = step.conditional {
            if !evaluateCondition(condition, stepOutputs: stepOutputs) && condition.skipIfFalse {
                return WorkflowStepResult(stepID: step.id, success: true, output: "[skipped: condition not met]", error: nil,
                                         durationMs: Date().timeIntervalSince(start) * 1000)
            }
        }

        // Apply transform to resolve parameters from previous step outputs
        var resolvedParams: [String: ToolValue] = [:]
        for (key, value) in step.parameters {
            resolvedParams[key] = .string(resolveTransform(value, stepOutputs: stepOutputs))
        }

        // Add the step description as instruction
        resolvedParams["instruction"] = .string(step.description)

        let call = ToolCall(name: step.toolName, arguments: resolvedParams)

        // Execute with optional self-healing
        let result: ToolResultPayload
        if step.errorPolicy == .heal, let healer = healingExecutor {
            result = await healer.executeWithHealing(call, using: toolRouter)
        } else {
            result = await toolRouter.execute(call)
        }

        return WorkflowStepResult(
            stepID: step.id,
            success: !result.isError,
            output: result.content,
            error: result.isError ? result.content : nil,
            durationMs: Date().timeIntervalSince(start) * 1000
        )
    }

    // MARK: - Dependency Resolution

    private func readySteps(steps: [WorkflowStep], completed: Set<String>) -> [WorkflowStep] {
        steps.filter { step in
            !completed.contains(step.id) &&
            step.dependsOn.allSatisfy { completed.contains($0) }
        }
    }

    private func parallelBatch(_ ready: [WorkflowStep]) -> [WorkflowStep] {
        guard let first = ready.first else { return [] }
        if let group = first.parallelGroup {
            return ready.filter { $0.parallelGroup == group }
        }
        return [first]
    }

    // MARK: - Data Transformation

    /// Resolve {{stepID.field}} or {{stepID.field|directive}} references in a parameter value.
    private func resolveTransform(_ value: String, stepOutputs: [String: String]) -> String {
        var resolved = value
        // Match {{stepID.field}} or {{stepID.field|directive}} patterns
        let pattern = try? NSRegularExpression(pattern: "\\{\\{([^}]+)\\}\\}")
        let nsValue = value as NSString
        let matches = pattern?.matches(in: value, range: NSRange(location: 0, length: nsValue.length)) ?? []

        for match in matches.reversed() {
            let fullRange = match.range
            let refRange = match.range(at: 1)
            let ref = nsValue.substring(with: refRange)

            // Check for pipe-delimited format directive: "stepID.field|directive"
            let pipeParts = ref.split(separator: "|", maxSplits: 1).map(String.init)
            let fieldRef = pipeParts[0]
            let directive = pipeParts.count > 1 ? pipeParts[1] : nil

            // Parse "stepID.field" or just "stepID"
            let parts = fieldRef.split(separator: ".", maxSplits: 1).map(String.init)
            let stepID = parts[0]

            if let output = stepOutputs[stepID] {
                var replacement: String
                if parts.count > 1 {
                    replacement = extractField(from: output, field: parts[1]) ?? output
                } else {
                    replacement = output
                }

                // Apply format directive
                if let directive = directive {
                    replacement = applyDirective(directive, to: replacement)
                }

                resolved = (resolved as NSString).replacingCharacters(in: fullRange, with: replacement)
            }
        }

        return resolved
    }

    /// Apply a format directive to a value.
    private func applyDirective(_ directive: String, to value: String) -> String {
        switch directive.lowercased() {
        case "toplaintext":
            // Strip HTML tags
            return value.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        case "uppercase":
            return value.uppercased()
        case "lowercase":
            return value.lowercased()
        case "trim":
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        case "jsonencode":
            // Escape for JSON string embedding
            return value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
        default:
            return value
        }
    }

    /// Nested dot-path field extraction from JSON string, supporting array index access.
    private func extractField(from json: String, field: String) -> String? {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) else { return nil }

        // Split field path by "." and navigate
        let segments = field.split(separator: ".").map(String.init)
        var current: Any = root

        for segment in segments {
            // Check for array index: "items[0]"
            if let bracketStart = segment.firstIndex(of: "["),
               let bracketEnd = segment.firstIndex(of: "]") {
                let key = String(segment[segment.startIndex..<bracketStart])
                let indexStr = String(segment[segment.index(after: bracketStart)..<bracketEnd])
                guard let index = Int(indexStr) else { return nil }

                // Navigate to key first (if non-empty)
                if !key.isEmpty {
                    guard let dict = current as? [String: Any], let next = dict[key] else { return nil }
                    current = next
                }

                // Then access array index
                guard let arr = current as? [Any], index >= 0 && index < arr.count else { return nil }
                current = arr[index]
            } else {
                // Regular key access
                guard let dict = current as? [String: Any], let next = dict[segment] else { return nil }
                current = next
            }
        }

        // Convert result to string
        if let str = current as? String { return str }
        if let num = current as? NSNumber { return num.stringValue }
        if let bool = current as? Bool { return bool ? "true" : "false" }
        // For nested objects/arrays, serialize back to JSON
        if JSONSerialization.isValidJSONObject(current),
           let data = try? JSONSerialization.data(withJSONObject: current),
           let str = String(data: data, encoding: .utf8) { return str }
        return nil
    }

    // MARK: - Conditional Evaluation

    private func evaluateCondition(_ condition: WorkflowCondition, stepOutputs: [String: String]) -> Bool {
        let parts = condition.field.split(separator: ".", maxSplits: 1).map(String.init)
        guard let stepID = parts.first, let output = stepOutputs[stepID] else { return false }
        let fieldValue = parts.count > 1 ? (extractField(from: output, field: parts[1]) ?? output) : output

        switch condition.op {
        case "contains":
            return fieldValue.contains(condition.value ?? "")
        case "notContains":
            return !fieldValue.contains(condition.value ?? "")
        case "equals":
            return fieldValue == (condition.value ?? "")
        case "exists":
            return !fieldValue.isEmpty
        case "isEmpty":
            return fieldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case "startsWith":
            return fieldValue.hasPrefix(condition.value ?? "")
        case "greaterThan":
            if let lhs = Double(fieldValue), let rhs = Double(condition.value ?? "") { return lhs > rhs }
            return false
        case "lessThan":
            if let lhs = Double(fieldValue), let rhs = Double(condition.value ?? "") { return lhs < rhs }
            return false
        case "matches":
            guard let pattern = condition.value else { return false }
            return fieldValue.range(of: pattern, options: .regularExpression) != nil
        default:
            return false
        }
    }

    // MARK: - Logging

    private func logWorkflowExecution(workflow: WorkflowDefinition, execution: WorkflowExecution) {
        let successCount = execution.stepResults.values.filter(\.success).count
        let totalDuration = execution.stepResults.values.map(\.durationMs).reduce(0, +)

        eventStore?.log(AgentEvent(
            type: .workflowExecution,
            level: .userFacing,
            outputStatus: execution.status == .completed,
            durationMs: totalDuration,
            metadata: [
                "workflow": workflow.name,
                "status": execution.status.rawValue,
                "stepsCompleted": "\(successCount)/\(workflow.steps.count)"
            ]
        ))
    }
}
