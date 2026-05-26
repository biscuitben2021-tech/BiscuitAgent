import Foundation
import Combine
import AppKit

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
        // BUG FIX (white-page during streaming): we used to blanket-propagate
        // EVERY `chat.objectWillChange` emission into `self.objectWillChange`.
        // `ChatViewModel.activeConversation` is @Published and is reassigned
        // on EVERY streamed token (see `handleStreamingEvent.contentDelta`),
        // so this subscription was forwarding ~40 ContentView invalidations
        // per second during streaming. ContentView's body re-evaluates the
        // entire `NavigationSplitView` shell (sidebar, toolbar, detail pane)
        // on each invalidation — and the per-token dependency caused the
        // detail pane's layout pass to starve, rendering blank white while
        // tokens streamed in.
        //
        // ContentView still needs to react to chat state (phase switches,
        // fork sheet presentations, etc.) — we can't drop the propagation
        // entirely without breaking those. Instead we throttle it to at
        // most one invalidation every 150ms. User-interactive events
        // (phase changes, sheet toggles) feel immediate at that rate; a
        // 40-tok/s stream is flattened to ~7 invalidations per second,
        // which the layout pipeline can drain without stalling.
        chat.objectWillChange
            .throttle(for: .milliseconds(150), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)

        // BUG FIX (last token lags 150ms behind end of stream): the
        // throttle above is what flattens the streaming-rate publishes,
        // but it also means the LAST publish of a streaming sequence can
        // sit in the throttle window for up to 150ms before reaching the
        // UI. Force an immediate flush of `objectWillChange` whenever
        // `isProcessing` flips back to false (end of turn), so the final
        // token renders without that trailing pause.
        chat.$isProcessing
            .removeDuplicates()
            .filter { !$0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)

        settings.objectWillChange
            .throttle(for: .milliseconds(150), scheduler: RunLoop.main, latest: true)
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

        // BUG-4 fix: shut the Linux VM down cleanly on app quit. Without this,
        // the VZ subprocess + EFI variable store can desync mid-write, leaking
        // a `com.apple.Virtualization` helper process and corrupting persistent
        // UEFI state. We use `NSApplication.willTerminateNotification` rather
        // than SwiftUI's `@Environment(\.scenePhase)` because scenePhase
        // doesn't fire reliably on AppKit-style apps; willTerminate is the
        // documented terminal-state hook macOS sends ~5s before SIGKILL.
        //
        // The shutdown is bounded by a 3-second timeout so a wedged VZ
        // subprocess can't block the host's quit path past the window the
        // OS gives us. We also call `cancelBoot()` so any in-flight boot
        // Task is dropped before we attempt the graceful shutdown — a VM
        // that never finished booting has nothing to shut down, but it
        // may have a pending bootTask we should release.
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                BiscuitsLog.vm.info("AppCoordinator: willTerminate received; shutting down Linux VM")
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        try await withThrowingTimeout(seconds: 3) {
                            await self.shutdownLinuxVM()
                        }
                    } catch {
                        BiscuitsLog.vm.error(
                            "AppCoordinator: Linux VM shutdown exceeded 3s budget: \(error.localizedDescription, privacy: .public)"
                        )
                    }
                }
            }
            .store(in: &subscriptions)

        // Phase 7 warm-pool: after the VM first reaches `.ready`, clone the
        // bundled rootfs into the warm pool in the background so the next
        // `resetAgentEnvironment()` can do a fast swap instead of a cold
        // reboot. We use `first(where:)` so this fires exactly once per
        // app launch — subsequent `.ready` transitions (from reset or
        // manual reboot) are covered by `resetAgentEnvironment()` itself
        // which calls `prepareWarmPoolInBackground()` after each swap.
        vm.$linuxVMBootState
            .first(where: { $0 == .ready })
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.prepareWarmPoolInBackground()
            }
            .store(in: &subscriptions)
    }
}
