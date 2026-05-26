import Foundation

/// Snapshot of a parent + fork pair the user wants to inspect side-by-side.
/// Held by `ChatViewModel.pendingComparison` so the compare sheet can bind to it.
struct ConversationComparison: Identifiable, Equatable {
    let id = UUID()
    let parent: Conversation
    let fork: Conversation
    let anchorMessageID: UUID?

    /// Index of the anchor message in the parent (for slicing the diff view).
    var parentAnchorIndex: Int? {
        guard let anchorMessageID else { return nil }
        return parent.messages.firstIndex(where: { $0.id == anchorMessageID })
    }

    /// Index of the anchor message in the fork.
    var forkAnchorIndex: Int? {
        guard let anchorMessageID else { return nil }
        return fork.messages.firstIndex(where: { $0.id == anchorMessageID })
    }

    /// Messages from each side that came AFTER the branch anchor — these are
    /// the diverged segments the diff view actually wants to render.
    var divergedRows: [(parent: AssistantMessage?, fork: AssistantMessage?)] {
        let pStart = (parentAnchorIndex.map { $0 + 1 }) ?? 0
        let fStart = (forkAnchorIndex.map { $0 + 1 }) ?? 0
        let pTail = Array(parent.messages.suffix(from: min(pStart, parent.messages.count)))
        let fTail = Array(fork.messages.suffix(from: min(fStart, fork.messages.count)))
        let n = max(pTail.count, fTail.count)
        var rows: [(AssistantMessage?, AssistantMessage?)] = []
        for i in 0..<n {
            let p = i < pTail.count ? pTail[i] : nil
            let f = i < fTail.count ? fTail[i] : nil
            rows.append((p, f))
        }
        return rows
    }

    static func == (lhs: ConversationComparison, rhs: ConversationComparison) -> Bool {
        lhs.id == rhs.id
    }
}

extension ChatViewModel {
    // MARK: - Conversation Branching / Forking

