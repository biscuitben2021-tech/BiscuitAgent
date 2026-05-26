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
        updateSnapshotCaptureContext(for: conv)
        refreshChangeControl()
    }

    func selectConversation(_ conv: Conversation) {
        // Keep the privacy registry in sync with whichever conversation the
        // user is driving so stateless writers (UserProfileStore, etc.) can
        // honor the active mode.
        PrivacyRegistry.shared.register(conv.id, privacy: conv.privacy)
        PrivacyRegistry.shared.setActiveConversation(conv.id)

        // BUG FIX: when the user navigates back to a conversation that has an
        // in-flight run, hydrate `activeConversation` from the live
        // `runningConversation` mirror so they see every token streamed while
        // they were away. Without this, selecting the conversation from the
        // sidebar would show the stale pre-run snapshot until the run
        // finished and `commitFinishedConversation` overwrote it.
        if runningConversationID == conv.id, let mirror = runningConversation {
            activeConversation = mirror
        } else {
            activeConversation = conv
        }
        inputText = ""; errorMessage = nil
        updateSnapshotCaptureContext(for: conv)
        refreshChangeControl()

        // Draft Mode: load whatever draft (if any) was previously persisted
        // for this conversation so the review card hydrates from disk.
        // Tell the coordinator the conversation changed BEFORE the load
        // so the banner-suppression flag is reset; the AppCoordinator's
        // $currentDraft subscription then mirrors the loaded value onto
        // `vmState.currentDraftRun` and pops the resume banner when the
        // loaded draft is `.awaitingReview`.
        draftCoordinator?.conversationDidChange()
        draftRunStore?.loadForConversation(conv.id)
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
        // BUG FIX (HIGH): cancel any in-flight run on this conversation BEFORE
        // deleting from the store. Otherwise the run's commitFinishedConversation
        // will re-persist the deleted conversation and it reappears in the sidebar.
        if runningConversationID == conv.id {
            sendTask?.cancel()
            sendTask = nil
            runningConversationID = nil
            runningConversation = nil
            isProcessing = false
            assistantService.cancel()
            autonomousLoop.cancel()
        }
        // BUG FIX (HIGH): cancel any pending debounced markdown export write
        // so it doesn't fire after the conversation is deleted and recreate
        // the on-disk .md / .md.enc files.
        chatHistoryExporter?.cancelPendingWrites(for: conv.id)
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
                updateSnapshotCaptureContext(for: nil)
                refreshChangeControl()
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
        // BUG FIX (HIGH): mirror metadata into the running conversation so the
        // in-flight run's commitFinishedConversation doesn't overwrite the change.
        if runningConversationID == conv.id, var mirror = runningConversation {
            mirror.isPinned = updated.isPinned
            runningConversation = mirror
        }
        refreshList()
    }

    func moveToFolder(_ conv: Conversation, folder: String?) {
        guard var updated = conversations.first(where: { $0.id == conv.id }) else { return }
        updated.folderName = folder
        saveConversation(updated)
        if activeConversation?.id == conv.id { activeConversation = updated }
        if runningConversationID == conv.id, var mirror = runningConversation {
            mirror.folderName = updated.folderName
            runningConversation = mirror
        }
        refreshList()
    }

    func renameConversation(_ conv: Conversation, newTitle: String) {
        guard var updated = conversations.first(where: { $0.id == conv.id }) else { return }
        updated.title = newTitle.trimmedBiscuitsValue.isEmpty ? "Untitled" : newTitle.trimmedBiscuitsValue
        updated.updatedAt = Date()
        saveConversation(updated)
        if activeConversation?.id == conv.id { activeConversation = updated }
        if runningConversationID == conv.id, var mirror = runningConversation {
            mirror.title = updated.title
            mirror.updatedAt = updated.updatedAt
            runningConversation = mirror
        }
        refreshList()
    }

    /// Move a conversation into (or out of) a project. Pass `nil` to unfile
    /// it. Mirrors `moveToFolder` and is the canonical entry point for the
    /// new project-based sidebar grouping.
    func assignToProject(_ conv: Conversation, projectID: UUID?) {
        guard var updated = conversations.first(where: { $0.id == conv.id }) else { return }
        updated.projectID = projectID
        updated.updatedAt = Date()
        saveConversation(updated)
        if activeConversation?.id == conv.id { activeConversation = updated }
        if runningConversationID == conv.id, var mirror = runningConversation {
            mirror.projectID = updated.projectID
            mirror.updatedAt = updated.updatedAt
            runningConversation = mirror
        }
        refreshList()
    }

    /// Spawn a new conversation tagged to a project. Used by the Projects
    /// detail view's "Start a task" / "+" affordances so chats created from
    /// inside a project carry the projectID without the user having to
    /// move them after the fact.
    func newConversation(in projectID: UUID, privacy: ConversationPrivacy = .normal) {
        let conv = Conversation(
            profileID: settingsStore.activeProfileID,
            privacy: privacy,
            projectID: projectID
        )
        PrivacyRegistry.shared.register(conv.id, privacy: privacy)
        PrivacyRegistry.shared.setActiveConversation(conv.id)
        activeConversation = conv
        inputText = ""
        errorMessage = nil
        updateSnapshotCaptureContext(for: conv)
        refreshChangeControl()
        // Persist immediately so the project's recents list reflects the
        // new chat the moment it's created (not only after the first turn).
        saveConversation(conv)
        refreshList()
    }
}
