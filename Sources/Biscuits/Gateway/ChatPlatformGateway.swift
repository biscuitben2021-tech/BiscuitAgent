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

    /// AgentOS bridge for materialising agent-side workspace files to host
    /// URLs. Used by the post-turn artifact delivery pass to upload generated
    /// files (images, PDFs, archives, etc.) back to the platform.
    /// Wired by `IntegrationsBootstrap`. nil before the bridge boots —
    /// artifact delivery is a no-op in that window.
    weak var agentBridge: LinuxBridge?

    /// Optional network-peer manager. When set (wired in
    /// `IntegrationsBootstrap`), `handleIncoming` will ask the manager
    /// whether the inbound `(platform, chatID)` matches a configured
    /// network peer BEFORE falling through to gateway behaviour. When a
    /// peer match is found, the message is recorded into the peer's inbox
    /// and surfaced to the agent via `network_receive_messages` — it is
    /// NOT routed through the normal user-conversation path. This
    /// closes the dead-code gap where `AgentNetworkManager.handleIncomingMessage`
    /// was never called, so `network_receive_messages` always returned
    /// "No unread messages from network peers."
    weak var agentNetworkManager: AgentNetworkManager?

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

        // Network-peer demux: an inbound platform message whose
        // (platform, chatID) matches a configured network peer is NOT a
        // user conversation — it's a message between the agent and an
        // external person the user has whitelisted as a peer. Route it
        // into the peer's inbox so `network_receive_messages` surfaces
        // it, and stop here. The manager performs its own per-peer
        // active/permission checks so a deactivated peer's traffic still
        // gets dropped on the floor (rather than falling through to the
        // gateway path, which would surprise the user). When no peer
        // matches, fall through to the gateway path. (HIGH-4 fix —
        // `AgentNetworkManager.handleIncomingMessage` was dead code
        // before this wiring.)
        if let networkMgr = agentNetworkManager,
           networkMgr.peer(platform: message.platform, identifier: message.platformChatID) != nil {
            // HIGH fix (deep-bug-hunt): pass the individual sender's
            // userID so the network manager can authenticate that the
            // message actually came from the configured peer, not from
            // an arbitrary group member posting under the same chatID.
            networkMgr.handleIncomingMessage(
                platform: message.platform,
                chatID: message.platformChatID,
                senderUserID: message.platformUserID,
                text: message.text,
                messageID: message.platformMessageID
            )
            return
        }

        // SECURITY: Check per-platform user allowlist before processing.
        // When an allowlist is configured for a platform, only listed user IDs
        // may interact with the agent. Unlisted users get a rejection message.
        let gatewaySettings = settingsStore.settings.platformGateway
        if !gatewaySettings.isUserAuthorized(platform: message.platform, userID: message.platformUserID) {
            BiscuitsLog.gateway.warning("Rejected unauthorized user \(message.platformUserID) on \(message.platform)")
            await sendError(to: message, text: "Sorry, you are not authorized to use this agent. Contact the owner to add your user ID to the allowlist.")
            return
        }

        // BUG FIX (defensive): cap inbound text length BEFORE handing it to
        // the agent. Per-platform caps differ (Telegram 4096, Discord 2000,
        // WhatsApp 4096, Slack effectively unbounded for thread replies),
        // but a single 1 MB inbound message from any of them would burn the
        // conversation's token budget on one turn and OOM the system prompt.
        // 16 KB is well above every platform's normal outbound limit while
        // safely below any catastrophic single-turn cost.
        let inboundCap = 16 * 1024
        let safeMessage: PlatformMessage
        if message.text.count > inboundCap {
            BiscuitsLog.gateway.warning("Inbound message from \(message.platform)/\(message.platformUserID) truncated: \(message.text.count) → \(inboundCap)")
            let truncated = String(message.text.prefix(inboundCap)) + "\n\n[Truncated by gateway — exceeds \(inboundCap) chars]"
            safeMessage = PlatformMessage(
                platform: message.platform,
                platformUserID: message.platformUserID,
                platformChatID: message.platformChatID,
                platformMessageID: message.platformMessageID,
                text: truncated,
                attachments: message.attachments,
                replyToMessageID: message.replyToMessageID,
                timestamp: message.timestamp,
                userName: message.userName
            )
        } else {
            safeMessage = message
        }

        // Handle bot commands
        if safeMessage.isCommand {
            await handleCommand(safeMessage)
            return
        }

        // Resolve or create conversation
        let conversationID: UUID
        do {
            conversationID = try await resolveConversation(for: safeMessage)
        } catch {
            BiscuitsLog.gateway.error("Failed to resolve conversation: \(error.localizedDescription)")
            await sendError(to: safeMessage, text: "Sorry, I encountered an error setting up the conversation.")
            return
        }

        // Send typing indicator (best-effort, never throws back)
        if let adapter = adapters[safeMessage.platform] {
            try? await adapter.sendTypingIndicator(chatID: safeMessage.platformChatID)
        }

        // Track this as an active request for streaming
        var request = ActivePlatformRequest(
            platform: safeMessage.platform,
            chatID: safeMessage.platformChatID,
            conversationID: conversationID,
            replyToMessageID: safeMessage.platformMessageID
        )

        // For platforms that support editing, send an initial placeholder
        if let adapter = adapters[safeMessage.platform], adapter.supportsMessageEditing {
            do {
                let placeholderID = try await adapter.sendMessage(chatID: safeMessage.platformChatID, text: "...")
                request.sentMessageID = placeholderID
            } catch {
                BiscuitsLog.gateway.error("Failed to send placeholder: \(error.localizedDescription)")
            }
        }

        activeRequests[conversationID] = request
        // Guarantee cleanup even on early exits or unexpected errors below.
        defer { activeRequests.removeValue(forKey: conversationID) }

        // Snapshot the conversation's message count BEFORE the turn so we
        // can slice "the messages this turn produced" out of the result and
        // hand them to the artifact collector. Loading via the store (rather
        // than reading from chatVM) is safe because the gateway path is the
        // only mutator while the lock is held.
        let priorMessageCount = (await conversationStore.load(id: conversationID))?.messages.count ?? 0

        // Send through the agent pipeline. Wrap in a whole-turn timeout AND a
        // top-level catch so that any thrown error degrades to a polite reply
        // instead of leaving the bot silent or crashing the host.
        do {
            let chatVMRef = chatVM
            let approvalRef = approvalDelegate
            let messageText = safeMessage.text
            let messagePlatform = safeMessage.platform
            let conv = try await withThrowingTimeoutThrows(seconds: turnTimeoutSeconds) {
                try await chatVMRef.sendFromPlatform(
                    text: messageText,
                    conversationID: conversationID,
                    sourcePlatform: messagePlatform,
                    approvalDelegate: approvalRef
                )
            }
            await deliverFinalResponse(conversation: conv, request: request)
            // After the text response lands, walk the just-produced messages
            // for file-producing tool calls and upload each artifact to the
            // platform. Failures here are non-fatal — the user already has
            // the textual reply; missing the file delivery is a degradation
            // rather than a turn-level failure.
            await deliverArtifacts(conversation: conv,
                                   priorMessageCount: priorMessageCount,
                                   request: request)
        } catch is AssistantTimeoutError {
            BiscuitsLog.gateway.error("Gateway turn timed out after \(Int(self.turnTimeoutSeconds))s")
            await sendError(to: safeMessage, text: "That took too long — I gave up after \(Int(self.turnTimeoutSeconds))s. Try a smaller request or check the desktop app.")
        } catch is CancellationError {
            BiscuitsLog.gateway.warning("Gateway turn cancelled")
        } catch {
            // Log the full error details internally but send a generic message
            // to the external platform user. error.localizedDescription could
            // contain file paths, API error responses, or hostnames.
            BiscuitsLog.gateway.error("Agent error: \(error.localizedDescription)")
            await sendError(to: safeMessage, text: "Sorry, an internal error occurred. Please check the Biscuits desktop app for details.")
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

        // BUG FIX (third pass audit, HIGH): the prior lock-acquire dance had
        // a race. The old defer block did:
        //   1. `conversationCreationLocks.removeValue(forKey:)`
        //   2. resume next waiter (if any)
        // Between steps 1 and 2 the MainActor executor could service a brand
        // new caller that saw `lockHeld == false` (step 1 already ran), fell
        // through the suspend branch, set `locks[key] = true`, and started
        // its critical section. When the resumed waiter woke up from step 2
        // it ALSO fell through line `locks[key] = true` (already true) and
        // both callers ran concurrently with no mutual exclusion — the
        // TOCTOU this lock was meant to prevent.
        //
        // Fix: the defer path hands the lock DIRECTLY to the next waiter
        // (lock stays held across the handoff). A new caller arriving after
        // the waiter is resumed still sees `locks[key] == true` and
        // suspends. Only when NO waiter is queued does the defer clear the
        // lock entry, opening the fast path for the next caller.
        if conversationCreationLocks[lockKey] == true {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                conversationCreationWaiters[lockKey, default: []].append(cont)
            }
            // Lock was handed to us by the previous holder's defer — it is
            // already `true`. Skip the re-assignment so we don't create the
            // appearance of a fresh acquisition racing the handoff.
        } else {
            conversationCreationLocks[lockKey] = true
        }
        defer {
            // Hand off to the next queued waiter without dropping the lock.
            // If none are queued, clear the lock entry so the next cold
            // caller takes the fast path.
            if var waiters = conversationCreationWaiters[lockKey], !waiters.isEmpty {
                let next = waiters.removeFirst()
                if waiters.isEmpty {
                    conversationCreationWaiters.removeValue(forKey: lockKey)
                } else {
                    conversationCreationWaiters[lockKey] = waiters
                }
                // Do NOT remove `conversationCreationLocks[lockKey]` here —
                // the lock is being transferred to the resumed waiter.
                next.resume()
            } else {
                conversationCreationLocks.removeValue(forKey: lockKey)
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

    // MARK: - Artifact Delivery

    /// Walk the messages produced by the just-finished turn, identify any
    /// agent-created files (via `GatewayArtifactCollector`), download each
    /// from the agent workspace, and upload it to the originating platform
    /// using the adapter's `sendFile`. Best-effort throughout — we'd rather
    /// deliver 3 of 4 artifacts than fail the whole turn because one file
    /// got too big.
    private func deliverArtifacts(conversation conv: Conversation,
                                  priorMessageCount: Int,
                                  request: ActivePlatformRequest) async {
        guard let adapter = adapters[request.platform], adapter.supportsFileAttachments else {
            return  // Platform doesn't support file uploads — skip silently.
        }
        guard let bridge = agentBridge else {
            BiscuitsLog.gateway.debug("Skipping artifact delivery — agent bridge not yet wired")
            return
        }
        // Privacy gate: incognito and ephemeral conversations explicitly
        // opt out of persistence. Uploading the artifact to a third-party
        // chat platform IS persistence (the platform retains it
        // server-side). Skip artifact delivery on those conversations
        // even though the gateway path creates `.normal` conversations
        // by default — defense in depth keeps a future
        // privacy-mode-from-UI flow from accidentally leaking files.
        guard conv.privacy == .normal else {
            BiscuitsLog.gateway.debug("Skipping artifact delivery — conversation is \(conv.privacy.rawValue)")
            return
        }
        // Slice off the messages produced by THIS turn.
        guard priorMessageCount <= conv.messages.count else { return }
        let newMessages = Array(conv.messages.suffix(from: priorMessageCount))
        let artifacts = GatewayArtifactCollector.collect(from: newMessages)
        guard !artifacts.isEmpty else { return }

        BiscuitsLog.gateway.info("Gateway artifact delivery: \(artifacts.count) file(s) on \(request.platform)")

        for artifact in artifacts {
            // Pre-flight size check via fileInfo — saves the cost of
            // copying the full bytes into the host shared dir for an
            // artifact we'd just refuse to upload anyway. Best-effort:
            // if fileInfo fails (path missing, permissions), fall through
            // and let downloadFile surface the real error.
            // Compare in Int64 explicitly — `LinuxFileInfo.size` is Int64
            // and the cap is Int (which is Int64 on 64-bit but not portable).
            if let info = try? await bridge.fileInfo(artifact.agentPath),
               info.size > Int64(GatewayArtifactCollector.maxArtifactSize) {
                let mb = Int(info.size / (1024 * 1024))
                BiscuitsLog.gateway.warning("Skipping artifact \(artifact.displayName): \(info.size) bytes exceeds \(GatewayArtifactCollector.maxArtifactSize) cap")
                _ = try? await adapter.sendMessage(
                    chatID: request.chatID,
                    text: "📎 \(artifact.displayName) was created but is too large to send (\(mb) MB)."
                )
                continue
            }

            do {
                // Materialise agent-side file as a host URL inside the
                // shared download staging dir.
                let localURL = try await bridge.downloadFile(from: artifact.agentPath)
                defer { bridge.cleanupDownload(localURL) }

                let caption = "📎 \(artifact.displayName)"
                try await adapter.sendFile(
                    chatID: request.chatID,
                    fileURL: localURL,
                    caption: caption,
                    kind: artifact.kind
                )
            } catch {
                BiscuitsLog.gateway.warning("Failed to deliver artifact \(artifact.agentPath): \(error.localizedDescription)")
                // Best-effort fallback: tell the user the file was created
                // but couldn't be delivered. Keeps the chat trustworthy.
                _ = try? await adapter.sendMessage(
                    chatID: request.chatID,
                    text: "📎 \(artifact.displayName) created in workspace (delivery failed)."
                )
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
            let token = CredentialStore.shared.loadAPIKey(for: "gateway_telegram_token") ?? ""
            guard !token.isEmpty else {
                BiscuitsLog.gateway.error("Telegram adapter: no bot token configured")
                return nil
            }
            return TelegramAdapter(botToken: token)
        case "slack":
            let botToken = CredentialStore.shared.loadAPIKey(for: "gateway_slack_bot_token") ?? ""
            let appToken = CredentialStore.shared.loadAPIKey(for: "gateway_slack_app_token") ?? ""
            guard !botToken.isEmpty, !appToken.isEmpty else {
                BiscuitsLog.gateway.error("Slack adapter: missing bot or app token")
                return nil
            }
            return SlackAdapter(botToken: botToken, appToken: appToken)
        case "discord":
            let discordToken = CredentialStore.shared.loadAPIKey(for: "gateway_discord_token") ?? ""
            guard !discordToken.isEmpty else {
                BiscuitsLog.gateway.error("Discord adapter: no bot token configured")
                return nil
            }
            return DiscordAdapter(botToken: discordToken)
        case "whatsapp":
            let waToken = CredentialStore.shared.loadAPIKey(for: "gateway_whatsapp_token") ?? ""
            let waPhoneID = CredentialStore.shared.loadAPIKey(for: "gateway_whatsapp_phone_id") ?? ""
            let waAppSecret = CredentialStore.shared.loadAPIKey(for: "gateway_whatsapp_app_secret") ?? ""
            // BUG FIX (security): app_secret is MANDATORY per the project guardrails ("WhatsApp + Slack
            // HMAC verification mandatory and computed over raw request bytes"). Refusing
            // to start without it prevents a silent-failure mode where the adapter shows
            // .connected but every webhook is fail-closed-rejected by verifySignature,
            // leaving the user wondering why messages never arrive. Fail fast & loud.
            guard !waToken.isEmpty, !waPhoneID.isEmpty, !waAppSecret.isEmpty else {
                BiscuitsLog.gateway.error("WhatsApp adapter: missing token, phone number ID, or app secret (all three are required — app secret is needed for mandatory webhook signature verification)")
                return nil
            }
            return WhatsAppAdapter(accessToken: waToken, phoneNumberID: waPhoneID, appSecret: waAppSecret)
        case "wecom":
            // WeChat Work / 企业微信. Five secrets (see WeChatWorkAdapter.swift
            // header comment for setup). All five must be present — the
            // adapter is webhook-driven and a missing signing token would
            // trigger fail-closed rejection on every inbound message.
            let corpID  = CredentialStore.shared.loadAPIKey(for: "gateway_wecom_corp_id")     ?? ""
            let secret  = CredentialStore.shared.loadAPIKey(for: "gateway_wecom_corp_secret") ?? ""
            let agentID = CredentialStore.shared.loadAPIKey(for: "gateway_wecom_agent_id")    ?? ""
            let token   = CredentialStore.shared.loadAPIKey(for: "gateway_wecom_token")       ?? ""
            let aesKey  = CredentialStore.shared.loadAPIKey(for: "gateway_wecom_aes_key")     ?? ""
            guard !corpID.isEmpty, !secret.isEmpty, !agentID.isEmpty,
                  !token.isEmpty, !aesKey.isEmpty else {
                BiscuitsLog.gateway.error("WeCom adapter: one or more required secrets missing (corp_id, corp_secret, agent_id, token, aes_key)")
                return nil
            }
            return WeChatWorkAdapter(
                corpID: corpID, corpSecret: secret, agentID: agentID,
                token: token, aesKey: aesKey
            )
        default:
            return nil
        }
    }

    // MARK: - Tunnel Management

    func startTunnel(localPort: UInt16) async throws -> String {
        // Double-start guard. A concurrent `startTunnel` call (e.g. a
        // double-clicked "Enable Tunnel" button) would otherwise:
        //   (1) allocate a fresh TunnelManager actor,
        //   (2) overwrite `self.tunnelManager`, orphaning the prior one,
        //   (3) leave the prior cloudflared subprocess running with no
        //       reference, leaking it forever.
        // If a tunnel is already running, return its existing URL.
        if let existing = self.tunnelManager,
           let url = await existing.publicURL {
            return url
        }
        // If a TunnelManager exists but didn't resolve a URL (still starting
        // or stopped), tear it down before spinning a new one so we don't
        // leak the subprocess.
        if let existing = self.tunnelManager {
            await existing.stop()
            self.tunnelManager = nil
        }
        let tunnel = TunnelManager()
        self.tunnelManager = tunnel
        return try await tunnel.start(localPort: localPort)
    }

    func stopTunnel() async {
        await tunnelManager?.stop()
        tunnelManager = nil
    }
}
