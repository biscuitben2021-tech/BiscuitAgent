import Foundation

extension ChatViewModel {
    // MARK: - Context Compaction Banner

    /// Forwarded by AppCoordinator after `ContextCompactor` finishes a
    /// compaction. We re-fetch the active conversation from the store so the
    /// `compactedHistory` field reflected in the UI is the canonical disk
    /// state, then publish `lastCompactionEvent` so ChatView can flash the
    /// banner in.
    func handleCompactionEvent(_ event: CompactionEvent) {
        lastCompactionEvent = event
        // Pull the freshly-compacted conversation from disk so messages +
        // compactedHistory match what the assistant service just wrote.
        let id = event.conversationID
        Task { [weak self] in
            guard let self else { return }
            if let conv = await self.conversationStore.load(id: id) {
                await MainActor.run {
                    if self.activeConversation?.id == conv.id {
                        self.activeConversation = conv
                    }
                    if let idx = self.conversations.firstIndex(where: { $0.id == conv.id }) {
                        self.conversations[idx] = conv
                    }
                }
            }
        }
    }

    /// Restore a previously compacted segment back into the live conversation.
    /// Wired to the "Restore" button inside the compaction banner's expand sheet.
    func restoreCompactedSegment(_ segment: CompactedSegment) {
        guard var conv = activeConversation else { return }
        let compactor = assistantService.contextCompactor
        Task { [weak self] in
            guard let self, let compactor else { return }
            let restored = await compactor.restore(segmentID: segment.id, in: &conv)
            await MainActor.run {
                if restored {
                    self.activeConversation = conv
                    self.inspectingCompactedSegment = nil
                    // Recompute session token total now that the verbatim turns
                    // are back in the conversation.
                    self.assistantService.recomputeSessionTokens(from: conv)
                }
            }
            try? await self.conversationStore.save(conv)
        }
    }
}
