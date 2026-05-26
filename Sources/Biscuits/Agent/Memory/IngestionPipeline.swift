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
        try processExtraction(extraction, conversationID: conversation.id.uuidString)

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

    func redactedTranscriptForPersistence(_ conversation: Conversation) -> String {
        buildTranscript(conversation)
    }

    private func buildTranscript(_ conversation: Conversation) -> String {
        // Compute conversation-level credentials-gating signal once. If any
        // tool call in the conversation hit a credentials-gated tool, the
        // assistant's NL replies after that call may echo or paraphrase the
        // decrypted secret material. We redact assistant text that matches any
        // sensitive pattern, mirroring SelfLearningCoordinator.renderMessageTextRedacted
        // from fix #157 and ContextCompactor.renderTranscript from fix #160.
        let conversationTouchedCredentials = conversation.messages.contains { msg in
            (msg.toolCalls ?? []).contains { call in
                AssistantToolRouter.isCredentialsGatedTool(call.name)
            }
        }

        return conversation.messages.compactMap { msg -> String? in
            switch msg.role {
            case .user:
                let text = conversationTouchedCredentials
                    ? Redactor.scrubOrRedactSensitiveText(
                        msg.text,
                        replacement: "[REDACTED — user message echoed before credentials-gated tool call]"
                    )
                    : Redactor.scrub(msg.text)
                return "User: \(text)"
            case .assistant where !msg.text.isEmpty:
                let text = conversationTouchedCredentials
                    ? Redactor.scrubOrRedactSensitiveText(
                        msg.text,
                        replacement: "[REDACTED — assistant text echoed after credentials-gated tool call]"
                    )
                    : Redactor.scrub(msg.text)
                return "Assistant: \(text)"
            default:
                return nil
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
            credential = CredentialStore.shared.loadAPIKey(for: settings.modelProvider.rawValue)?.trimmedBiscuitsValue ?? ""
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
            // BUG FIX: previously `URL(string: ...)!`. `resolvedBaseURL` is
            // user-supplied; a garbage value crashes the whole memory pipeline
            // (and every other subsystem that calls it). Throw cleanly so the
            // caller can fall back to an empty extraction.
            guard !settings.resolvedBaseURL.isEmpty,
                  let url = URL(string: "\(settings.resolvedBaseURL)/v1/messages") else {
                throw AssistantServiceError.apiError("No Anthropic API endpoint configured.")
            }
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
            // BUG FIX: same crash class as the Anthropic branch above.
            guard !base.isEmpty,
                  let url = URL(string: "\(base)/v1/chat/completions") else {
                throw AssistantServiceError.apiError("No OpenAI API endpoint configured.")
            }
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

        // SSRF: settings-derived host (LLM provider URL). See audit table in
        // SSRFGuardedFetcher.swift.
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
            // BUG FIX (HIGH): Walk the content array and pick the first block
            // with `type == "text"`. When extended thinking is enabled,
            // `content.first` is a thinking block whose payload key is
            // `thinking`, not `text` — so `content.first?["text"]` returns nil
            // and the function falls through to "{}". Anthropic guarantees at
            // least one text block when `stop_reason != tool_use`.
            if let content = json?["content"] as? [[String: Any]],
               let textBlock = content.first(where: { ($0["type"] as? String) == "text" }),
               let text = textBlock["text"] as? String { return text }
        } else {
            if let choices = json?["choices"] as? [[String: Any]],
               let message = choices.first?["message"] as? [String: Any],
               let text = message["content"] as? String { return text }
        }
        return "{}"
    }

    private func parseExtraction(_ text: String) -> ConversationExtraction {
        let empty = ConversationExtraction(entities: [], facts: [], preferences: [], events: [], relationships: [])

        // BUG FIX (MED-1): the previous brace-balance scan picked the FIRST
        // `{` and the LAST `}`, which for text like
        //   "Sure! Here is JSON {foo}. And another {bar} too."
        // captures the noise between them as a guaranteed parse failure.
        // Try the whole text first (fast path for clean LLM JSON), then
        // fall back to the brace-balance slice with a closed/open-range
        // correctness fix (`upperBound`, not `lowerBound`, for the right
        // end so the final `}` is included).
        if let data = text.data(using: .utf8),
           let result = try? JSONDecoder().decode(ConversationExtraction.self, from: data) {
            return result
        }

        guard let start = text.range(of: "{"),
              let end = text.range(of: "}", options: .backwards),
              start.lowerBound <= end.lowerBound else {
            return empty
        }
        let sliced = String(text[start.lowerBound..<end.upperBound])
        guard let data = sliced.data(using: .utf8),
              let result = try? JSONDecoder().decode(ConversationExtraction.self, from: data) else {
            return empty
        }
        return result
    }

    // MARK: - Step 2: Process Extracted Data

    func processExtraction(_ extraction: ConversationExtraction, conversationID: String) throws {
        try processEntities(extraction.entities, conversationID: conversationID)
        try processFacts(extraction.facts, conversationID: conversationID)
        try processPreferences(extraction.preferences, conversationID: conversationID)
        try processEvents(extraction.events, conversationID: conversationID)
        try processRelationships(extraction.relationships)
    }

    private func processEntities(_ entities: [ExtractedEntity], conversationID: String) throws {
        for extracted in entities {
            // BUG FIX (HIGH): guard against empty entity names. An empty name
            // makes findEntities(matching:) produce `LIKE '%%'` which matches
            // every entity — `.first` would then reinforce an arbitrary unrelated
            // entity. Same guard as processRelationships already has.
            let name = Self.scrubExtractedText(
                extracted.name,
                replacement: "[REDACTED — possible secret in memory entity]"
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let attributes = Self.scrubAttributes(extracted.attributes)

            let entityType = EntityType(rawValue: extracted.type) ?? .topic

            // Check for existing entity with similar name (dedup)
            // BUG FIX (HIGH): findEntities uses fuzzy LIKE substring matching.
            // For writes we need exact-name attribution — the same fix already
            // applied in processRelationships. Filter to case-insensitive exact
            // matches before reinforcing.
            let existing = try graph.findEntities(matching: name, type: entityType)
                .filter { $0.name.compare(name, options: .caseInsensitive) == .orderedSame }
            if let match = existing.first {
                // Reinforce existing entity and merge new attributes
                try graph.reinforceEntity(id: match.id, mergeAttributes: extracted.attributes)
            } else {
                // Create new entity
                let entity = GraphEntity(
                    type: entityType,
                    name: name,
                    confidence: 0.8,
                    source: .documentExtraction,
                    attributes: attributes
                )
                try graph.saveEntity(entity)
                // Generate embedding for the entity
                let attrText = attributes?.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ", ") ?? ""
                try vectorStore.storeEmbedding(sourceID: entity.id, sourceType: "entity", text: "\(entity.name): \(attrText)")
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
            let subject = Self.scrubExtractedText(
                fact.subject,
                replacement: "[REDACTED — possible secret in memory fact subject]"
            )
            let factText = Self.scrubExtractedText(
                fact.fact,
                replacement: "[REDACTED — possible secret in memory fact]"
            )
            guard !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !factText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            let existing = try graph.memoriesRelatedTo(entityName: subject, limit: 10)
            let isDuplicate = existing.contains { $0.content.lowercased().contains(factText.lowercased().prefix(30)) }

            if !isDuplicate {
                let memory = MemoryRecord(
                    type: .semantic,
                    content: "\(subject): \(factText)",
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
            let preference = Self.scrubExtractedText(
                pref.preference,
                replacement: "[REDACTED — possible secret in memory preference]"
            )
            guard !preference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            // Check for existing similar preference
            let searchResults = vectorStore.search(query: preference, topK: 3, sourceType: "memory")
            let hasSimilar = searchResults.contains { $0.similarity > 0.85 }

            if !hasSimilar {
                let memory = MemoryRecord(
                    type: .procedural,
                    content: preference,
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
            let description = Self.scrubExtractedText(
                event.description,
                replacement: "[REDACTED — possible secret in memory event]"
            )
            guard !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let memory = MemoryRecord(
                type: .episodic,
                content: description,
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

            // BUG FIX: guard against empty entity names. An empty `rel.from`
            // (or `rel.to`) would make `findEntities(matching:)` produce a
            // `LIKE '%%'` query that matches every entity — `.first` would
            // then pick an arbitrary unrelated entity and we'd create a
            // spurious relationship between two random nodes. Also guards
            // against self-edges, which the dedup in `ensureEdge` does not
            // catch and which pollute the graph for traversal.
            let fromName = Self.scrubExtractedText(
                rel.from,
                replacement: "[REDACTED — possible secret in memory relationship]"
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let toName = Self.scrubExtractedText(
                rel.to,
                replacement: "[REDACTED — possible secret in memory relationship]"
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fromName.isEmpty, !toName.isEmpty else { continue }

            // Find entities by name
            // BUG FIX (LOW-4): `findEntities(matching:)` uses fuzzy SQL LIKE.
            // For input "John" the substring match returns BOTH "John Smith"
            // and "John Doe"; `.first` is arbitrary and a relationship
            // would land between two unrelated entities sharing a substring.
            // For writes we want PRECISE attribution — fuzzy retrieval is
            // fine for read paths but spurious relationships pollute the
            // graph for traversal. Filter to exact-name matches before
            // creating the edge.
            let fromEntities = try graph.findEntities(matching: fromName)
                .filter { $0.name.compare(fromName, options: .caseInsensitive) == .orderedSame }
            let toEntities = try graph.findEntities(matching: toName)
                .filter { $0.name.compare(toName, options: .caseInsensitive) == .orderedSame }

            if let from = fromEntities.first, let to = toEntities.first, from.id != to.id {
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

    private static func scrubExtractedText(_ text: String, replacement: String) -> String {
        Redactor.scrubOrRedactSensitiveText(
            text.trimmingCharacters(in: .whitespacesAndNewlines),
            replacement: replacement
        )
    }

    private static func scrubAttributes(_ attributes: [String: String]?) -> [String: String]? {
        attributes?.mapValues {
            scrubExtractedText(
                $0,
                replacement: "[REDACTED — possible secret in memory entity attribute]"
            )
        }
    }
}
