import Foundation

extension ChatViewModel {
    func newConversation(privacy: ConversationPrivacy = .normal) {
        let conv = Conversation(profileID: settingsStore.activeProfileID, privacy: privacy)
        // Register privacy mode BEFORE assigning to activeConversation so any
        // observers (search index, status pill, etc.) see the correct mode on
        // their first read.
        PrivacyRegistry.shared.register(conv.id, privacy: privacy)
        PrivacyRegistry.shared.setActiveConversation(conv.id)
        activeConversation = conv
        inputText = ""; errorMessage = nil
        // Fresh root conversation — clear any inherited fork branch tag.
        snapshotCapture?.currentBranch = nil
    }

    func selectConversation(_ conv: Conversation) {
        // Keep the privacy registry in sync with whichever conversation the
        // user is driving so stateless writers (UserProfileStore, etc.) can
        // honor the active mode.
        PrivacyRegistry.shared.register(conv.id, privacy: conv.privacy)
        PrivacyRegistry.shared.setActiveConversation(conv.id)
        activeConversation = conv
        inputText = ""; errorMessage = nil
        // Snapshot capture follows the active conversation so edits inside a
        // fork get stamped with the fork's branch tag. Root conversations
        // clear the tag (= main branch).
        snapshotCapture?.currentBranch = conv.isFork ? conv.id.uuidString : nil
    }

    /// Jump to a specific message — used by the activity panel when the user clicks
    /// an event. Switches the active conversation if needed, then publishes the
    /// target message ID for ChatView's ScrollViewReader to scroll to.
    func jumpToMessage(conversationID: UUID, messageID: UUID) {
        if activeConversation?.id != conversationID {
            if let conv = conversations.first(where: { $0.id == conversationID }) {
                selectConversation(conv)
            } else {
                // Conversation not in the cached list — load it from the store.
                Task { [weak self] in
                    guard let self else { return }
                    if let conv = await self.conversationStore.load(id: conversationID) {
                        await MainActor.run {
                            self.selectConversation(conv)
                            self.pendingScrollToMessageID = messageID
                        }
                    }
                }
                return
            }
        }
        // Re-publish even if the same ID is set twice in a row so onChange always fires.
        pendingScrollToMessageID = nil
        DispatchQueue.main.async { [weak self] in
            self?.pendingScrollToMessageID = messageID
        }
    }

    /// All folder names currently in use across conversations.
    var allFolderNames: [String] {
        Array(Set(conversations.compactMap(\.folderName))).sorted()
    }

    // MARK: - Conversation Management

    func deleteConversation(_ conv: Conversation) {
        Task {
            await conversationStore.delete(id: conv.id)
            PrivacyRegistry.shared.unregister(conv.id)
            // Wipe any per-conversation Python session state so deleted convs
            // don't leak pickle files in /mnt/shared/codeact/. The transient
            // live-output dict is keyed by toolCallID and will go stale on its
            // own once the matching messages are no longer rendered.
            codeActExecutor?.resetSession(conversationID: conv.id)
            if activeConversation?.id == conv.id {
                PrivacyRegistry.shared.setActiveConversation(nil)
                activeConversation = nil
                inputText = ""; errorMessage = nil
            }
            refreshList()
        }
    }

    func togglePin(_ conv: Conversation) {
        guard var updated = conversations.first(where: { $0.id == conv.id }) else { return }
        updated.isPinned.toggle()
        saveConversation(updated)
        if activeConversation?.id == conv.id { activeConversation = updated }
        refreshList()
    }

    func moveToFolder(_ conv: Conversation, folder: String?) {
        guard var updated = conversations.first(where: { $0.id == conv.id }) else { return }
        updated.folderName = folder
        saveConversation(updated)
        if activeConversation?.id == conv.id { activeConversation = updated }
        refreshList()
    }

    func renameConversation(_ conv: Conversation, newTitle: String) {
        guard var updated = conversations.first(where: { $0.id == conv.id }) else { return }
        updated.title = newTitle.trimmedBiscuitsValue.isEmpty ? "Untitled" : newTitle.trimmedBiscuitsValue
        updated.updatedAt = Date()
        saveConversation(updated)
        if activeConversation?.id == conv.id { activeConversation = updated }
        refreshList()
    }
}
