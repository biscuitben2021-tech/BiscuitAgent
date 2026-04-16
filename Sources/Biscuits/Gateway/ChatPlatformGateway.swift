import Foundation
import Combine

// MARK: - Chat Platform Gateway
// Central coordinator for multi-platform chat access. Routes incoming messages
// from platform adapters through the existing ChatViewModel/AssistantService
// pipeline, and delivers responses back to the originating platform.
//
// Follows the same @MainActor ObservableObject pattern as ChatViewModel and LocalServer.

@MainActor
final class ChatPlatformGateway: ObservableObject {
    @Published private(set) var adapters: [String: any PlatformAdapter] = [:]
    @Published private(set) var adapterStatuses: [String: PlatformAdapterStatus] = [:]

    let sessionStore: PlatformSessionStore
    private let chatVM: ChatViewModel
    private let conversationStore: ConversationStore
    private let formatter: PlatformMessageFormatter
    private let settingsStore: BiscuitsSettingsStore
    private var cancellables = Set<AnyCancellable>()

    /// Tracks in-flight platform requests for streaming delivery.
    private var activeRequests: [UUID: ActivePlatformRequest] = [:]  // conversationID -> request

    /// Tunnel manager for webhook-based platforms (lazy initialization)
    private(set) var tunnelManager: TunnelManager?

    /// Approval delegate used for gateway-initiated turns. Auto-approves connected
    /// services and auto-denies new connection requests so the agent can't deadlock
    /// waiting on a Mac dialog that the remote user can't see.
    var approvalDelegate: GatewayApprovalDelegate?

    /// Maximum total wall-clock time for a single gateway turn (whole agent loop).
    /// Individual tool calls already have their own timeout in AssistantService.
    private let turnTimeoutSeconds: TimeInterval = 180

    init(chatVM: ChatViewModel, conversationStore: ConversationStore,
         settingsStore: BiscuitsSettingsStore, sessionStore: PlatformSessionStore) {
        self.chatVM = chatVM
        self.conversationStore = conversationStore
        self.settingsStore = settingsStore
        self.sessionStore = sessionStore
        self.formatter = PlatformMessageFormatter()
    }

    // MARK: - Lifecycle

    func start(enabledPlatforms: [String]) {
        BiscuitsLog.gateway.info("Starting platform gateway with platforms: \(enabledPlatforms.joined(separator: ", "))")

        for platformID in enabledPlatforms {
            guard let adapter = createAdapter(for: platformID) else {
                BiscuitsLog.gateway.error("Unknown platform: \(platformID)")
                continue
            }
            adapters[platformID] = adapter
            startAdapter(adapter)
        }
    }

    func stop() {
        BiscuitsLog.gateway.info("Stopping platform gateway")
        for (_, adapter) in adapters {
            Task { await adapter.stop() }
        }
        adapters.removeAll()
        adapterStatuses.removeAll()
        activeRequests.removeAll()
        cancellables.removeAll()
    }