    /// Direct children of a conversation — i.e. forks whose `parentID` points
    /// to it. Used by the sidebar to render forks indented under their parent.
    func forks(of parentID: UUID) -> [Conversation] {
        conversations
            .filter { $0.parentID == parentID }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// True if any conversation in the cached list is a fork of `conv`. The
    /// sidebar uses this to decide whether to show the fork-tree disclosure.
    func hasForks(of conv: Conversation) -> Bool {
        conversations.contains(where: { $0.parentID == conv.id })
    }

    /// Branch the active conversation at `messageID`. Creates a new
    /// conversation seeded with all messages up to and including the anchor,
    /// links it back to the parent via `parentID` / `forkedFromMessageID`,
    /// persists it, and selects it side-by-side. The original conversation is
    /// left unchanged — the user can flip back to it from the sidebar at any
    /// time.
    func branchConversation(at messageID: UUID) {
        guard let parent = activeConversation else { return }
        guard let anchorIndex = parent.messages.firstIndex(where: { $0.id == messageID }) else {
            errorMessage = "Could not find branch anchor in this conversation."
            return
        }

        // Cancel any in-flight send on the parent — branching mid-stream would
        // otherwise leave a half-streamed message stranded on the parent.
        if isProcessing {
            cancel()
        }

        let seedMessages = Array(parent.messages.prefix(through: anchorIndex))
        let forkTitle = Self.makeForkTitle(parentTitle: parent.title)
        // BUG FIX (HIGH): propagate privacy, projectID, and recordedAutonomyLevel
        // from the parent so forks don't (a) persist incognito content to disk,
        // (b) orphan from their project, or (c) silently widen autonomy.
        let fork = Conversation(
            id: UUID(),
            title: forkTitle,
            messages: seedMessages,
            profileID: parent.profileID,
            collaborationSession: parent.collaborationSession,
            isPinned: false,
            folderName: parent.folderName,
            createdAt: Date(),
            updatedAt: Date(),
            sourcePlatform: parent.sourcePlatform,
            compactedHistory: parent.compactedHistory,
            parentID: parent.id,
            forkedFromMessageID: messageID,
            privacy: parent.privacy,
            recordedAutonomyLevel: parent.recordedAutonomyLevel,
            projectID: parent.projectID
        )

        // Persist the fork before switching so refreshList() finds it.
        saveConversation(fork)

        // Insert into the in-memory list immediately for snappy UI feedback —
        // the eventual refreshList() from saveConversation will reconcile.
        if !conversations.contains(where: { $0.id == fork.id }) {
            conversations.insert(fork, at: 0)
        }

        selectConversation(fork)
        ingestionPipeline?.ingest(conversation: fork)
    }

    /// Render a fork's title from the parent's title. Adds a numeric suffix
    /// when the parent already has forks so the user can tell them apart.
    static func makeForkTitle(parentTitle: String) -> String {
        let trimmed = parentTitle.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "Fork" : "\(trimmed) (fork)"
    }

    /// Render the side-by-side comparison the user requested via
    /// `/compare <fork_id>`. Both halves are aligned by message index from the
    /// branch anchor onwards so it's easy to eyeball where they diverged.
    func compareWithFork(_ forkID: UUID) {
        guard let parent = activeConversation else {
            errorMessage = "No active conversation to compare against."
            return
        }
        guard let fork = conversations.first(where: { $0.id == forkID }) else {
            errorMessage = "Fork \(forkID.uuidString.prefix(8)) not found."
            return
        }
        // Either side may be the fork — accept "compare from parent against
        // fork id" and "compare from fork against parent" symmetrically by
        // resolving anchor from whichever has a non-nil forkedFromMessageID.
        let anchorMessageID: UUID?
        let parentSide: Conversation
        let forkSide: Conversation
        if fork.parentID == parent.id {
            parentSide = parent
            forkSide = fork
            anchorMessageID = fork.forkedFromMessageID
        } else if parent.parentID == fork.id {
            parentSide = fork
            forkSide = parent
            anchorMessageID = parent.forkedFromMessageID
        } else {
            errorMessage = "Selected conversations are not parent/fork of each other."
            return
        }

        pendingComparison = ConversationComparison(
            parent: parentSide,
            fork: forkSide,
            anchorMessageID: anchorMessageID
        )
    }

    /// Resolve `/compare` arguments — accepts a full UUID or any unique
    /// prefix. Returns nil if no fork matches.
    func resolveForkReference(_ ref: String) -> UUID? {
        let trimmed = ref.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if let direct = UUID(uuidString: trimmed) { return direct }
        let candidates = conversations.filter {
            $0.id.uuidString.lowercased().hasPrefix(trimmed)
        }
        return candidates.count == 1 ? candidates[0].id : nil
    }

    /// Open the close-fork sheet for the active conversation. The sheet
    /// presents merge / discard / cancel.
    func requestCloseFork() {
        guard let conv = activeConversation, conv.isFork else {
            errorMessage = "The active conversation is not a fork."
            return
        }
        closingFork = conv
    }

    /// Merge a fork's diverged messages back into its parent. The parent's
    /// messages from the branch anchor onwards are replaced with the fork's
    /// messages from that same anchor onwards. The fork itself is left in the
    /// store (read-only history) — call `discardFork` if you also want to
    /// throw it away.
    func mergeForkIntoParent(_ fork: Conversation) {
        guard let parentID = fork.parentID else { return }
        Task { [weak self] in
            guard let self else { return }
            guard var parent = await self.conversationStore.load(id: parentID) else {
                await MainActor.run { self.errorMessage = "Parent conversation no longer exists." }
                return
            }
            // Find the anchor in the parent and slice off everything after it,
            // then graft on the fork's tail. If the anchor isn't present any
            // more (parent was edited), fall back to the parent's last common
            // message id.
            let anchorID = fork.forkedFromMessageID
            let parentAnchorIndex = anchorID.flatMap { id in
                parent.messages.firstIndex(where: { $0.id == id })
            }
            let forkAnchorIndex = anchorID.flatMap { id in
                fork.messages.firstIndex(where: { $0.id == id })
            }
            guard let pIdx = parentAnchorIndex, let fIdx = forkAnchorIndex else {
                await MainActor.run { self.errorMessage = "Branch anchor missing — cannot merge." }
                return
            }
            let preAnchor = Array(parent.messages.prefix(through: pIdx))
            let forkTail = Array(fork.messages.suffix(from: fIdx + 1))
            parent.messages = preAnchor + forkTail
            parent.updatedAt = Date()

            try? await self.conversationStore.save(parent)
            await MainActor.run {
                if let idx = self.conversations.firstIndex(where: { $0.id == parent.id }) {
                    self.conversations[idx] = parent
                }
                // Switch to the merged parent so the user lands where the
                // merge took effect.
                self.selectConversation(parent)
                self.closingFork = nil
            }
        }
    }

    /// Discard a fork — deletes its conversation file and rolls back the file
    /// edits its branch made (in reverse order, restoring `contentBefore` for
    /// each affected file). The user is dropped back on the parent.
    func discardFork(_ fork: Conversation) {
        let parentID = fork.parentID
        let branch = fork.id.uuidString
        // Capture references on the main actor before hopping off.
        let store = snapshotCapture?.store
        let bridge = snapshotCapture?.bridge
        Task { [weak self] in
            guard let self else { return }
            // Snapshot rollback. Walk the branch's snapshots in reverse and
            // restore the pre-edit content for each unique file. Skip files
            // that have no `contentBefore` (creates) — instead delete them.
            if let store, let bridge {
                let snaps = store.discardBranch(branch)
                // BUG FIX (HIGH): walk snapshots in ascending order (oldest first)
                // so the dedup keeps the EARLIEST snapshot per file — whose
                // contentBefore reflects the pre-fork state, not a mid-fork edit.
                let ascending = snaps.reversed()
                var seen = Set<String>()
                for snap in ascending where seen.insert(snap.filePath).inserted {
                    if let before = snap.contentBefore {
                        try? await bridge.writeFile(snap.filePath, content: before)
                    } else {
                        try? await bridge.deleteFile(snap.filePath)
                    }
                    // BUG FIX (HIGH): also clean up move destinations. When a
                    // files_move recorded the destination in metadata, delete the
                    // destination so the workspace doesn't end up with duplicates.
                    if snap.operation == "move",
                       let newPath = snap.metadataValue("newPath") {
                        try? await bridge.deleteFile(newPath)
                    }
                }
            }
            await self.conversationStore.delete(id: fork.id)
            await MainActor.run {
                self.conversations.removeAll { $0.id == fork.id }
                if let parentID, let parent = self.conversations.first(where: { $0.id == parentID }) {
                    self.selectConversation(parent)
                } else {
                    self.activeConversation = nil
                }
                self.closingFork = nil
            }
        }
    }
}
