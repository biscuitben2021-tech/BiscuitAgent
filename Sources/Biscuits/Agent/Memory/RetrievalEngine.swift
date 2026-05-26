import Foundation

// MARK: - Memory Retrieval Engine
// Combines three retrieval strategies (vector similarity, graph traversal,
// recency/frequency) into a hybrid relevance score. Manages token budgets
// for context injection into the LLM prompt.

final class MemoryRetrievalEngine {
    private let graph: MemoryGraphStore
    private let vectorStore: MemoryVectorStore
    private let kvStore: MemoryKVStore

    /// Weights for the hybrid scoring model.
    struct ScoringWeights {
        var vectorSimilarity: Double = 0.40
        var graphRelevance: Double = 0.30
        var recencyBoost: Double = 0.30
    }

    var weights = ScoringWeights()

    init(graph: MemoryGraphStore, vectorStore: MemoryVectorStore, kvStore: MemoryKVStore) {
        self.graph = graph
        self.vectorStore = vectorStore
        self.kvStore = kvStore
    }

    // MARK: - Retrieve Memories

    /// Retrieve the most relevant memories for a user message.
    /// Returns memories ranked by hybrid score, trimmed to the token budget.
    func retrieve(
        for message: String,
        tokenBudget: Int = 2000,
        maxResults: Int = 20
    ) throws -> [RetrievedMemory] {
        // Strategy 1: Vector similarity search
        let vectorResults = vectorStore.search(query: message, topK: maxResults, sourceType: "memory")

        // Strategy 2: Entity extraction + graph traversal
        let graphResults = try graphRetrieve(message: message, maxResults: maxResults)

        // Strategy 3: Recent/frequent memories
        let recentResults = try recencyRetrieve(limit: maxResults)

        // Combine and score
        var scored = mergeAndScore(
            vectorResults: vectorResults,
            graphResults: graphResults,
            recentResults: recentResults
        )

        // Filter by sensitivity tier
        scored = scored.filter { result in
            switch result.memory.sensitivity {
            case .standard:
                return true
            case .sensitive:
                // Only surface sensitive memories when directly relevant
                return result.score > 0.7
            case .restricted:
                // Never include restricted memories in retrieval
                return false
            }
        }

        // Sort by score
        scored.sort { $0.score > $1.score }

        // Apply token budget
        let budgeted = applyTokenBudget(scored, budget: tokenBudget)

        // Reinforce retrieved memories
        for result in budgeted {
            try? graph.reinforceMemory(id: result.memory.id)
        }

        return budgeted
    }

    /// Retrieve context for a specific entity by name.
    func retrieveEntityContext(name: String) throws -> EntityContext? {
        let entities = try graph.findEntities(matching: name)
        guard let entity = entities.first else { return nil }

        // Get connected entities via graph traversal
        let connected = try graph.traverse(from: entity.id, maxHops: 2)

        // Get related memories
        let memories = try graph.memoriesRelatedTo(entityName: entity.name, limit: 10)

        // Get edges
        let outEdges = try graph.findEdges(from: entity.id)
        let inEdges = try graph.findEdges(to: entity.id)

        return EntityContext(
            entity: entity,
            connectedEntities: connected.map(\.entity),
            relationships: outEdges + inEdges,
            relatedMemories: memories
        )
    }

    // MARK: - Strategy 1: Vector Search

    // (Handled directly by vectorStore.search in retrieve())

    // MARK: - Strategy 2: Graph Traversal

    private func graphRetrieve(message: String, maxResults: Int) throws -> [GraphRetrievalResult] {
        // Extract potential entity names from the message (simple heuristic: capitalized words, quoted strings)
        let entityNames = extractEntityCandidates(from: message)

        var results: [GraphRetrievalResult] = []

        for name in entityNames {
            let entities = try graph.findEntities(matching: name)
            for entity in entities {
                // Traverse from this entity
                let traversed = try graph.traverse(from: entity.id, maxHops: 2)

                // Get memories related to the entity
                let memories = try graph.memoriesRelatedTo(entityName: entity.name, limit: 5)

                for memory in memories {
                    let graphScore = traversed.isEmpty ? 0.5 : traversed.first?.pathStrength ?? 0.5
                    results.append(GraphRetrievalResult(memoryID: memory.id, score: graphScore))
                }
            }
        }

        return results
    }

    /// Extract candidate entity names from a message.
    private func extractEntityCandidates(from message: String) -> [String] {
        var candidates: [String] = []

        // Capitalized words (potential names)
        let words = message.split(separator: " ").map(String.init)
        for word in words {
            let clean = word.trimmingCharacters(in: .punctuationCharacters)
            if clean.count > 1, clean.first?.isUppercase == true, clean != "I" {
                candidates.append(clean)
            }
        }

        // Quoted strings
        let quotePattern = try? NSRegularExpression(pattern: "\"([^\"]+)\"")
        let nsMessage = message as NSString
        quotePattern?.enumerateMatches(in: message, range: NSRange(location: 0, length: nsMessage.length)) { match, _, _ in
            if let range = match?.range(at: 1) {
                candidates.append(nsMessage.substring(with: range))
            }
        }

        return candidates.orderedUnique()
    }

    // MARK: - Strategy 3: Recency + Frequency

