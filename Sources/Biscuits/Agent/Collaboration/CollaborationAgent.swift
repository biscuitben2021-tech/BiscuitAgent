import Foundation

// MARK: - Collaboration Agent Models
// Defines the data types for multi-agent collaboration.
// CollaborationAgent is loaded from markdown files and is separate from ExpertPersona.

struct CollaborationAgent: Identifiable, Codable, Equatable {
    let id: String                     // e.g., "engineering-frontend-developer"
    let name: String                   // e.g., "Frontend Developer"
    let description: String            // Short description from frontmatter
    let division: String               // e.g., "engineering", "design", "testing"
    let color: String                  // CSS color name or hex from frontmatter
    let emoji: String                  // Single emoji from frontmatter
    let vibe: String                   // One-liner personality summary

    // Full markdown body (stored for reference, not fully injected into prompts)
    let systemPromptBody: String
    let sourceFile: String             // Original filename

    // Extracted sections for selective system prompt injection
    var identitySection: String
    var missionSection: String
    var rulesSection: String
    var communicationStyle: String

    /// Compact one-line summary for agent list injection.
    var oneLiner: String {
        "\(emoji) \(name) (\(division)) — \(vibe)"
    }
}

// MARK: - Agent Division

struct AgentDivision: Identifiable, Equatable {
    let id: String              // e.g., "engineering"
    let displayName: String     // e.g., "Engineering"
    let agents: [CollaborationAgent]
}

// MARK: - Handoff Record

struct HandoffRecord: Identifiable, Codable, Equatable {
    let id: UUID
    let fromAgentID: String?           // nil for initial activation
    let toAgentID: String
    let reason: String
    let contextSummary: String
    let completedWork: String?
    let timestamp: Date
    let messageIndex: Int
}

// MARK: - Collaboration Session

struct CollaborationSession: Identifiable, Codable, Equatable {
    let id: UUID
    var activeAgentID: String?
    var handoffHistory: [HandoffRecord]
    var isActive: Bool

    init(id: UUID = UUID(), activeAgentID: String? = nil) {
        self.id = id
        self.activeAgentID = activeAgentID
        self.handoffHistory = []
        self.isActive = true
    }

    mutating func recordHandoff(_ record: HandoffRecord) {
        handoffHistory.append(record)
        activeAgentID = record.toAgentID
    }

    /// Last handoff context for injection into the system prompt.
    var lastHandoffContext: String? {
        guard let last = handoffHistory.last else { return nil }
        var ctx = "Handed off from previous agent."
        ctx += "\nReason: \(last.reason)"
        ctx += "\nContext: \(last.contextSummary)"
        if let work = last.completedWork, !work.isEmpty {
            ctx += "\nCompleted work: \(work)"
        }
        return ctx
    }
}
