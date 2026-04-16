import Foundation

// MARK: - Memory Ingestion Pipeline
// After each conversation, extracts entities, facts, preferences, events,
// and relationships from the transcript. Deduplicates against existing
// memories, scores confidence, links into the graph, and generates embeddings.
// Runs in the background via Swift concurrency.

final class MemoryIngestionPipeline {
    private let graph: MemoryGraphStore
    private let vectorStore: MemoryVectorStore
    private let kvStore: MemoryKVStore
    private let eventStore: AgentEventStore?
    private let settingsStore: BiscuitsSettingsStore

    /// Controls whether ingestion is active (user can pause).
    var isEnabled: Bool = true

    init(graph: MemoryGraphStore, vectorStore: MemoryVectorStore, kvStore: MemoryKVStore,
         eventStore: AgentEventStore? = nil, settingsStore: BiscuitsSettingsStore) {
        self.graph = graph
        self.vectorStore = vectorStore
        self.kvStore = kvStore
        self.eventStore = eventStore
        self.settingsStore = settingsStore
    }

    // MARK: - Ingest Conversation

    /// Ingest a completed conversation in the background.
    func ingest(conversation: Conversation) {
        guard isEnabled else { return }
        guard !conversation.messages.isEmpty else { return }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                try await self.processConversation(conversation)
            } catch {
                BiscuitsLog.assistant.error("Memory ingestion failed: \(error.localizedDescription)")
            }
        }
    }

    private func processConversation(_ conversation: Conversation) async throws {
        let transcript = buildTranscript(conversation)
        guard !transcript.isEmpty else { return }

        // Step 1: Extract structured data from conversation via LLM
        let extraction = try await extractFromTranscript(transcript)

        // Step 2: Process extracted data
        try processEntities(extraction.entities, conversationID: conversation.id.uuidString)
        try processFacts(extraction.facts, conversationID: conversation.id.uuidString)
        try processPreferences(extraction.preferences, conversationID: conversation.id.uuidString)
        try processEvents(extraction.events, conversationID: conversation.id.uuidString)
        try processRelationships(extraction.relationships)

        // Log the ingestion
        eventStore?.log(AgentEvent(
            type: .memoryAccess,
            level: .debug,
            metadata: [
                "action": "ingestion",
                "entities": "\(extraction.entities.count)",
                "facts": "\(extraction.facts.count)",
                "preferences": "\(extraction.preferences.count)",
                "conversationID": conversation.id.uuidString
            ]
        ))
    }

    // MARK: - Transcript Builder

    private func buildTranscript(_ conversation: Conversation) -> String {
        conversation.messages.compactMap { msg -> String? in
            switch msg.role {
            case .user: return "User: \(msg.text)"
            case .assistant where !msg.text.isEmpty: return "Assistant: \(msg.text)"
            default: return nil
            }
        }.joined(separator: "\n")
    }

    // MARK: - Step 1: LLM Extraction

    private func extractFromTranscript(_ transcript: String) async throws -> ConversationExtraction {
        let settings = await MainActor.run { settingsStore.settings }
        guard settings.isModelConfigured else {
            return ConversationExtraction(entities: [], facts: [], preferences: [], events: [], relationships: [])
        }

        var credential = settings.apiKey.trimmedBiscuitsValue
        // For API-key auth, also check Keychain as fallback (key may not be in-memory if loaded from Keychain at launch)
        if credential.isEmpty && settings.authMethod == .apiKey && settings.modelProvider != .none && !settings.modelProvider.isLocal {
            credential = KeychainHelper.shared.loadAPIKey(for: settings.modelProvider.rawValue)?.trimmedBiscuitsValue ?? ""
        }
        // OAuth users: can't get token in a background detached task — skip ingestion silently
        if credential.isEmpty && settings.authMethod == .oauth {
            BiscuitsLog.assistant.debug("Memory ingestion skipped: OAuth auth cannot retrieve tokens off MainActor")
            return ConversationExtraction(entities: [], facts: [], preferences: [], events: [], relationships: [])
        }
        // Local providers (Ollama, LM Studio): proceed with empty credential — no auth needed

        let systemPrompt = """
        Extract structured information from this conversation transcript. Return ONLY valid JSON with this schema:
        {
          "entities": [{"name": "...", "type": "person|project|company|tool|place|topic|event|document", "attributes": {"key": "value"}}],
          "facts": [{"subject": "...", "fact": "...", "confidence": "high|medium|low"}],
          "preferences": [{"preference": "...", "isExplicit": true|false}],
          "events": [{"description": "...", "date": "YYYY-MM-DD or null", "participants": ["name"]}],
          "relationships": [{"from": "...", "to": "...", "type": "reportsTo|worksOn|worksAt|memberOf|manages|prefers|uses|mentions|knows|owns|relatedTo|partOf"}]
        }
        Only include information clearly present in the conversation. Do not hallucinate.
        If nothing relevant is found, return empty arrays.
        """

        let messages: [[String: Any]] = [
            ["role": "user", "content": "Extract information from this conversation:\n\n\(transcript)"]
        ]

        var request: URLRequest
        let body: [String: Any]

        if settings.modelProvider.usesAnthropicAPI {
            let url = URL(string: "\(settings.resolvedBaseURL)/v1/messages")!
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(credential, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = [
                "model": settings.resolvedModelName,
                "max_tokens": 2048,
                "system": systemPrompt,
                "messages": messages
            ]
        } else {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let url = URL(string: "\(base)/v1/chat/completions")!
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            body = [
                "model": settings.resolvedModelName,
                settings.openAIChatTokenParameterName: 2048,
                "messages": [["role": "system", "content": systemPrompt]] + messages
            ]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return ConversationExtraction(entities: [], facts: [], preferences: [], events: [], relationships: [])
        }

        // Parse the LLM response to get the JSON
        let responseText = try extractTextFromLLMResponse(data, settings: settings)
        return parseExtraction(responseText)
    }

    private func extractTextFromLLMResponse(_ data: Data, settings: BiscuitsSettings) throws -> String {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if settings.modelProvider.usesAnthropicAPI {
            if let content = json?["content"] as? [[String: Any]],
               let text = content.first?["text"] as? String { return text }
        } else {
            if let choices = json?["choices"] as? [[String: Any]],
               let message = choices.first?["message"] as? [String: Any],
               let text = message["content"] as? String { return text }
        }
        return "{}"
    }

    private func parseExtraction(_ text: String) -> ConversationExtraction {
        // Try to find JSON in the response (LLM might wrap it in markdown code blocks)
        var jsonString = text
        if let start = text.range(of: "{"), let end = text.range(of: "}", options: .backwards),
           start.lowerBound <= end.lowerBound {
            jsonString = String(text[start.lowerBound...end.lowerBound])
        }

        guard let data = jsonString.data(using: .utf8),
              let result = try? JSONDecoder().decode(ConversationExtraction.self, from: data) else {
            return ConversationExtraction(entities: [], facts: [], preferences: [], events: [], relationships: [])
        }
        return result
    }

    // MARK: - Step 2: Process Extracted Data

    private func processEntities(_ entities: [ExtractedEntity], conversationID: String) throws {
        for extracted in entities {
            let entityType = EntityType(rawValue: extracted.type) ?? .topic

            // Check for existing entity with similar name (dedup)
            let existing = try graph.findEntities(matching: extracted.name, type: entityType)
            if let match = existing.first {
                // Reinforce existing entity and merge new attributes
                try graph.reinforceEntity(id: match.id, mergeAttributes: extracted.attributes)
            } else {
                // Create new entity
                let entity = GraphEntity(
                    type: entityType,
                    name: extracted.name,
                    confidence: 0.8,
                    source: .documentExtraction,
                    attributes: extracted.attributes
                )
                try graph.saveEntity(entity)
                // Generate embedding for the entity
                try vectorStore.storeEmbedding(sourceID: entity.id, sourceType: "entity", text: "\(entity.name): \(extracted.attributes?.values.joined(separator: ", ") ?? "")")
            }
        }
    }

    private func processFacts(_ facts: [ExtractedFact], conversationID: String) throws {
        for fact in facts {
            let confidence: Double = switch fact.confidence {
            case "high": 0.9
            case "medium": 0.7
            default: 0.5
            }

            // Check for duplicate/similar existing memory
            let existing = try graph.memoriesRelatedTo(entityName: fact.subject, limit: 10)
            let isDuplicate = existing.contains { $0.content.lowercased().contains(fact.fact.lowercased().prefix(30)) }

            if !isDuplicate {
                let memory = MemoryRecord(
                    type: .semantic,
                    content: "\(fact.subject): \(fact.fact)",
                    confidence: confidence,
                    source: confidence > 0.85 ? .explicitStatement : .strongImplication,
                    conversationID: conversationID
                )
                try graph.saveMemory(memory)
                try vectorStore.storeEmbedding(sourceID: memory.id, sourceType: "memory", text: memory.content)
            }
        }
    }

    private func processPreferences(_ preferences: [ExtractedPreference], conversationID: String) throws {
        for pref in preferences {
            // Check for existing similar preference
            let searchResults = vectorStore.search(query: pref.preference, topK: 3, sourceType: "memory")
            let hasSimilar = searchResults.contains { $0.similarity > 0.85 }

            if !hasSimilar {
                let memory = MemoryRecord(
                    type: .procedural,
                    content: pref.preference,
                    confidence: pref.isExplicit ? 0.9 : 0.65,
                    source: pref.isExplicit ? .explicitStatement : .behaviorInference,
                    conversationID: conversationID
                )
                try graph.saveMemory(memory)
                try vectorStore.storeEmbedding(sourceID: memory.id, sourceType: "memory", text: memory.content)
            }
        }
    }

    private func processEvents(_ events: [ExtractedEvent], conversationID: String) throws {
        for event in events {
            let memory = MemoryRecord(
                type: .episodic,
                content: event.description,
                confidence: 0.85,
                source: .explicitStatement,
                conversationID: conversationID,
                metadata: event.date.map { ["date": $0] }
            )
            try graph.saveMemory(memory)
            try vectorStore.storeEmbedding(sourceID: memory.id, sourceType: "memory", text: memory.content)
        }
    }

    private func processRelationships(_ relationships: [ExtractedRelationship]) throws {
        for rel in relationships {
            let edgeType = EdgeType(rawValue: rel.type) ?? .relatedTo

            // Find entities by name
            let fromEntities = try graph.findEntities(matching: rel.from)
            let toEntities = try graph.findEntities(matching: rel.to)

            if let from = fromEntities.first, let to = toEntities.first {
                try graph.ensureEdge(from: from.id, to: to.id, type: edgeType)
            }
        }
    }

    // MARK: - Maintenance Tasks

    /// Run periodic maintenance: decay, consolidation, cleanup.
    func runMaintenance() async {
        do {
            // Archive fully decayed memories
            let archived = try graph.archiveDecayedMemories()
            if archived > 0 {
                BiscuitsLog.storage.info("Archived \(archived) decayed memories")
            }

            // Find consolidation candidates (episodic → semantic)
            let candidates = try graph.findConsolidationCandidates()
            for group in candidates {
                try consolidateEpisodes(group)
            }
        } catch {
            BiscuitsLog.storage.error("Memory maintenance failed: \(error.localizedDescription)")
        }
    }

    private func consolidateEpisodes(_ episodes: [MemoryRecord]) throws {
        guard episodes.count >= 3 else { return }

        // Create a semantic memory summarizing the pattern
        let contents = episodes.map(\.content).joined(separator: "; ")
        let summary = "Pattern detected from \(episodes.count) occurrences: \(String(contents.prefix(200)))"

        let consolidated = MemoryRecord(
            type: .semantic,
            content: summary,
            confidence: 0.75,
            source: .consolidation
        )
        try graph.saveMemory(consolidated)
        try vectorStore.storeEmbedding(sourceID: consolidated.id, sourceType: "memory", text: consolidated.content)
    }
}