    /// Start or restart a single adapter.
    func startAdapter(_ adapter: any PlatformAdapter) {
        let platformID = adapter.platformID
        adapterStatuses[platformID] = .connecting

        Task {
            do {
                // Determine webhook URL if needed
                var webhookURL: String? = nil
                if adapter.requiresWebhook, let tunnel = tunnelManager {
                    webhookURL = await tunnel.publicURL.map { "\($0)/webhook/\(platformID)" }
                }

                try await adapter.start(webhookURL: webhookURL) { [weak self] message in
                    await self?.handleIncoming(message)
                }

                await MainActor.run {
                    self.adapterStatuses[platformID] = .connected
                    BiscuitsLog.gateway.info("\(adapter.displayName) adapter connected")
                }
            } catch {
                await MainActor.run {
                    self.adapterStatuses[platformID] = .error
                    BiscuitsLog.gateway.error("\(adapter.displayName) adapter failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Stop and remove a single adapter.
    func stopAdapter(platformID: String) {
        guard let adapter = adapters[platformID] else { return }
        Task { await adapter.stop() }
        adapters.removeValue(forKey: platformID)
        adapterStatuses[platformID] = .disconnected
    }

    // MARK: - Incoming Message Handling

    private func handleIncoming(_ message: PlatformMessage) async {
        BiscuitsLog.gateway.info("Incoming from \(message.platform)/\(message.platformUserID): \(message.text.prefix(100))")

        // SECURITY: Check per-platform user allowlist before processing.
        // When an allowlist is configured for a platform, only listed user IDs
        // may interact with the agent. Unlisted users get a rejection message.
        let gatewaySettings = settingsStore.settings.platformGateway
        if !gatewaySettings.isUserAuthorized(platform: message.platform, userID: message.platformUserID) {
            BiscuitsLog.gateway.warning("Rejected unauthorized user \(message.platformUserID) on \(message.platform)")
            await sendError(to: message, text: "Sorry, you are not authorized to use this agent. Contact the owner to add your user ID to the allowlist.")
            return
        }

        // Handle bot commands
        if message.isCommand {
            await handleCommand(message)
            return
        }

        // Resolve or create conversation
        let conversationID: UUID
        do {
            conversationID = try await resolveConversation(for: message)
        } catch {
            BiscuitsLog.gateway.error("Failed to resolve conversation: \(error.localizedDescription)")
            await sendError(to: message, text: "Sorry, I encountered an error setting up the conversation.")
            return
        }

        // Send typing indicator (best-effort, never throws back)
        if let adapter = adapters[message.platform] {
            try? await adapter.sendTypingIndicator(chatID: message.platformChatID)
        }

        // Track this as an active request for streaming
        var request = ActivePlatformRequest(
            platform: message.platform,
            chatID: message.platformChatID,
            conversationID: conversationID,
            replyToMessageID: message.platformMessageID
        )

        // For platforms that support editing, send an initial placeholder
        if let adapter = adapters[message.platform], adapter.supportsMessageEditing {
            do {
                let placeholderID = try await adapter.sendMessage(chatID: message.platformChatID, text: "...")
                request.sentMessageID = placeholderID
            } catch {
                BiscuitsLog.gateway.error("Failed to send placeholder: \(error.localizedDescription)")
            }
        }

        activeRequests[conversationID] = request
        // Guarantee cleanup even on early exits or unexpected errors below.
        defer { activeRequests.removeValue(forKey: conversationID) }

        // Send through the agent pipeline. Wrap in a whole-turn timeout AND a
        // top-level catch so that any thrown error degrades to a polite reply
        // instead of leaving the bot silent or crashing the host.
        do {
            let chatVMRef = chatVM
            let approvalRef = approvalDelegate
            let messageText = message.text
            let messagePlatform = message.platform
            let conv = try await withThrowingTimeoutThrows(seconds: turnTimeoutSeconds) {
                try await chatVMRef.sendFromPlatform(
                    text: messageText,
                    conversationID: conversationID,
                    sourcePlatform: messagePlatform,
                    approvalDelegate: approvalRef
                )
            }
            await deliverFinalResponse(conversation: conv, request: request)
        } catch is AssistantTimeoutError {
            BiscuitsLog.gateway.error("Gateway turn timed out after \(Int(self.turnTimeoutSeconds))s")
            await sendError(to: message, text: "That took too long — I gave up after \(Int(self.turnTimeoutSeconds))s. Try a smaller request or check the desktop app.")
        } catch is CancellationError {
            BiscuitsLog.gateway.warning("Gateway turn cancelled")
        } catch {
            // Log the full error details internally but send a generic message
            // to the external platform user. error.localizedDescription could
            // contain file paths, API error responses, or hostnames.
            BiscuitsLog.gateway.error("Agent error: \(error.localizedDescription)")
            await sendError(to: message, text: "Sorry, an internal error occurred. Please check the Biscuits desktop app for details.")
        }
    }

    enum GatewayError: Error { case cancelled }

    // MARK: - Commands

    private func handleCommand(_ message: PlatformMessage) async {
        guard let command = message.commandName else { return }

        switch command {
        case "new":
            // Start a new conversation
            do {
                try await sessionStore.unlink(platform: message.platform, userID: message.platformUserID)
                await sendText(to: message, text: "Started a new conversation. Send me a message!")
            } catch {
                await sendError(to: message, text: "Failed to start new conversation.")
            }

        case "status":
            let statusText = adapters.map { "\($0.value.displayName): \(adapterStatuses[$0.key]?.rawValue ?? "unknown")" }
                .joined(separator: "\n")
            await sendText(to: message, text: "Gateway Status:\n\(statusText)")

        case "help":
            let helpText = """
            Available commands:
            /new — Start a new conversation
            /status — Show gateway status
            /help — Show this help message
            """
            await sendText(to: message, text: helpText)

        default:
            await sendText(to: message, text: "Unknown command: /\(command). Try /help")
        }
    }

    // MARK: - Conversation Resolution

    /// Per-user async lock to prevent concurrent conversation creation for the
    /// same platform user. Keyed by `"platform:userID"`. Prevents TOCTOU race
    /// where two simultaneous messages for the same user both create a new
    /// conversation because both see `conversationID == nil`.
    ///
    /// Uses a continuation-based pattern instead of a spin-wait loop. When a
    /// lock is held, subsequent callers suspend until the holder releases it,
    /// avoiding CPU waste from polling.
    private var conversationCreationLocks: [String: Bool] = [:]
    /// Waiters suspended on a per-user lock. When the lock holder releases,
    /// the first waiter is resumed. Using an array gives FIFO ordering.
    private var conversationCreationWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Resolve or create a Biscuits Conversation for an incoming platform message.
    /// Uses a per-user continuation-based async lock to serialize conversation
    /// creation and prevent the TOCTOU race where two messages create duplicate
    /// conversations.
    private func resolveConversation(for message: PlatformMessage) async throws -> UUID {
        let lockKey = "\(message.platform):\(message.platformUserID)"

        // If the lock is held, suspend until the holder releases it.
        // This replaces the previous spin-wait (Task.sleep polling) pattern.
        if conversationCreationLocks[lockKey] == true {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                conversationCreationWaiters[lockKey, default: []].append(cont)
            }
        }
        conversationCreationLocks[lockKey] = true
        defer {
            conversationCreationLocks.removeValue(forKey: lockKey)
            // Resume the next waiter (FIFO) if any are queued.
            if var waiters = conversationCreationWaiters[lockKey], !waiters.isEmpty {
                let next = waiters.removeFirst()
                if waiters.isEmpty {
                    conversationCreationWaiters.removeValue(forKey: lockKey)
                } else {
                    conversationCreationWaiters[lockKey] = waiters
                }
                next.resume()
            }
        }

        // Check if this user already has a linked conversation
        if let existingID = try await sessionStore.conversationID(platform: message.platform, userID: message.platformUserID) {
            // Verify the conversation still exists
            if await conversationStore.load(id: existingID) != nil {
                try await sessionStore.touch(platform: message.platform, userID: message.platformUserID)
                return existingID
            }
        }

        // Create a new conversation tagged with the originating platform.
        let conv = Conversation(profileID: settingsStore.activeProfileID, sourcePlatform: message.platform)
        try await conversationStore.save(conv)

        // Link the platform user to this conversation
        try await sessionStore.link(
            platform: message.platform,
            userID: message.platformUserID,
            conversationID: conv.id,
            displayName: message.userName
        )

        BiscuitsLog.gateway.info("Created new conversation \(conv.id) for \(message.platform)/\(message.platformUserID)")
        return conv.id
    }

    // MARK: - Response Delivery

    private func deliverFinalResponse(conversation conv: Conversation, request: ActivePlatformRequest) async {
        guard let adapter = adapters[request.platform] else { return }

        // Extract the final assistant response
        let responseText = formatter.formatResponse(messages: conv.messages, platform: request.platform)
        let chunks = formatter.splitMessage(responseText, maxLength: adapter.maxMessageLength)

        if adapter.supportsMessageEditing, let sentID = request.sentMessageID {
            // Edit the placeholder with the first chunk
            if let firstChunk = chunks.first {
                try? await adapter.editMessage(id: sentID, chatID: request.chatID, newText: firstChunk)
            }
            // Send additional chunks as new messages
            for chunk in chunks.dropFirst() {
                _ = try? await adapter.sendMessage(chatID: request.chatID, text: chunk)
            }
        } else {
            // Send all chunks as new messages
            for chunk in chunks {
                _ = try? await adapter.sendMessage(chatID: request.chatID, text: chunk)
            }
        }
    }

    // MARK: - Streaming Delivery

    /// Called by AppCoordinator with throttled streaming text updates.
    /// Edits the placeholder message on platforms that support it.
    func deliverStreamingUpdate(text: String, conversationID: UUID?) {
        guard let conversationID,
              let request = activeRequests[conversationID],
              let adapter = adapters[request.platform],
              adapter.supportsMessageEditing,
              let sentID = request.sentMessageID,
              !text.trimmedBiscuitsValue.isEmpty else { return }

        let formatted = formatter.convertMarkdown(text, to: request.platform)
        let truncated: String
        if formatted.count > adapter.maxMessageLength - 20 {
            truncated = String(formatted.prefix(adapter.maxMessageLength - 20)) + "..."
        } else {
            truncated = formatted + " ..."
        }

        Task {
            try? await adapter.editMessage(id: sentID, chatID: request.chatID, newText: truncated)
        }
    }

    // MARK: - Helpers

    private func sendText(to message: PlatformMessage, text: String) async {
        guard let adapter = adapters[message.platform] else { return }
        _ = try? await adapter.sendMessage(chatID: message.platformChatID, text: text)
    }

    private func sendError(to message: PlatformMessage, text: String) async {
        await sendText(to: message, text: text)
    }

    // MARK: - Adapter Factory

    private func createAdapter(for platformID: String) -> (any PlatformAdapter)? {
        switch platformID {
        case "telegram":
            let token = KeychainHelper.shared.loadAPIKey(for: "gateway_telegram_token") ?? ""
            guard !token.isEmpty else {
                BiscuitsLog.gateway.error("Telegram adapter: no bot token configured")
                return nil
            }
            return TelegramAdapter(botToken: token)
        case "slack":
            let botToken = KeychainHelper.shared.loadAPIKey(for: "gateway_slack_bot_token") ?? ""
            let appToken = KeychainHelper.shared.loadAPIKey(for: "gateway_slack_app_token") ?? ""
            guard !botToken.isEmpty, !appToken.isEmpty else {
                BiscuitsLog.gateway.error("Slack adapter: missing bot or app token")
                return nil
            }
            return SlackAdapter(botToken: botToken, appToken: appToken)
        case "discord":
            let discordToken = KeychainHelper.shared.loadAPIKey(for: "gateway_discord_token") ?? ""
            guard !discordToken.isEmpty else {
                BiscuitsLog.gateway.error("Discord adapter: no bot token configured")
                return nil
            }
            return DiscordAdapter(botToken: discordToken)
        case "whatsapp":
            let waToken = KeychainHelper.shared.loadAPIKey(for: "gateway_whatsapp_token") ?? ""
            let waPhoneID = KeychainHelper.shared.loadAPIKey(for: "gateway_whatsapp_phone_id") ?? ""
            let waAppSecret = KeychainHelper.shared.loadAPIKey(for: "gateway_whatsapp_app_secret") ?? ""
            guard !waToken.isEmpty, !waPhoneID.isEmpty else {
                BiscuitsLog.gateway.error("WhatsApp adapter: missing token or phone number ID")
                return nil
            }
            return WhatsAppAdapter(accessToken: waToken, phoneNumberID: waPhoneID, appSecret: waAppSecret)
        default:
            return nil
        }
    }

    // MARK: - Tunnel Management

    func startTunnel(localPort: UInt16) async throws -> String {
        let tunnel = TunnelManager()
        self.tunnelManager = tunnel
        return try await tunnel.start(localPort: localPort)
    }

    func stopTunnel() async {
        await tunnelManager?.stop()
        tunnelManager = nil
    }
}
