import Foundation

extension ChatViewModel {
    // MARK: - Shadow Mode Replay (Feature 15)

    /// Re-execute the prompts captured during the most recent shadow run with
    /// shadow mode forced off. Called from `ShadowReplayBannerView` after the
    /// user toggles shadow off and clicks "Replay for real".
    ///
    /// We replay the **prompts** rather than the recorded `ToolCall`s for two
    /// reasons:
    /// 1. The agent's plan may differ when faced with real state (files that
    ///    already exist, network state changed, etc.) — re-running the user
    ///    prompts gives the model a chance to re-plan against reality.
    /// 2. Recorded calls may have referenced synthetic state ("Result: success
    ///    [SHADOW]") that doesn't exist in the live conversation history.
    ///
    /// The banner is cleared immediately so a second click can't double-fire,
    /// and shadow mode is force-disabled in case the user somehow re-enabled
    /// it between toggle-off and the replay click.
    func replayLastShadowRun() {
        guard let vm = vmState, let run = vm.lastShadowRun else { return }
        let prompts = run.userPrompts
        guard !prompts.isEmpty else {
            vm.clearLastShadowRun()
            return
        }
        // Force shadow off and clear the banner state up front so the replay
        // sequence below routes through the real execution path and the banner
        // can't fire a second time mid-replay.
        if vm.shadowMode { vm.disableShadowMode() }
        vm.clearLastShadowRun()

        // Start a fresh conversation for the replay so the synthetic shadow
        // turns aren't intermixed with real ones — keeps the audit story clean
        // ("here's the dry run / here's the real run") and avoids confusing the
        // model with prior turns whose tool results were "[SHADOW]" stubs.
        newConversation()

        // Replay sequentially. Each `send()` is async (kicks off `sendTask`),
        // so we serialize via a Task that awaits `isProcessing` flips between
        // prompts. Cancellation propagates through the standard cancel path.
        Task { [weak self] in
            guard let self else { return }
            for prompt in prompts {
                // Wait for any in-flight turn to finish before queueing the next.
                while self.isProcessing {
                    try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
                    if Task.isCancelled { return }
                }
                self.inputText = prompt
                self.send()
            }
        }
    }

    /// Resolve a `/replay` argument and present the snapshot. Empty argument =
    /// most recent snapshot for the active conversation. Otherwise treats the
    /// argument as a turnID prefix. Errors are surfaced via `errorMessage`.
    @MainActor
    func openReplay(argument: String) async {
        let store = ReplayStore.shared
        if argument.isEmpty {
            guard let convID = activeConversation?.id else {
                errorMessage = "No active conversation to replay."
                return
            }
            let headers = await store.headers(forConversation: convID)
            guard let header = headers.first else {
                errorMessage = "No replay snapshots recorded for this conversation yet."
                return
            }
            await presentReplay(turnID: header.turnID)
            return
        }
        guard let header = await store.resolve(prefix: argument) else {
            errorMessage = "No replay matching '\(argument)' — paste the full id or a unique prefix."
            return
        }
        await presentReplay(turnID: header.turnID)
    }

    @MainActor
    func presentReplay(turnID: UUID) async {
        do {
            let snapshot = try await ReplayStore.shared.load(turnID: turnID)
            pendingReplay = snapshot
        } catch {
            errorMessage = "Failed to load replay: \(error.localizedDescription)"
        }
    }

    /// Re-run a captured turn with a (possibly modified) user prompt.
    ///
    /// `live = true`  -> re-execute every tool call against the real router so
    ///                  the model sees fresh state. The replay branch is added
    ///                  to the sidebar as a new conversation, parented to the
    ///                  snapshot's conversation.
    /// `live = false` -> use a `ReplayMockToolProvider` so every tool call
    ///                  returns the recorded payload from the snapshot. This
    ///                  is the deterministic mode used to A/B test prompt
    ///                  wording without burning real side effects.
    @MainActor
    func runReplay(snapshot: ReplaySnapshot, modifiedPrompt: String, live: Bool) {
        let trimmed = modifiedPrompt.trimmedBiscuitsValue
        guard !trimmed.isEmpty else { return }

        // Build the seed conversation from `conversationBefore` so the replay
        // sees the exact same history the original turn started from. We fork
        // it (new id, parent pointer) so the replay never overwrites the live
        // conversation in the sidebar.
        var conv = Conversation(
            id: UUID(),
            title: "Replay: \(snapshot.userMessage.prefix(40))",
            messages: snapshot.conversationBefore.messages,
            profileID: snapshot.conversationBefore.profileID,
            collaborationSession: snapshot.conversationBefore.collaborationSession,
            isPinned: false,
            folderName: snapshot.conversationBefore.folderName,
            createdAt: Date(),
            updatedAt: Date(),
            sourcePlatform: snapshot.conversationBefore.sourcePlatform,
            compactedHistory: snapshot.conversationBefore.compactedHistory,
            parentID: snapshot.conversationID,
            forkedFromMessageID: nil,
            privacy: snapshot.conversationBefore.privacy
        )
        // Surface the replay branch immediately so the user can watch it run.
        activeConversation = conv
        pendingReplay = nil
        isProcessing = true

        sendTask?.cancel()
        sendTask = Task { [weak self] in
            guard let self = self else { return }
            defer { Task { @MainActor in self.isProcessing = false; self.refreshList() } }
            do {
                if live {
                    // Live: just call the real assistantService. Replay capture
                    // is on, so this turn becomes a brand new snapshot too.
                    try await self.assistantService.send(userText: trimmed, conversation: &conv)
                } else {
                    // Mocked: spin up a throwaway AssistantService whose
                    // toolRouter has only the mock provider. Snapshotting is
                    // intentionally skipped — a deterministic mock replay
                    // adds no new evidence to the snapshot store.
                    let mockRouter = await MainActor.run { AssistantToolRouter(settingsStore: self.settingsStore) }
                    let mockProvider = await MainActor.run { ReplayMockToolProvider(snapshot: snapshot) }
                    await MainActor.run { mockRouter.register(mockProvider) }
                    let mockService = await MainActor.run {
                        AssistantService(
                            settingsStore: self.settingsStore,
                            toolRouter: mockRouter
                        )
                    }
                    try await mockService.send(userText: trimmed, conversation: &conv)
                }
                await MainActor.run {
                    self.activeConversation = conv
                    self.saveConversation(conv)
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = "Replay failed: \(error.localizedDescription)"
                }
            }
        }
    }
}
