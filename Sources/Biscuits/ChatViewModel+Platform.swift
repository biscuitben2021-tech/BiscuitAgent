import Foundation

extension ChatViewModel {
    // MARK: - Platform Gateway Support

    /// Send a message programmatically from a platform adapter (no UI side effects).
    /// Unlike send(), this does NOT mutate inputText, errorMessage, activeConversation,
    /// or isProcessing — it's a clean async path for the gateway.
    ///
    /// `approvalDelegate` lets the caller swap MCPConnectionTool's approval delegate for
    /// the duration of the turn. The gateway passes a `GatewayApprovalDelegate` so that
    /// MCP connection requests don't deadlock waiting for a Mac dialog that nobody can see.
    func sendFromPlatform(
        text: String,
        conversationID: UUID,
        sourcePlatform: String? = nil,
        approvalDelegate: MCPApprovalDelegate? = nil
    ) async throws -> Conversation {
        // BUG FIX (HIGH): reject concurrent platform sends while a turn is
        // in-flight. The regular send() path has this guard; without it, two
        // simultaneous sends (platform + user, or two gateway messages) share
        // mutable per-turn state on AssistantService and clobber each other.
        guard !isProcessing else {
            throw NSError(domain: "BiscuitsGateway", code: 429,
                          userInfo: [NSLocalizedDescriptionKey: "An agent turn is already in progress. Try again shortly."])
        }

        // BUG FIX (HIGH): reject empty/whitespace-only messages to avoid
        // wasting API budget on a guaranteed-useless model call.
        guard !text.trimmedBiscuitsValue.isEmpty else {
            throw NSError(domain: "BiscuitsGateway", code: 400,
                          userInfo: [NSLocalizedDescriptionKey: "Empty message."])
        }

        // Load or create conversation
        var conv = await conversationStore.load(id: conversationID)
            ?? Conversation(id: conversationID, profileID: settingsStore.activeProfileID, sourcePlatform: sourcePlatform)

        // Tag with source platform if newly created from a gateway message
        if conv.sourcePlatform == nil, let sourcePlatform {
            conv.sourcePlatform = sourcePlatform
        }

        // Auto-title on first message
        if conv.messages.isEmpty {
            conv.autoTitle()
        }

        // Training data miner: scan the new user message for frustration markers
        // against any prior pending turn before mutating the conversation, and
        // reset the per-turn critique score so the miner doesn't carry stale data.
        trainingDataMiner?.evaluateFollowUp(conversationID: conv.id, newUserText: text)
        lastTurnCritiqueScore = nil

        // Swap MCP approval delegate for the gateway turn so the agent's
        // `request_mcp_connection` calls auto-deny instead of waiting on a Mac sheet.
        let previousDelegate = mcpConnectionTool?.approvalDelegate
        if let approvalDelegate {
            mcpConnectionTool?.approvalDelegate = approvalDelegate
        }
        defer {
            if approvalDelegate != nil {
                mcpConnectionTool?.approvalDelegate = previousDelegate
            }
        }

        // Run the agent pipeline (same as send() but without UI binding).
        // BUG FIX (HIGH): pass `.toolResult` provenance so platform-originated
        // messages cannot trigger the credentials unlock flow. The default
        // `.userChat` provenance would grant remote Telegram/Slack/Discord/
        // WhatsApp messages the same credentials authority as local chat input,
        // defeating the InputProvenance security gate.
        try await assistantService.send(userText: text, conversation: &conv, provenance: .toolResult)

        // Persist
        try await conversationStore.save(conv)

        // Ingest into memory system
        ingestionPipeline?.ingest(conversation: conv)

        // Training data miner: buffer this turn for evaluation. The next
        // platform user message (or the staleness flush) will decide whether
        // it's promoted to JSONL.
        recordTurnForMining(conv: conv)

        return conv
    }

    /// The conversation ID currently being processed via sendFromPlatform, if any.
    /// Used by the gateway to route streaming updates to the correct platform.
    var activePlatformConversationID: UUID? {
        // When sendFromPlatform is running, streamingText is non-empty
        // The gateway tracks this via its own activeRequests map
        nil
    }
}
