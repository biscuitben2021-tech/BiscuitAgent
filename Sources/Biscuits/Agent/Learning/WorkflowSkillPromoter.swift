import Foundation

// MARK: - Workflow Skill Promoter
// Bridges the workflow learning cycle with the existing skill system.
// When a WorkflowPattern reaches 3 uses, this promoter creates a
// persistent skill by reusing SkillAuthor and SkillStore.

@MainActor
final class WorkflowSkillPromoter {
    private let skillAuthor: SkillAuthor
    private let skillStore: SkillStore
    private weak var skillEngine: SkillEngine?
    private let patternStore: WorkflowPatternStore

    init(
        skillAuthor: SkillAuthor,
        skillStore: SkillStore,
        skillEngine: SkillEngine?,
        patternStore: WorkflowPatternStore
    ) {
        self.skillAuthor = skillAuthor
        self.skillStore = skillStore
        self.skillEngine = skillEngine
        self.patternStore = patternStore
    }

    /// Promote a workflow pattern to a skill if it meets the threshold.
    /// Returns true if promotion succeeded.
    @discardableResult
    func promoteIfReady(_ pattern: WorkflowPattern) async -> Bool {
        guard pattern.usageCount >= 3 else { return false }
        guard pattern.promotedToSkillID == nil else { return false }

        // Build a SkillGap from the workflow pattern
        let toolList = pattern.toolSequence.map(\.toolName).joined(separator: ", ")
        let description = """
        Workflow: \(pattern.intentSummary)
        This workflow has been used \(pattern.usageCount) times. It involves these tools in order: \(toolList).
        Original prompt: \(pattern.promptExemplar)
        """

        let gap = SkillGap(
            type: .missing,
            description: description,
            evidence: [
                "Used \(pattern.usageCount) times",
                "Tools: \(toolList)",
                "First used: \(pattern.createdAt.formatted())"
            ],
            severity: 0.8
        )

        do {
            // Use existing SkillAuthor to generate the skill
            let (manifest, body) = try await skillAuthor.authorSkill(for: gap)

            // Persist via existing SkillStore
            try await skillStore.save(manifest: manifest, body: body)

            // Deploy into the running SkillEngine
            if let engine = skillEngine {
                await engine.deploySkill(manifest: manifest)
            }

            // Auto-test the new skill if enabled
            if let engine = skillEngine {
                await engine.autoTestIfEnabled(skillID: manifest.id)
            }

            // Mark the pattern as promoted so it won't be promoted again
            try await patternStore.markPromoted(patternID: pattern.id, skillID: manifest.id)

            BiscuitsLog.assistant.info("Promoted workflow '\(pattern.intentSummary)' to skill '\(manifest.name)' after \(pattern.usageCount) uses")
            return true
        } catch {
            BiscuitsLog.assistant.error("Failed to promote workflow to skill: \(error)")
            return false
        }
    }
}
