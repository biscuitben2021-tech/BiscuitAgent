import Foundation

// MARK: - Skill Retriever
//
// Phase 4 of the Self-Learning Loop. At task time, finds and injects relevant
// skills into the system prompt using Hermes-style progressive disclosure:
//
//   Tier 1 (always, cheap): Compact catalog of all skills -- name + description + keywords.
//     ~5 tokens per skill. Injected into the static (cacheable) section.
//
//   Tier 2 (on-demand, richer): Semantic search against skill descriptions using
//     MemoryVectorStore. Top match gets full SKILL.md body injected into the
//     dynamic section. Matches 2-3 get name + description only.

// MARK: - Types

struct SkillRetrievalResult {
    let catalogBlock: String
    let topSkillBlock: String?
    let suggestedSkillNames: [String]
    let retrievalMetadata: RetrievalMetadata
}

struct RetrievalMetadata {
    let queryEmbeddingTimeMs: Double
    let searchTimeMs: Double
    let topSimilarity: Double?
    let matchCount: Int
}

// MARK: - Retriever

@MainActor
final class SkillRetriever {
    private let skillStore: SkillStore
    private let vectorStore: MemoryVectorStore?

    /// Cached compact catalog string. Invalidated when skills change.
    private var catalogCache: String?
    /// Timestamp of last catalog rebuild.
    private var catalogBuiltAt: Date?
    /// Similarity threshold for semantic matching.
    private let similarityThreshold: Double = 0.65
    /// Threshold above which a skill is a strong match (full body injected).
    private let strongMatchThreshold: Double = 0.80

    /// IDs of skills retrieved (and therefore injected into the prompt)
    /// during the current turn. Consumed by `SelfLearningCoordinator` on
    /// the post-turn delegate hook so the health monitor can attribute
    /// the task's outcome to those skills. Reset per turn.
    private var currentTurnSkillIDs: [UUID] = []

    init(skillStore: SkillStore, vectorStore: MemoryVectorStore?) {
        self.skillStore = skillStore
        self.vectorStore = vectorStore
    }

    // MARK: - Public API

    /// Build the always-injected skill catalog string.
    /// Token-cheap: ~5 tokens per skill. 100 skills = 500 tokens.
    func buildCatalog() async -> String {
        if let cached = catalogCache { return cached }

        let manifests = await skillStore.loadAll()
        guard !manifests.isEmpty else {
            catalogCache = ""
            return ""
        }

        var lines = ["## Available Skills (call `skill_view <name>` for full details)"]
        for manifest in manifests.sorted(by: { $0.name < $1.name }) {
            let keywords = manifest.keywords.prefix(3).joined(separator: ", ")
            let desc = manifest.description.prefix(60)
            lines.append("- \(manifest.name): \(desc) [\(keywords)]")
        }

        let catalog = lines.joined(separator: "\n")
        catalogCache = catalog
        catalogBuiltAt = Date()
        return catalog
    }

    /// Given the user's message, find relevant skills and return
    /// prompt blocks to inject into SystemPromptBuilder.
    func retrieveForMessage(
        _ message: String,
        existingContext: String = ""
    ) async -> SkillRetrievalResult {
        let catalog = await buildCatalog()

        guard let vectorStore else {
            return SkillRetrievalResult(
                catalogBlock: catalog,
                topSkillBlock: nil,
                suggestedSkillNames: [],
                retrievalMetadata: RetrievalMetadata(
                    queryEmbeddingTimeMs: 0, searchTimeMs: 0,
                    topSimilarity: nil, matchCount: 0
                )
            )
        }

        // Semantic search
        let embedStart = Date()
        let searchResults = vectorStore.search(query: message, topK: 5, sourceType: "skill")
        let searchTimeMs = Date().timeIntervalSince(embedStart) * 1000

        // Filter by similarity threshold
        let matches = searchResults.filter { $0.similarity >= similarityThreshold }

        var topSkillBlock: String?
        var suggestedNames: [String] = []
        let topSimilarity = matches.first?.similarity

        // Top match: inject full body
        if let topMatch = matches.first, topMatch.similarity >= similarityThreshold {
            if let body = await skillStore.loadBody(skillID: topMatch.sourceID) {
                let manifest = await skillStore.loadManifest(skillID: topMatch.sourceID)
                let skillName = manifest?.name ?? topMatch.sourceID
                topSkillBlock = """
                ## Active Skill: \(skillName) (similarity: \(String(format: "%.2f", topMatch.similarity)))
                Follow this skill's procedure when applicable to the current request.

                \(body)
                """
                if let uuid = UUID(uuidString: topMatch.sourceID) {
                    currentTurnSkillIDs.append(uuid)
                }
            }
        }

        // Matches 2-3: names only (progressive disclosure).
        // BUG FIX: previously we also appended the suggested matches' UUIDs
        // to `currentTurnSkillIDs`, which caused `SkillHealthMonitor.
        // recordApplication` to attribute the turn's outcome to every
        // *suggested* skill as if it had been used. The agent only sees
        // the full body of the top match — suggested skills surface as
        // names and are not necessarily applied. Inflating their
        // `successCount` / `failureCount` skewed `isEffective` /
        // `isDegraded` toward whatever the dominant top-match skill was.
        // Now only the top match contributes to per-turn health metrics.
        for match in matches.dropFirst().prefix(2) {
            if let manifest = await skillStore.loadManifest(skillID: match.sourceID) {
                suggestedNames.append(manifest.name)
            }
        }

        return SkillRetrievalResult(
            catalogBlock: catalog,
            topSkillBlock: topSkillBlock,
            suggestedSkillNames: suggestedNames,
            retrievalMetadata: RetrievalMetadata(
                queryEmbeddingTimeMs: searchTimeMs * 0.3,  // Approximate
                searchTimeMs: searchTimeMs,
                topSimilarity: topSimilarity,
                matchCount: matches.count
            )
        )
    }

    /// Invalidate the cached catalog. Called when a skill is added, removed, or modified.
    func invalidateCatalog() {
        catalogCache = nil
        catalogBuiltAt = nil
    }

    /// Return the skill IDs retrieved during the current turn and clear
    /// the buffer. Called by `SelfLearningCoordinator` from the post-turn
    /// delegate hook so `SkillHealthMonitor.recordApplication` fires for
    /// every skill that was actually injected into the prompt this turn.
    func consumeTurnSkills() -> [UUID] {
        defer { currentTurnSkillIDs.removeAll() }
        // Deduplicate while preserving order.
        var seen = Set<UUID>()
        return currentTurnSkillIDs.filter { seen.insert($0).inserted }
    }

    /// Check if a retrieval result indicates a partial match suitable for DERIVE mode.
    /// Returns the skill ID if similarity is 0.65-0.80 (partial but not strong).
    func checkPartialMatch(for message: String) async -> (skillID: String, similarity: Double)? {
        guard let vectorStore else { return nil }
        let results = vectorStore.search(query: message, topK: 1, sourceType: "skill")
        guard let top = results.first,
              top.similarity >= similarityThreshold,
              top.similarity < strongMatchThreshold else { return nil }
        return (top.sourceID, top.similarity)
    }
}
