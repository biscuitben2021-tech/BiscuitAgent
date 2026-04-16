import Foundation

// MARK: - Workflow Pattern Types
// Data models for the workflow learning cycle. A WorkflowPattern captures
// the shape of a user workflow (intent, tool sequence, output format) so
// similar future prompts can be matched and, after 3 uses, promoted to
// a persistent skill.

struct WorkflowPattern: Identifiable, Codable, Equatable {
    let id: String
    /// LLM-generated one-line description of what the workflow does.
    var intentSummary: String
    /// The original user prompt that seeded this pattern.
    var promptExemplar: String
    /// Ordered tool call sequence captured during the turn.
    var toolSequence: [WorkflowToolStep]
    /// Number of times this pattern has been used.
    var usageCount: Int
    var createdAt: Date
    var lastUsedAt: Date
    /// Set once this pattern is promoted to a SkillManifest.
    var promotedToSkillID: String?
    /// Hash of sorted tool names for fast dedup before vector search.
    var similarityHash: String

    init(
        intentSummary: String,
        promptExemplar: String,
        toolSequence: [WorkflowToolStep],
        usageCount: Int = 1
    ) {
        self.id = UUID().uuidString
        self.intentSummary = intentSummary
        self.promptExemplar = promptExemplar
        self.toolSequence = toolSequence
        self.usageCount = usageCount
        self.createdAt = Date()
        self.lastUsedAt = Date()
        self.promotedToSkillID = nil
        self.similarityHash = Self.computeHash(toolSequence)
    }

    /// Compute a deterministic hash from sorted tool names.
    static func computeHash(_ steps: [WorkflowToolStep]) -> String {
        let sorted = steps.map(\.toolName).sorted()
        return sorted.joined(separator: "|")
    }
}

struct WorkflowToolStep: Codable, Equatable {
    let toolName: String
    /// Human-readable description of what this step accomplished.
    let description: String
    let order: Int
}