    private func recencyRetrieve(limit: Int) throws -> [MemoryRecord] {
        try graph.fetchMemories(limit: limit)
    }

    // MARK: - Hybrid Scoring

    private func mergeAndScore(
        vectorResults: [VectorSearchResult],
        graphResults: [GraphRetrievalResult],
        recentResults: [MemoryRecord]
    ) -> [RetrievedMemory] {
        // Collect all unique memory IDs
        var memoryScores: [String: (vector: Double, graph: Double, recency: Double)] = [:]

        // Vector scores
        for result in vectorResults {
            memoryScores[result.sourceID, default: (0, 0, 0)].vector = result.similarity
        }

        // Graph scores
        for result in graphResults {
            let current = memoryScores[result.memoryID, default: (0, 0, 0)]
            memoryScores[result.memoryID] = (current.vector, max(current.graph, result.score), current.recency)
        }

        // Recency + frequency scores (timestamp-based, not position-based)
        let now = Date()
        for memory in recentResults {
            let daysSince = max(0, now.timeIntervalSince(memory.lastAccessed)) / 86400
            let recencyScore = max(0, min(1.0, 1.0 - daysSince / 30.0)) // Full score if accessed today, decays over 30 days
            let frequencyBoost = min(0.2, Double(memory.accessCount) * 0.02)
            let score = recencyScore * 0.8 + frequencyBoost

            let current = memoryScores[memory.id, default: (0, 0, 0)]
            memoryScores[memory.id] = (current.vector, current.graph, max(current.recency, score))
        }

        // Build final results with composite scores
        var results: [RetrievedMemory] = []

        // Fetch all referenced memories
        let allRecent = Dictionary(uniqueKeysWithValues: recentResults.map { ($0.id, $0) })

        for (memoryID, scores) in memoryScores {
            guard let memory = allRecent[memoryID] ?? (try? graph.fetchMemory(id: memoryID)) else { continue }

            let compositeScore =
                scores.vector * weights.vectorSimilarity +
                scores.graph * weights.graphRelevance +
                scores.recency * weights.recencyBoost

            // Apply confidence and decay
            let effectiveScore = compositeScore * memory.effectiveConfidence()

            results.append(RetrievedMemory(
                memory: memory,
                score: effectiveScore,
                vectorSimilarity: scores.vector,
                graphRelevance: scores.graph,
                recencyScore: scores.recency
            ))
        }

        return results
    }

    // MARK: - Token Budget

    /// Trim results to fit within the token budget.
    /// Priority: procedural > relational > semantic > episodic (from design spec).
    private func applyTokenBudget(_ results: [RetrievedMemory], budget: Int) -> [RetrievedMemory] {
        // Sort by: (1) type priority, (2) score within type
        let sorted = results.sorted { a, b in
            if a.memory.type.budgetPriority != b.memory.type.budgetPriority {
                return a.memory.type.budgetPriority > b.memory.type.budgetPriority
            }
            return a.score > b.score
        }

        var usedTokens = 0
        var selected: [RetrievedMemory] = []

        for result in sorted {
            let estimatedTokens = result.memory.content.count / 4  // Rough estimate: 4 chars per token
            // BUG FIX (HIGH): `break` aborted the entire loop on the first
            // oversized memory, returning [] even when many smaller memories
            // fit the budget. A single large procedural memory would silence
            // the entire memory-retrieval system. Use `continue` to skip the
            // oversized entry and keep trying smaller ones.
            if usedTokens + estimatedTokens > budget { continue }
            usedTokens += estimatedTokens
            selected.append(result)
        }

        // Re-sort by score for final output
        return selected.sorted { $0.score > $1.score }
    }

    // MARK: - Format for Context Injection

    /// Format retrieved memories as structured text for LLM context injection.
    func formatForContext(_ memories: [RetrievedMemory]) -> String {
        guard !memories.isEmpty else { return "" }

        var sections: [MemoryType: [RetrievedMemory]] = [:]
        for memory in memories {
            sections[memory.memory.type, default: []].append(memory)
        }

        var output = "<memory_context>\n"

        if let procedural = sections[.procedural], !procedural.isEmpty {
            output += "User preferences:\n"
            for m in procedural { output += "- \(m.memory.content)\n" }
            output += "\n"
        }

        if let relational = sections[.relational], !relational.isEmpty {
            output += "People:\n"
            for m in relational { output += "- \(m.memory.content)\n" }
            output += "\n"
        }

        if let semantic = sections[.semantic], !semantic.isEmpty {
            output += "Known facts:\n"
            for m in semantic { output += "- \(m.memory.content)\n" }
            output += "\n"
        }

        if let episodic = sections[.episodic], !episodic.isEmpty {
            output += "Recent events:\n"
            for m in episodic { output += "- \(m.memory.content)\n" }
            output += "\n"
        }

        output += "</memory_context>"
        return output
    }
}

// MARK: - Result Types

struct RetrievedMemory {
    let memory: MemoryRecord
    let score: Double
    let vectorSimilarity: Double
    let graphRelevance: Double
    let recencyScore: Double
}

struct GraphRetrievalResult {
    let memoryID: String
    let score: Double
}

struct EntityContext {
    let entity: GraphEntity
    let connectedEntities: [GraphEntity]
    let relationships: [GraphEdge]
    let relatedMemories: [MemoryRecord]
}
