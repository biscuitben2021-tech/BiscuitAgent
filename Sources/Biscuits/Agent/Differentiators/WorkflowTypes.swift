import Foundation
import GRDB

// MARK: - Cross-App Workflow Types

enum WorkflowErrorPolicy: String, Codable {
    case fail  // Stop the workflow on error
    case skip  // Skip the failed step, continue
    case heal  // Route through self-healing executor
}

struct WorkflowStep: Codable, Identifiable {
    let id: String
    let toolName: String
    let description: String
    let parameters: [String: String]
    let dependsOn: [String]
    let parallelGroup: String?
    let transformExpression: String?  // Dot-notation for extracting data from previous step
    let conditional: WorkflowCondition?
    let errorPolicy: WorkflowErrorPolicy

    init(toolName: String, description: String, parameters: [String: String] = [:],
         dependsOn: [String] = [], parallelGroup: String? = nil,
         transform: String? = nil, conditional: WorkflowCondition? = nil,
         errorPolicy: WorkflowErrorPolicy = .fail) {
        self.id = "wf-step-\(UUID().uuidString.prefix(8))"
        self.toolName = toolName
        self.description = description
        self.parameters = parameters
        self.dependsOn = dependsOn
        self.parallelGroup = parallelGroup
        self.transformExpression = transform
        self.conditional = conditional
        self.errorPolicy = errorPolicy
    }
}

struct WorkflowCondition: Codable {
    let field: String      // Dot-notation path into previous step output
    let op: String         // "contains", "equals", "exists"
    let value: String?     // Expected value
    let skipIfFalse: Bool  // If false, skip this step when condition fails
}

// MARK: - Workflow Definition (GRDB)

struct WorkflowDefinition: Identifiable, Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "workflows"

    let id: String
    var name: String
    var description: String?
    let stepsJSON: String
    var enabled: Bool
    let createdAt: Date
    var updatedAt: Date

    init(name: String, description: String? = nil, steps: [WorkflowStep]) {
        self.id = UUID().uuidString
        self.name = name
        self.description = description
        self.stepsJSON = (try? String(data: JSONEncoder().encode(steps), encoding: .utf8)) ?? "[]"
        self.enabled = true
        self.createdAt = Date()
        self.updatedAt = Date()
    }

    var steps: [WorkflowStep] {
        guard let data = stepsJSON.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([WorkflowStep].self, from: data)) ?? []
    }
}

// MARK: - Workflow Execution Tracking

struct WorkflowExecution: Identifiable {
    let id: String
    let workflowID: String
    var stepResults: [String: WorkflowStepResult]  // stepID -> result
    let startedAt: Date
    var completedAt: Date?
    var status: WorkflowStatus

    init(workflowID: String) {
        self.id = UUID().uuidString
        self.workflowID = workflowID
        self.stepResults = [:]
        self.startedAt = Date()
        self.completedAt = nil
        self.status = .running
    }
}

enum WorkflowStatus: String {
    case running, completed, partiallyCompleted, failed
}

struct WorkflowStepResult {
    let stepID: String
    let success: Bool
    let output: String
    let error: String?
    let durationMs: Double
}
