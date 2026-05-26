import Foundation

// MARK: - Workflow Tracker
// Post-turn hook that records workflow patterns from completed conversations.
// Extracts the tool call sequence, builds or increments a WorkflowPattern,
// embeds the intent summary for future similarity matching, and triggers
// skill promotion when usage count reaches 3.

@MainActor
final class WorkflowTracker {
    private let patternStore: WorkflowPatternStore
    private let vectorStore: MemoryVectorStore?
    var promoter: WorkflowSkillPromoter?

    /// BUG FIX (HIGH): Guard against duplicate WorkflowPattern creation caused
    /// by reentrancy on @MainActor. Two concurrent `recordWorkflow` Tasks can
    /// both suspend on `findByHash`, both get empty results, and both `save` a
    /// new pattern with the same hash. This set tracks hashes with an in-flight
    /// find-or-create sequence so the second Task skips the create path.
    private var hashesInFlight: Set<String> = []

    init(patternStore: WorkflowPatternStore, vectorStore: MemoryVectorStore?) {
        self.patternStore = patternStore
        self.vectorStore = vectorStore
    }

    /// Called after each successful turn with the full conversation context.
    /// Extracts tool calls from the last turn and records the workflow.
    func recordWorkflow(conversation: Conversation, userText: String) async {
        // BUG FIX (HIGH): Skip recording entirely when the conversation touched
        // a credentials-gated tool. The raw `userText` was captured verbatim
        // into `promptExemplar`, `intentSummary`, and the vector embedding —
        // three on-disk persistence paths that bypass the redaction chain
        // the project guardrails documents for credentials-gated conversations. Same threat
        // model as fixes #98/#99/#150. Skipping is the cleanest fix.
        let conversationTouchedCredentials = conversation.messages.contains { msg in
            (msg.toolCalls ?? []).contains { call in
                AssistantToolRouter.isCredentialsGatedTool(call.name)
            }
        }
        guard !conversationTouchedCredentials else { return }

        // Extract tool calls from this turn's messages
        let toolSteps = extractToolSteps(from: conversation)

        // Skip pure Q&A — only record turns that involved tool calls
        guard !toolSteps.isEmpty else { return }

        let hash = WorkflowPattern.computeHash(toolSteps)

        // BUG FIX (HIGH): prevent duplicate pattern creation from reentrancy.
        // If another Task is already between findByHash and save for this hash,
        // skip this recording — the other Task will create the pattern.
        guard !hashesInFlight.contains(hash) else { return }
        hashesInFlight.insert(hash)
        defer { hashesInFlight.remove(hash) }

        // Check for existing pattern with the same tool sequence
        let existing = await patternStore.findByHash(hash)
        if let match = existing.first {
            // Increment existing pattern
            guard let updated = try? await patternStore.incrementUsage(id: match.id) else { return }
            BiscuitsLog.assistant.info("Workflow pattern '\(match.intentSummary)' used \(updated.usageCount) times")

            // Check if ready for skill promotion
            if updated.usageCount >= 3 {
                await promoter?.promoteIfReady(updated)
            }
            return
        }

        // Create new pattern
        let intentSummary = buildIntentSummary(userText: userText, toolSteps: toolSteps)
        let pattern = WorkflowPattern(
            intentSummary: intentSummary,
            promptExemplar: userText,
            toolSequence: toolSteps
        )

        do {
            try await patternStore.save(pattern)

            // Embed the intent summary for vector similarity matching
            if let vectorStore {
                try vectorStore.storeEmbedding(
                    sourceID: pattern.id,
                    sourceType: "workflow",
                    text: "\(intentSummary) \(userText)"
                )
            }
            BiscuitsLog.assistant.info("Recorded new workflow pattern: \(intentSummary)")
        } catch {
            BiscuitsLog.assistant.error("Failed to save workflow pattern: \(error)")
        }
    }

    // MARK: - Extraction

    /// Extract the tool call sequence from the last turn in the conversation.
    /// A "turn" is everything after the last user message.
    private func extractToolSteps(from conversation: Conversation) -> [WorkflowToolStep] {
        var steps: [WorkflowToolStep] = []
        var order = 0

        // Walk backwards from the end to find the last user message, then
        // collect all tool calls between it and the end.
        let messages = conversation.messages
        guard let lastUserIdx = messages.lastIndex(where: { $0.role == .user }) else { return [] }

        for i in (lastUserIdx + 1)..<messages.count {
            let msg = messages[i]
            guard let calls = msg.toolCalls else { continue }
            for call in calls {
                steps.append(WorkflowToolStep(
                    toolName: call.name,
                    description: describeToolCall(call),
                    order: order
                ))
                order += 1
            }
        }

        return steps
    }

    /// Build a human-readable description from a tool call.
    private func describeToolCall(_ call: ToolCall) -> String {
        let args = call.arguments.keys.sorted().joined(separator: ", ")
        return args.isEmpty ? call.name : "\(call.name)(\(args))"
    }

    /// Build a one-line intent summary from the user text and tool sequence.
    private func buildIntentSummary(userText: String, toolSteps: [WorkflowToolStep]) -> String {
        let toolNames = toolSteps.map(\.toolName).unique()
        let toolPart = toolNames.joined(separator: " + ")
        // Truncate the user text to keep the summary concise
        let promptPart = userText.prefix(80)
        return "\(promptPart) → \(toolPart)"
    }
}

// MARK: - AssistantServiceDelegate

extension WorkflowTracker: AssistantServiceDelegate {
    func assistantService(_ service: AssistantService, turnCompletedFor conversation: Conversation, userText: String) {
        Task { @MainActor in
            await self.recordWorkflow(conversation: conversation, userText: userText)
        }
    }
}

// MARK: - Array Extension

private extension Array where Element: Hashable {
    /// Returns unique elements preserving order.
    func unique() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
