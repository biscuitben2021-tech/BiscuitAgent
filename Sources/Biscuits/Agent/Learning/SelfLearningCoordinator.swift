import Foundation

// MARK: - Self-Learning Coordinator
//
// Phase 7 of the Self-Learning Loop. Single entry point that orchestrates the
// entire SLL cycle. Registered in AppCoordinator like other subsystems.
//
// Conforms to AssistantServiceDelegate so it receives post-turn hooks.
// All learning runs async after the task completes -- never blocks the user.
//
// The loop (runs automatically after every task):
//   1. DETECT  -- Should we learn from this task? (SelfLearningTrigger)
//   2. MONITOR -- Record metrics for skills that were used (SkillHealthMonitor)
//   3. EVOLVE  -- FIX broken skills or CAPTURE new ones (SkillEvolver / SkillReflector)
//   4. VALIDATE -- Only persist if it passes the gate (SkillValidator)
//   5. INJECT  -- Update backtrack lessons in system prompt

@MainActor
final class SelfLearningCoordinator: ObservableObject {
    let trigger: SelfLearningTrigger
    let reflector: SkillReflector
    let validator: SkillValidator
    let retriever: SkillRetriever
    let evolver: SkillEvolver
    let healthMonitor: SkillHealthMonitor
    private let skillStore: SkillStore
    private let skillEngine: SkillEngine?
    private let lessonsStore: BacktrackLessonsStore
    private let vectorStore: MemoryVectorStore?

    /// Whether the SLL is currently processing a learning cycle.
    @Published private(set) var isLearning: Bool = false
    /// Last learning activity description for UI display.
    @Published private(set) var lastActivity: String = ""
    /// Total skills captured by the SLL across all sessions.
    @Published private(set) var totalSkillsCaptured: Int = 0

    init(trigger: SelfLearningTrigger,
         reflector: SkillReflector,
         validator: SkillValidator,
         retriever: SkillRetriever,
         evolver: SkillEvolver,
         healthMonitor: SkillHealthMonitor,
         skillStore: SkillStore,
         skillEngine: SkillEngine?,
         lessonsStore: BacktrackLessonsStore,
         vectorStore: MemoryVectorStore?) {
        self.trigger = trigger
        self.reflector = reflector
        self.validator = validator
        self.retriever = retriever
        self.evolver = evolver
        self.healthMonitor = healthMonitor
        self.skillStore = skillStore
        self.skillEngine = skillEngine
        self.lessonsStore = lessonsStore
        self.vectorStore = vectorStore

        // Wire health monitor callbacks
        healthMonitor.onDegradationDetected = { [weak self] skillID, context in
            _ = await self?.evolver.fix(skillID: skillID, failureContext: context, executionTrace: [])
        }

        // Initialize catalog
        Task {
            let catalog = await retriever.buildCatalog()
            if !catalog.isEmpty {
                SystemPromptBuilder.setSkillCatalogBlock(catalog)
            }
            // Run initial health check
            await healthMonitor.runHealthCheck()
        }
    }

    // MARK: - Post-Task Hook (called by AssistantService delegate)

    /// Called after every tool loop completes. Runs the full SLL cycle asynchronously.
    func onTaskCompleted(
        conversation: [AssistantMessage],
        toolCalls: [ToolCallRecord],
        outcome: TaskOutcome,
        skillsUsed: [UUID]
    ) {
        // Run in background -- never block the user's next message
        Task.detached { @MainActor [weak self] in
            guard let self else { return }
            self.isLearning = true
            defer { self.isLearning = false }

            await self.runLearningCycle(
                conversation: conversation,
                toolCalls: toolCalls,
                outcome: outcome,
                skillsUsed: skillsUsed
            )
        }
    }

    // MARK: - Learning Cycle

