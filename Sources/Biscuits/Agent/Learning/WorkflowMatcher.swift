import Foundation

// MARK: - Workflow Matcher
// Pre-send similarity check. Given a new user message, finds the best
// matching workflow pattern using the MemoryVectorStore (sourceType: "workflow").
// Skips patterns already promoted to skills.

@MainActor
final class WorkflowMatcher {
    struct MatchResult {
        let pattern: WorkflowPattern
        let similarity: Double
    }

    private let patternStore: WorkflowPatternStore
    private let vectorStore: MemoryVectorStore?

    /// Minimum similarity score to consider a match (0.0–1.0).
    var similarityThreshold: Double = 0.75

    init(patternStore: WorkflowPatternStore, vectorStore: MemoryVectorStore?) {
        self.patternStore = patternStore
        self.vectorStore = vectorStore
    }

    /// Search for a workflow pattern that matches the user's message.
    /// Returns nil if no match is above the threshold or if all matches
    /// have already been promoted to skills.
    func findMatch(for userMessage: String) async -> MatchResult? {
        guard let vectorStore else { return nil }

        // Quick length gate — very short messages are unlikely to be workflows
        let wordCount = userMessage.split(whereSeparator: \.isWhitespace).count
        guard wordCount >= 4 else { return nil }

        // Vector similarity search against workflow embeddings
        let results = vectorStore.search(query: userMessage, topK: 5, sourceType: "workflow")
        guard !results.isEmpty else { return nil }

        for result in results {
            guard result.similarity >= similarityThreshold else { continue }

            // Load the pattern from the store
            guard let pattern = await patternStore.load(id: result.sourceID) else { continue }

            // Skip patterns already promoted to skills — the skill system handles those
            if pattern.promotedToSkillID != nil { continue }

            return MatchResult(pattern: pattern, similarity: result.similarity)
        }

        return nil
    }
}
