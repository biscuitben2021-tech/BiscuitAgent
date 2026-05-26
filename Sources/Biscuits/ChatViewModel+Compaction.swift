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
        guard let activeSnapshot = activeConversation else { return }
        let compactor = assistantService.contextCompactor
        let convID = activeSnapshot.id
        Task { [weak self, initialConv = activeSnapshot] in
            guard let self, let compactor else { return }
            var conv = initialConv
            let restored = await compactor.restore(segmentID: segment.id, in: &conv)
            await MainActor.run {
                if restored {
                    // Re-check that the user is still viewing this conversation
                    // before clobbering activeConversation — they may have
                    // navigated away during the async restore.
                    if self.activeConversation?.id == convID {
                        self.activeConversation = conv
                    }
                    self.inspectingCompactedSegment = nil
                    self.assistantService.recomputeSessionTokens(from: conv)
                }
            }
            // BUG FIX (HIGH): only save when restore actually succeeded, and
            // re-read the LATEST activeConversation so we don't overwrite
            // in-flight streaming messages with a stale click-time snapshot.
            if restored {
                // Merge restored compactedHistory into whatever the live
                // conversation currently holds (which may have new messages
                // appended by streaming since the restore started).
                let toSave: Conversation
                if let live = self.activeConversation, live.id == convID {
                    toSave = live
                } else {
                    toSave = conv
                }
                try? await self.conversationStore.save(toSave)
            }
        }
    }
}