    private func runLearningCycle(
        conversation: [AssistantMessage],
        toolCalls: [ToolCallRecord],
        outcome: TaskOutcome,
        skillsUsed: [UUID]
    ) async {
        // STEP 1: DETECT -- Should we learn from this task?
        guard let decision = trigger.evaluate(
            conversation: conversation,
            toolCalls: toolCalls,
            taskOutcome: outcome
        ) else { return }

        let signalNames = decision.signals.map(\.rawValue).joined(separator: ", ")
        BiscuitsLog.learning.info("SLL triggers fired: \(signalNames)")
        lastActivity = "Triggers: \(signalNames)"

        // STEP 2: MONITOR -- Record metrics for skills that were used
        for skillID in skillsUsed {
            healthMonitor.recordApplication(skillID: skillID, outcome: outcome)
        }

        // STEP 3: EVOLVE or AUTHOR -- Based on outcome + skill involvement
        if outcome == .failure, let failedSkillID = skillsUsed.first {
            // Task failed with a skill -- try to FIX the skill
            lastActivity = "Fixing degraded skill..."
            if let fixed = await evolver.fix(
                skillID: failedSkillID,
                failureContext: extractFailureContext(conversation),
                executionTrace: toolCalls
            ) {
                lastActivity = "Fixed: \(fixed.name) v\(fixed.version)"
                retriever.invalidateCatalog()
                await rebuildCatalog()
            }
        } else if outcome == .success {
            // Task succeeded -- check if we should CAPTURE a new skill
            lastActivity = "Reflecting on task..."
            let candidate = await reflector.reflect(
                decision: decision,
                conversationContext: buildTranscript(conversation)
            )

            if let candidate {
                // STEP 4: VALIDATE -- Only persist if it passes the gate
                lastActivity = "Validating candidate: \(candidate.manifest.name)"
                let result = await validator.validate(candidate)

                switch result {
                case .approved(let manifest, let body):
                    await persistSkill(manifest: manifest, body: body, testCases: candidate.testCases)
                    lastActivity = "Captured: \(manifest.name)"
                    totalSkillsCaptured += 1

                case .needsRevision(let feedback):
                    // One retry with feedback
                    lastActivity = "Revising: \(candidate.manifest.name)"
                    if let revised = await reflector.revise(candidate, feedback: feedback) {
                        let retryResult = await validator.validate(revised)
                        if case .approved(let m, let b) = retryResult {
                            await persistSkill(manifest: m, body: b, testCases: revised.testCases)
                            lastActivity = "Captured (revised): \(m.name)"
                            totalSkillsCaptured += 1
                        }
                    }

                case .rejected(let reason):
                    BiscuitsLog.learning.info("Skill rejected: \(reason)")
                    lastActivity = "Rejected: \(reason.prefix(50))"
                }
            }
        }

        // STEP 5: Inject backtrack lessons into next system prompt
        let recentLessons = lessonsStore.recentLessons(limit: 5)
        if !recentLessons.isEmpty {
            let block = recentLessons.map { "- \($0.body)" }.joined(separator: "\n")
            SystemPromptBuilder.setLessonsBlock(block)
        }
    }

    // MARK: - Skill Persistence

    private func persistSkill(manifest: SkillManifest, body: String, testCases: [SkillTestCase]) async {
        do {
            try await skillStore.save(manifest: manifest, body: body)

            if !testCases.isEmpty {
                try await skillStore.saveTestCases(skillID: manifest.id, cases: testCases)
            }

            await skillEngine?.deploySkill(manifest: manifest)

            // Embed in vector store for future semantic retrieval
            if let vectorStore {
                let embeddingText = "\(manifest.triggerDescription) \(manifest.description)"
                try? vectorStore.storeEmbedding(sourceID: manifest.id, sourceType: "skill", text: embeddingText)
            }

            retriever.invalidateCatalog()
            await rebuildCatalog()

            BiscuitsLog.learning.info("Skill captured and deployed: \(manifest.name) v\(manifest.version)")
        } catch {
            BiscuitsLog.learning.error("Failed to persist skill: \(error.localizedDescription)")
        }
    }

    private func rebuildCatalog() async {
        let catalog = await retriever.buildCatalog()
        SystemPromptBuilder.setSkillCatalogBlock(catalog)
    }

    // MARK: - Retrieval (called per-message by AssistantService)

