import Foundation

// MARK: - Intelligent Tool Router
// Scores tools against user requests using four signals:
// description relevance (0.4), entity match (0.2), context match (0.2), historical success (0.2).
// Replaces simple string-match routing with multi-factor scoring.

final class IntelligentToolRouter {
    private let toolRouter: AssistantToolRouter
    private let memoryGraph: MemoryGraphStore?
    private let eventStore: AgentEventStore?
    private let vectorStore: MemoryVectorStore?

    /// Optional codebase index. Set by `IntelligenceBootstrap` after the IDE
    /// app has been built. When present, every IDE-flavored turn automatically
    /// runs a semantic lookup against the workspace before planning so the
    /// planner can ground its tool selection in the right files / functions.
    var codebaseIndexer: CodebaseIndexer?

    /// Registry of tool descriptions for scoring.
    private var toolDescriptions: [String: ToolRouteEntry] = [:]

    /// Scoring weights (from task-planner.md).
    struct Weights {
        var descriptionRelevance: Double = 0.4
        var entityMatch: Double = 0.2
        var contextMatch: Double = 0.2
        var historicalSuccess: Double = 0.2
    }
    var weights = Weights()

    init(toolRouter: AssistantToolRouter, memoryGraph: MemoryGraphStore? = nil,
         eventStore: AgentEventStore? = nil, vectorStore: MemoryVectorStore? = nil) {
        self.toolRouter = toolRouter
        self.memoryGraph = memoryGraph
        self.eventStore = eventStore
        self.vectorStore = vectorStore
    }

    // MARK: - Tool Registration

    /// Register a tool's routing metadata.
    func registerTool(_ entry: ToolRouteEntry) {
        toolDescriptions[entry.name] = entry
    }

    /// Auto-register all tools from the existing tool router.
    @MainActor
    func syncFromToolRouter() {
        let names = toolRouter.allToolNames()
        for name in names {
            if toolDescriptions[name] == nil {
                // Create a basic entry from the tool name
                toolDescriptions[name] = ToolRouteEntry(
                    name: name,
                    description: name.replacingOccurrences(of: "_", with: " "),
                    keywords: extractKeywords(from: name),
                    entityTypes: inferEntityTypes(for: name),
                    isSkill: false
                )
            }
        }
    }

    // MARK: - Route Selection

    /// Score all available tools against a user message and return ranked results.
    func route(message: String) -> [RouteCandidate] {
        let messageWords = Set(message.lowercased().split(separator: " ").map(String.init))
        let messageKeywords = extractKeywords(from: message)

        var candidates: [RouteCandidate] = []

        for (_, entry) in toolDescriptions {
            let descScore = scoreDescriptionRelevance(entry: entry, messageKeywords: messageKeywords, messageWords: messageWords)
            let entityScore = scoreEntityMatch(entry: entry, message: message)
            let contextScore = scoreContextMatch(entry: entry, message: message)
            let historyScore = scoreHistoricalSuccess(toolName: entry.name)

            let composite =
                descScore * weights.descriptionRelevance +
                entityScore * weights.entityMatch +
                contextScore * weights.contextMatch +
                historyScore * weights.historicalSuccess

            if composite > 0.05 {
                candidates.append(RouteCandidate(
                    toolName: entry.name,
                    score: composite,
                    descriptionScore: descScore,
                    entityScore: entityScore,
                    contextScore: contextScore,
                    historyScore: historyScore,
                    isSkill: entry.isSkill
                ))
            }
        }

        // Sort by score, apply ambiguity resolution
        candidates.sort { resolveAmbiguity($0, $1) }

        return candidates
    }

    /// Get the single best tool for a message, or nil if no good match.
    func bestTool(for message: String) -> RouteCandidate? {
        let candidates = route(message: message)
        guard let best = candidates.first, best.score > 0.15 else { return nil }
        return best
    }

