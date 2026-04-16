import Foundation
import Combine

extension AppCoordinator {
    /// Wires the cross-system Combine subscriptions: ContentView re-rendering,
    /// VM status reset, broadcasting streaming text + processing state to
    /// connected devices, and pushing streaming updates to remote chat
    /// platform adapters (debounced — see below).
    func wireSubscriptions(
        chat: ChatViewModel,
        settings: BiscuitsSettingsStore,
        vm: VMState,
        server: LocalServer,
        gateway: ChatPlatformGateway?
    ) {
        // Forward chatVM + settingsStore changes to AppCoordinator so ContentView re-renders
        // when phase changes (e.g. setup → chat immediately after completing setup).
        chat.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)

        settings.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)

        // Reset agent status to idle whenever the agent finishes processing
        chat.$isProcessing
            .filter { !$0 }
            .receive(on: RunLoop.main)
            .sink { [weak vm] _ in vm?.updateAgentStatus(.idle, task: "") }
            .store(in: &subscriptions)

        // Broadcast streaming text to connected devices (throttled)
        chat.$streamingText
            .throttle(for: .milliseconds(50), scheduler: RunLoop.main, latest: true)
            .sink { [weak server, weak chat] text in
                guard let server, server.isRunning, let chat else { return }
                if let data = SyncEnvelope.streamingDelta(text: text, metrics: chat.streamingMetrics) {
                    server.broadcast(data)
                }
            }
            .store(in: &subscriptions)

        // Broadcast processing state changes
        chat.$isProcessing
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak server, weak chat] isProcessing in
                guard let server, server.isRunning, let chat else { return }
                if let data = SyncEnvelope.agentStatus(
                    isProcessing: isProcessing,
                    task: nil,
                    assistantName: chat.assistantName
                ) {
                    server.broadcast(data)
                }
            }
            .store(in: &subscriptions)

        // Forward incremental stdout/stderr from a running `python_act` block
        // into the active chat message so the UI can render the live output.
        // The CodeAct executor publishes one chunk per tee'd line; ChatViewModel
        // appends it to the in-progress assistant message and triggers a UI
        // redraw. Hops to the main actor for the SwiftUI mutation.
        codeActExecutor?.outputStream
            .receive(on: RunLoop.main)
            .sink { [weak chat] chunk in
                chat?.appendCodeActOutput(chunk: chunk)
            }
            .store(in: &subscriptions)

        // Stream to platform adapters. Debounce (not throttle) so we wait for a
        // 400ms quiet period before pushing an edit — Telegram and Slack rate-
        // limit message edits aggressively, and a debounce coalesces a burst of
        // tokens into a single update instead of a steady stream of edits.
        if let gateway {
            chat.$streamingText
                .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
                .sink { [weak gateway, weak chat] text in
                    guard let gateway, let chat else { return }
                    gateway.deliverStreamingUpdate(text: text, conversationID: chat.activeConversation?.id)
                }
                .store(in: &subscriptions)
        }
    }
}