    /// Retrieve and inject relevant skills for the current user message.
    func retrieveSkillsForMessage(_ message: String) async {
        let result = await retriever.retrieveForMessage(message)

        // Update static catalog
        SystemPromptBuilder.setSkillCatalogBlock(result.catalogBlock)

        // Update dynamic top-skill block
        SystemPromptBuilder.setTopSkillBlock(result.topSkillBlock)

        if let similarity = result.retrievalMetadata.topSimilarity, similarity > 0 {
            BiscuitsLog.learning.info("Skill retrieval: top match similarity \(String(format: "%.2f", similarity)), \(result.retrievalMetadata.matchCount) matches")
        }
    }

    // MARK: - Helpers

    private func extractFailureContext(_ conversation: [AssistantMessage]) -> String {
        // Extract the last few messages that indicate failure
        let relevant = conversation.suffix(6)
        return relevant.map { msg in
            let role = msg.role == .user ? "User" : (msg.role == .assistant ? "Assistant" : "Tool")
            return "[\(role)] \(msg.text.prefix(200))"
        }.joined(separator: "\n")
    }

    private func buildTranscript(_ conversation: [AssistantMessage]) -> String {
        conversation.suffix(10).map { msg in
            let role = msg.role == .user ? "User" : (msg.role == .assistant ? "Assistant" : "Tool")
            return "[\(role)] \(msg.text.prefix(300))"
        }.joined(separator: "\n")
    }
}

// MARK: - AssistantServiceDelegate

extension SelfLearningCoordinator: AssistantServiceDelegate {
    func assistantService(_ service: AssistantService, turnCompletedFor conversation: Conversation, userText: String) {
        // Extract tool calls from the conversation for the current turn
        let toolCalls = extractToolCalls(from: conversation)
        let outcome = determineOutcome(from: conversation)

        onTaskCompleted(
            conversation: conversation.messages,
            toolCalls: toolCalls,
            outcome: outcome,
            skillsUsed: []  // TODO: track skills used per turn in AssistantService
        )
    }

    private func extractToolCalls(from conversation: Conversation) -> [ToolCallRecord] {
        var records: [ToolCallRecord] = []

        // Walk backwards from the end to find the last user message, then
        // collect all tool calls between it and the end.
        let messages = conversation.messages
        guard let lastUserIdx = messages.lastIndex(where: { $0.role == .user }) else { return [] }

        for i in (lastUserIdx + 1)..<messages.count {
            let msg = messages[i]
            if let calls = msg.toolCalls {
                for call in calls {
                    let argsStr = call.arguments.reduce(into: [String: String]()) { dict, pair in
                        dict[pair.key] = pair.value.stringValue ?? ""
                    }
                    records.append(ToolCallRecord(
                        toolName: call.name,
                        arguments: argsStr,
                        output: "",
                        isError: false,
                        durationMs: 0,
                        timestamp: msg.timestamp
                    ))
                }
            }
            // Check for error markers in tool results
            if msg.role == .tool, let result = msg.toolResult, result.isError {
                if let last = records.last {
                    records[records.count - 1] = ToolCallRecord(
                        toolName: last.toolName,
                        arguments: last.arguments,
                        output: msg.text.prefix(200).description,
                        isError: true,
                        durationMs: last.durationMs,
                        timestamp: last.timestamp
                    )
                }
            }
        }

        return records
    }

    private func determineOutcome(from conversation: Conversation) -> TaskOutcome {
        let messages = conversation.messages
        // Check the last few messages for error indicators
        let lastMessages = messages.suffix(3)

        let hasError = lastMessages.contains { msg in
            if msg.role == .tool, let result = msg.toolResult, result.isError { return true }
            if msg.role == .system && msg.text.contains("error") { return true }
            return false
        }

        let hasSuccess = lastMessages.contains { msg in
            msg.role == .assistant && !msg.text.isEmpty && msg.toolCalls == nil
        }

        if hasError && !hasSuccess { return .failure }
        if hasError && hasSuccess { return .partial }
        return .success
    }
}