    /// Heuristic: does this user message look like an IDE / codebase question?
    /// Used to decide whether to run the codebase pre-plan lookup. Errs on the
    /// side of running the lookup — false positives are ~free (a single in-
    /// memory cosine search), false negatives lose the whole point of the RAG.
    private static let ideKeywords: Set<String> = [
        "function", "func", "class", "method", "struct", "enum", "protocol",
        "interface", "module", "import", "package", "refactor", "implement",
        "implementation", "callsite", "caller", "callee", "returns", "throws",
        "where is", "where does", "how is", "how does", "find the", "show me",
        "code", "snippet", "file", "source", "definition", "defined",
        "swift", "python", "typescript", "javascript", "rust", "go ", "java",
        "kotlin", "ruby", "compile", "build", "test", "lint", "bug", "debug",
        "stack trace", "exception", "crash"
    ]

    func looksLikeIDETurn(_ message: String) -> Bool {
        let lower = message.lowercased()
        return Self.ideKeywords.contains { lower.contains($0) }
    }

    /// Pre-plan codebase context for an IDE turn. Runs semantic search against
    /// the indexed codebase and returns a short, planner-ready string. Returns
    /// nil when there's no indexer attached, no workspace open, or the query
    /// looks unrelated to code.
    ///
    /// Marked `@MainActor` because `CodebaseIndexer` is main-actor isolated (it
    /// shares the @MainActor `LinuxBridge`). The planner already runs on the
    /// main actor when it builds an execution plan.
    @MainActor
    func codebaseContext(for message: String, k: Int = 5) -> String? {
        guard let indexer = codebaseIndexer, indexer.isReady else { return nil }
        guard looksLikeIDETurn(message) else { return nil }
        let hits = indexer.searchSemantic(query: message, k: k)
        guard !hits.isEmpty else { return nil }
        var lines = ["Relevant code locations (from codebase index):"]
        for hit in hits {
            let parent = hit.symbol.parent.map { "\($0)." } ?? ""
            lines.append("  - \(hit.symbol.kind) \(parent)\(hit.symbol.name)  \(hit.symbol.file):\(hit.symbol.line)")
            lines.append("      \(hit.symbol.signature)")
        }
        return lines.joined(separator: "\n")
    }

    /// Get tool summaries for the task planner.
    func toolSummaries() -> [ToolSummary] {
        toolDescriptions.values.map { entry in
            ToolSummary(
                name: entry.name,
                description: entry.description,
                isReadOnly: entry.entityTypes.isEmpty
            )
        }
    }

    // MARK: - Scoring Functions

    /// Score how well the tool's description matches the message.
    private func scoreDescriptionRelevance(entry: ToolRouteEntry, messageKeywords: Set<String>, messageWords: Set<String>) -> Double {
        let toolKeywords = entry.keywords

        if toolKeywords.isEmpty { return 0 }

        // Keyword overlap
        let overlap = toolKeywords.intersection(messageKeywords)
        let keywordScore = Double(overlap.count) / Double(max(toolKeywords.count, 1))

        // Description word overlap
        let descWords = Set(entry.description.lowercased().split(separator: " ").map(String.init))
        let descOverlap = descWords.intersection(messageWords)
        let descScore = Double(descOverlap.count) / Double(max(descWords.count, 1))

        // If using vector store, also compute semantic similarity
        var semanticScore: Double = 0
        if let vectorStore {
            if let queryVec = vectorStore.embedOnDevice(entry.description),
               let msgVec = vectorStore.embedOnDevice(String(messageWords.prefix(20).joined(separator: " "))) {
                semanticScore = Double(cosineSimilarity(queryVec, msgVec))
            }
        }

        return max(keywordScore * 0.4 + descScore * 0.3 + semanticScore * 0.3, keywordScore)
    }

    /// Score whether the message mentions entity types this tool handles.
    private func scoreEntityMatch(entry: ToolRouteEntry, message: String) -> Double {
        guard !entry.entityTypes.isEmpty else { return 0 }
        let lower = message.lowercased()

        let entityKeywords: [String: [String]] = [
            "file": ["file", "document", "pdf", "csv", "xlsx", "folder", "directory"],
            "person": ["email", "send to", "contact", "person", "colleague", "manager", "team"],
            "web": ["search", "website", "url", "browse", "google", "find online", "look up"],
            "code": ["code", "function", "debug", "refactor", "compile", "script", "program"],
            "calendar": ["meeting", "schedule", "appointment", "calendar", "event", "remind"],
            "data": ["data", "analyze", "chart", "graph", "statistics", "spreadsheet", "numbers"],
            "content": ["write", "draft", "compose", "generate", "create text", "blog", "report"],
        ]

        var matches = 0
        for entityType in entry.entityTypes {
            let keywords = entityKeywords[entityType] ?? []
            if keywords.contains(where: { lower.contains($0) }) {
                matches += 1
            }
        }

        return Double(matches) / Double(max(entry.entityTypes.count, 1))
    }

