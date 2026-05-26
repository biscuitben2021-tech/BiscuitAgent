import Foundation

extension ChatViewModel {
    // MARK: - Search

    /// Run the FTS5-backed conversation search. The view debounces typing then
    /// calls this; an empty query short-circuits to clearing results so the
    /// sidebar instantly returns to the conversation list.
    func runSearch() {
        let q = searchQuery.trimmedBiscuitsValue
        guard !q.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }
        isSearching = true
        Task { [weak self] in
            guard let self else { return }
            let hits = await self.conversationStore.search(query: q, limit: 50)
            await MainActor.run {
                // BUG FIX: also clear `isSearching` on the "user typed past
                // this query" path. Without this, a fast typist who outruns
                // the in-flight query leaves `isSearching = true` forever
                // (the spinner never disappears) because the guard below
                // skipped BOTH writes. Now we always clear isSearching once
                // the in-flight query for the *current* field text resolves;
                // a stale result still skips the searchResults write.
                let currentMatches = self.searchQuery.trimmedBiscuitsValue == q
                if currentMatches {
                    self.searchResults = hits
                    self.isSearching = false
                } else if self.searchQuery.trimmedBiscuitsValue.isEmpty {
                    // User cleared the field while the query was in flight —
                    // drop the spinner so the sidebar is consistent.
                    self.isSearching = false
                }
                // Otherwise: user typed a newer query; the next runSearch()
                // call will manage `isSearching` for that one.
            }
        }
    }

    /// Hits grouped by conversation, ordered by best (lowest) bm25 rank — i.e.
    /// the order the FTS query returned them. The sidebar uses this for its
    /// "matching conversations" section header.
    var searchResultsByConversation: [(conversation: Conversation, hits: [SearchHit])] {
        var seen: [UUID: (Conversation, [SearchHit])] = [:]
        var order: [UUID] = []
        for hit in searchResults {
            if let existing = conversations.first(where: { $0.id == hit.conversationID }) {
                if seen[hit.conversationID] == nil {
                    seen[hit.conversationID] = (existing, [hit])
                    order.append(hit.conversationID)
                } else {
                    seen[hit.conversationID]?.1.append(hit)
                }
            }
        }
        return order.compactMap { seen[$0] }
    }

    /// Jump to a search hit. Selects the conversation and (if we already know
    /// where the message lives) scrolls to it.
    func openSearchHit(_ hit: SearchHit) {
        if let conv = conversations.first(where: { $0.id == hit.conversationID }) {
            jumpToMessage(conversationID: conv.id, messageID: hit.messageID)
        } else {
            // Conversation not in the cached list — fall back to a load.
            Task { [weak self] in
                guard let self else { return }
                if let conv = await self.conversationStore.load(id: hit.conversationID) {
                    await MainActor.run { self.selectConversation(conv) }
                }
            }
        }
    }
}
