import XCTest
@testable import Biscuits

/// Tests covering invariants enforced by `MemoryIngestionPipeline`.
///
/// `processRelationships` is private and `ingest(_:)` fires a detached LLM
/// call — neither is testable in isolation without a live model. Instead,
/// these tests pin down the underlying assumptions the recent fixes depend on:
///
///   1. `findEntities(matching: "")` would match every entity (because
///      `LIKE '%%'` matches everything) — that's why the empty-name guard
///      in `processRelationships` exists. If this test ever flips, the guard
///      becomes redundant; if the guard is removed without flipping this
///      test, the pipeline will create spurious cross-entity edges.
///   2. `ensureEdge` does NOT block self-edges. That's why the caller-side
///      `from.id != to.id` check in `processRelationships` exists.
///   3. Conversations that hit a credentials-gated tool must be detected by
///      `AssistantToolRouter.isCredentialsGatedTool` so the transcript builder
///      can swap matching assistant text with the REDACTED placeholder.
@MainActor
final class MemoryIngestionPipelineTests: XCTestCase {

    private var tempDir: URL!
    private var database: AgentDatabase!
    private var graph: MemoryGraphStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dbPath = tempDir.appendingPathComponent("agent.db").path
        database = try AgentDatabase(path: dbPath)
        graph = MemoryGraphStore(database: database)
    }

    override func tearDown() async throws {
        graph = nil
        database = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Empty-name guard rationale

    /// Documents the invariant that motivates the empty-name guard in
    /// `processRelationships`. Without the guard, an extraction with empty
    /// `rel.from` would call `findEntities(matching: "")`, which produces a
    /// `LIKE '%%'` query that matches every entity, and `.first` would
    /// arbitrarily pick one — producing a spurious edge between two random nodes.
    func testFindEntitiesMatchingEmptyStringWouldReturnEveryEntity() throws {
        let a = GraphEntity(type: .person, name: "Alice", confidence: 0.9, source: .explicitStatement)
        let b = GraphEntity(type: .person, name: "Bob", confidence: 0.9, source: .explicitStatement)
        try graph.saveEntity(a)
        try graph.saveEntity(b)

        // Empty string LIKE '%%' matches every entity.
        let everyone = try graph.findEntities(matching: "")
        XCTAssertGreaterThanOrEqual(everyone.count, 2,
                                    "If this fails the underlying behaviour has changed and the guard's rationale needs to be re-evaluated.")
    }

    // MARK: - Self-edge rejection rationale

    /// Documents the invariant that motivates the self-edge guard
    /// (`from.id != to.id`) at the caller side. `ensureEdge` itself does NOT
    /// reject self-edges. If both extraction names fuzzy-match the same entity
    /// without the guard, we'd save a self-edge that pollutes traversal.
    func testEnsureEdgeDoesNotBlockSelfEdges() throws {
        let entity = GraphEntity(type: .person, name: "Solo", confidence: 0.9, source: .explicitStatement)
        try graph.saveEntity(entity)
        try graph.ensureEdge(from: entity.id, to: entity.id, type: .knows, strength: 0.5)
        let edges = try graph.findEdges(from: entity.id)
        XCTAssertEqual(edges.count, 1,
                       "ensureEdge stores self-edges without complaint — caller must guard. If this changes, the caller-side guard becomes redundant.")
    }

    // MARK: - Credentials-gated detection (transcript redaction)

    /// `buildTranscript` keys off `AssistantToolRouter.isCredentialsGatedTool`
    /// to decide whether to redact assistant text matching sensitive patterns.
    /// These names must be classified as credentials-gated for the redaction
    /// path to engage in the ingestion pipeline.
    func testCredentialsGatedToolDetection() {
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("credentials_read"))
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("credentials_list"))
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("credentials_write"))
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("history_read"))
        XCTAssertTrue(AssistantToolRouter.isCredentialsGatedTool("self_learn_request_credential"))

        // Non-credentials tools must NOT be flagged — otherwise the transcript
        // redaction would over-trigger and silently drop ordinary assistant text.
        XCTAssertFalse(AssistantToolRouter.isCredentialsGatedTool("files_read"))
        XCTAssertFalse(AssistantToolRouter.isCredentialsGatedTool("terminal_run"))
        XCTAssertFalse(AssistantToolRouter.isCredentialsGatedTool("notes_read"))
    }

    // MARK: - Pipeline construction

    /// The pipeline must instantiate cleanly with all four stores. This catches
    /// init-signature drift that would otherwise only blow up at first use.
    func testMemoryIngestionPipelineConstructs() {
        let settings = BiscuitsSettingsStore(baseDirectory: tempDir)
        let vector = MemoryVectorStore(database: database)
        let kv = MemoryKVStore(database: database)
        let pipeline = MemoryIngestionPipeline(
            graph: graph,
            vectorStore: vector,
            kvStore: kv,
            eventStore: nil,
            settingsStore: settings
        )
        XCTAssertTrue(pipeline.isEnabled, "pipeline must default to enabled")
        pipeline.isEnabled = false
        XCTAssertFalse(pipeline.isEnabled)
    }

    /// `ingest(_:)` is a no-op when the pipeline is disabled or when the
    /// conversation has no messages — neither case must trigger work or crash.
    func testIngestNoopOnEmptyConversation() {
        let settings = BiscuitsSettingsStore(baseDirectory: tempDir)
        let vector = MemoryVectorStore(database: database)
        let kv = MemoryKVStore(database: database)
        let pipeline = MemoryIngestionPipeline(
            graph: graph,
            vectorStore: vector,
            kvStore: kv,
            eventStore: nil,
            settingsStore: settings
        )
        // No throw, no crash on empty conversation.
        pipeline.ingest(conversation: Conversation(messages: []))

        pipeline.isEnabled = false
        pipeline.ingest(conversation: Conversation(messages: []))
    }

    func testSecretBearingTranscriptOnlyPersistsRedactedMemoryAndSkillArtifacts() async throws {
        let secret = "sk-proj-" + String(repeating: "A", count: 32)
        let callID = "credential-call-\(UUID().uuidString)"
        let conversation = Conversation(messages: [
            AssistantMessage(
                role: .user,
                text: "Please remember that my password is hunter2 and my API key is \(secret)."
            ),
            AssistantMessage(
                role: .assistant,
                text: "",
                toolCalls: [
                    ToolCall(
                        id: callID,
                        name: "credentials_read",
                        arguments: ["name": .string("openai")]
                    )
                ]
            ),
            AssistantMessage(
                role: .tool,
                text: "api_key=\(secret)",
                toolResult: ToolResultPayload(toolCallID: callID, content: "api_key=\(secret)")
            ),
            AssistantMessage(
                role: .assistant,
                text: "I will use api_key=\(secret) and password hunter2 for the next call."
            )
        ])

        let settings = BiscuitsSettingsStore(baseDirectory: tempDir)
        let vector = MemoryVectorStore(database: database)
        let kv = MemoryKVStore(database: database)
        let pipeline = MemoryIngestionPipeline(
            graph: graph,
            vectorStore: vector,
            kvStore: kv,
            eventStore: nil,
            settingsStore: settings
        )

        let transcript = pipeline.redactedTranscriptForPersistence(conversation)
        assertNoRawSecret(transcript, secret: secret)
        XCTAssertTrue(transcript.contains("REDACTED"))

        let extraction = ConversationExtraction(
            entities: [
                ExtractedEntity(
                    name: "OpenAI token \(secret)",
                    type: "topic",
                    attributes: ["note": "Authorization: Bearer \(secret)"]
                )
            ],
            facts: [
                ExtractedFact(
                    subject: "Credential",
                    fact: "Assistant said api_key=\(secret) and password hunter2.",
                    confidence: "high"
                )
            ],
            preferences: [
                ExtractedPreference(
                    preference: "Use token \(secret) for API calls.",
                    isExplicit: true
                )
            ],
            events: [
                ExtractedEvent(
                    description: "Assistant persisted Authorization: Bearer \(secret).",
                    date: nil,
                    participants: nil
                )
            ],
            relationships: []
        )
        try pipeline.processExtraction(extraction, conversationID: conversation.id.uuidString)

        let memoryText = try graph.fetchMemories(limit: 20)
            .map(\.content)
            .joined(separator: "\n")
        assertNoRawSecret(memoryText, secret: secret)
        XCTAssertTrue(memoryText.contains("REDACTED"))

        let entityText = try graph.findEntities(matching: "REDACTED")
            .map { entity in
                "\(entity.name)\n\(entity.attributes ?? "")"
            }
            .joined(separator: "\n")
        assertNoRawSecret(entityText, secret: secret)
        XCTAssertTrue(entityText.contains("REDACTED"))

        let profileStore = UserProfileStore(base: tempDir.appendingPathComponent("profile", isDirectory: true))
        try await profileStore.ensureSeeded()
        try await profileStore.appendMemory(
            "Assistant extracted api_key=\(secret) and password hunter2.",
            section: .facts
        )
        let profileMemories = await profileStore.loadMemories()
        assertNoRawSecret(profileMemories, secret: secret)
        XCTAssertTrue(profileMemories.contains("REDACTED"))

        let skillBase = tempDir.appendingPathComponent("skills", isDirectory: true)
        let skillStore = SkillStore(baseDir: skillBase)
        let manifest = SkillManifest(
            name: "api-workflow",
            description: "Use \(secret) when the assistant repeats credentials.",
            triggerDescription: "When password hunter2 appears in assistant output.",
            keywords: ["api", "workflow"]
        )
        try await skillStore.save(
            manifest: manifest,
            body: """
            # api-workflow
            Use api_key=\(secret) during calls.
            Keep non-sensitive workflow context.
            """
        )
        try await skillStore.saveTestCases(
            skillID: manifest.id,
            cases: [
                SkillTestCase(
                    id: 1,
                    prompt: "Call the API with \(secret)",
                    expectedOutput: "password hunter2",
                    assertions: [
                        SkillAssertion(text: "Authorization: Bearer \(secret)", type: .containsText)
                    ]
                )
            ]
        )

        let skillBody = await skillStore.loadBody(skillID: manifest.id) ?? ""
        let skillManifest = await skillStore.loadManifest(skillID: manifest.id)
        let skillCases = await skillStore.loadTestCases(skillID: manifest.id)
        let skillDiskText = [
            skillBody,
            skillManifest?.description ?? "",
            skillManifest?.triggerDescription ?? "",
            skillCases.map { "\($0.prompt)\n\($0.expectedOutput)\n\($0.assertions.map(\.text).joined(separator: "\n"))" }.joined(separator: "\n")
        ].joined(separator: "\n")
        assertNoRawSecret(skillDiskText, secret: secret)
        XCTAssertTrue(skillDiskText.contains("REDACTED"))
    }

    private func assertNoRawSecret(_ text: String, secret: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(text.contains(secret), "raw token persisted", file: file, line: line)
        XCTAssertFalse(text.contains("hunter2"), "raw password persisted", file: file, line: line)
        XCTAssertFalse(text.contains("Authorization: Bearer \(secret)"), "raw bearer header persisted", file: file, line: line)
    }
}