    /// Score context relevance (is this tool relevant to the user's current context?).
    private func scoreContextMatch(entry: ToolRouteEntry, message: String) -> Double {
        // For now, a simple heuristic. In Phase 5+ this will use memory clusters.
        // Check if the tool was recently used (recency bias for active context)
        guard let eventStore else { return 0.5 }

        let recentEvents = eventStore.query(type: .toolCall, since: Date().addingTimeInterval(-3600), limit: 20)
        let recentToolNames = Set(recentEvents.compactMap(\.toolName))

        if recentToolNames.contains(entry.name) { return 0.8 }

        // Check if tools in the same app were recently used
        let appPrefix = entry.name.split(separator: "_").first.map(String.init) ?? ""
        if recentToolNames.contains(where: { $0.hasPrefix(appPrefix) }) { return 0.5 }

        return 0.3
    }

    /// Score based on historical success rate for this tool.
    private func scoreHistoricalSuccess(toolName: String) -> Double {
        guard let eventStore else { return 0.5 }
        let stats = eventStore.toolCallStats(since: Date().addingTimeInterval(-7 * 86400))
        guard let toolStats = stats[toolName] else { return 0.5 }
        return toolStats.successRate
    }

    // MARK: - Ambiguity Resolution (from task-planner.md)

    /// Comparison function for resolving ties between candidates.
    private func resolveAmbiguity(_ a: RouteCandidate, _ b: RouteCandidate) -> Bool {
        // Primary: higher score wins
        if abs(a.score - b.score) > 0.05 { return a.score > b.score }

        // Tie-breaker 1: prefer skills over built-in tools
        if a.isSkill != b.isSkill { return a.isSkill }

        // Tie-breaker 2: prefer more specific tools (shorter name = more specific)
        if a.toolName.count != b.toolName.count { return a.toolName.count < b.toolName.count }

        // Tie-breaker 3: prefer higher history score
        return a.historyScore > b.historyScore
    }

    // MARK: - Helpers

    private func extractKeywords(from text: String) -> Set<String> {
        let stopWords: Set<String> = ["the", "a", "an", "is", "are", "was", "were", "be", "been",
                                       "to", "of", "in", "for", "on", "with", "at", "by", "from",
                                       "it", "this", "that", "and", "or", "but", "not", "my", "me",
                                       "can", "do", "will", "just", "about", "i", "you", "we"]
        return Set(
            text.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count > 2 && !stopWords.contains($0) }
        )
    }

    private func inferEntityTypes(for toolName: String) -> [String] {
        let lower = toolName.lowercased()
        var types: [String] = []
        if lower.contains("file") || lower.contains("fs") { types.append("file") }
        if lower.contains("browser") || lower.contains("search") || lower.contains("web") { types.append("web") }
        if lower.contains("note") || lower.contains("content") || lower.contains("summar") { types.append("content") }
        if lower.contains("code") || lower.contains("ide") || lower.contains("terminal") { types.append("code") }
        if lower.contains("email") || lower.contains("send") { types.append("person") }
        if lower.contains("calendar") || lower.contains("schedule") { types.append("calendar") }
        if lower.contains("data") || lower.contains("analy") { types.append("data") }
        return types
    }

    private func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, nA: Float = 0, nB: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]; nA += a[i] * a[i]; nB += b[i] * b[i]
        }
        let denom = sqrt(nA) * sqrt(nB)
        return denom > 0 ? dot / denom : 0
    }
}

// MARK: - Data Types

/// Metadata for a tool in the routing index.
struct ToolRouteEntry {
    let name: String
    let description: String
    let keywords: Set<String>
    let entityTypes: [String]
    let isSkill: Bool
}

/// A scored routing candidate.
struct RouteCandidate {
    let toolName: String
    let score: Double
    let descriptionScore: Double
    let entityScore: Double
    let contextScore: Double
    let historyScore: Double
    let isSkill: Bool
}
