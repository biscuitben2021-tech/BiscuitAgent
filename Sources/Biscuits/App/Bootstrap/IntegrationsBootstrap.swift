import Foundation

/// Builds the integrations subsystem: email + calendar tool providers, the
/// plugin manager + custom (user-installed HTTP) tool manager, the cross-device
/// LocalServer + DevicePairingManager, and the multi-platform chat gateway
/// (Telegram / Discord / Slack / WhatsApp). Registers calendar / email /
/// MCP-connection tools with `chat.toolRouter`.
@MainActor
struct IntegrationsBootstrap {
    struct Bundle {
        let calendarTool: CalendarToolProvider
        let emailTool: EmailToolProvider
        let pluginManager: PluginManager
        let customToolManager: CustomToolManager
        let localServer: LocalServer
        let pairingManager: DevicePairingManager
        let chatPlatformGateway: ChatPlatformGateway?
    }

    // See `MemoryBootstrap` for the rationale on the sync (not `async`)
    // signature: `AppCoordinator.init` must be synchronous because
    // `@StateObject` requires it.
    static func build(
        settingsStore: BiscuitsSettingsStore,
        database: AgentDatabase?,
        chat: ChatViewModel
    ) -> Bundle {
        // Email & Calendar tools.
        let calTool = CalendarToolProvider()
        let emailProvider = EmailToolProvider(settingsStore: settingsStore, config: settingsStore.settings.emailConfig)
        chat.toolRouter.register(calTool)
        chat.toolRouter.register(emailProvider)

        // Plugin manager (MCP-style plugins backed by VMAppStore).
        let appStoreInstance = VMAppStore()
        let plugins = PluginManager(appStore: appStoreInstance, toolRouter: chat.toolRouter)

        // Custom (user-installed HTTP) tool manager. Loads any previously
        // installed manifests off disk and registers their bridges with the
        // same router used by built-in tools.
        let customTools = CustomToolManager(toolRouter: chat.toolRouter)
        // The assistant service injects the custom tool catalog into the system
        // prompt so the model knows what each manifest does, not just its raw
        // tool definitions.
        chat.assistantService.customToolManager = customTools

        // MCP connection tool — agent can request/list connections mid-conversation.
        let mcpTool = MCPConnectionTool(pluginManager: plugins)
        mcpTool.approvalDelegate = chat
        mcpTool.emailProvider = emailProvider
        mcpTool.settingsStore = settingsStore
        chat.toolRouter.register(mcpTool)
        chat.assistantService.pluginManager = plugins
        // Allow gateway-initiated turns to swap the approval delegate temporarily.
        chat.mcpConnectionTool = mcpTool

        // Start installed plugins in the background.
        Task { await plugins.startAllInstalled() }

        // Cross-device local server + pairing.
        let pairing = DevicePairingManager()
        let server = LocalServer()
        server.conversationStore = ConversationStore.shared
        server.chatVM = chat
        server.pairingManager = pairing

        // BUG FIX (2026-05-19 audit, HIGH): wire webhook-verification secrets
        // from the Keychain-backed CredentialStore onto LocalServer BEFORE
        // any webhook can land. Previously `LocalServer.whatsAppAppSecret`,
        // `whatsAppVerifyToken`, and `slackSigningSecret` were declared but
        // never assigned anywhere in `Sources/Biscuits/`. The HMAC checks
        // and the GET-challenge constant-time compare both fail closed on
        // an empty/nil secret, so every inbound `/webhook/whatsapp` POST
        // was 401'd at `verifyWhatsAppSignature` before the adapter could
        // see it. The adapter holds the same secret for its own internal
        // check; the server's copy is the symmetric outer gate that
        // `handleWebhook("whatsapp")` enforces before dispatch.
        //
        // For Slack the live impact is currently zero (the adapter ships
        // in Socket Mode so no HTTP webhook arrives), but the moment
        // someone adds an HTTP-event arm the missing wire-up would inherit
        // the unwired secret and reject every legitimate event.
        let waAppSecret = CredentialStore.shared.loadAPIKey(for: "gateway_whatsapp_app_secret") ?? ""
        if !waAppSecret.isEmpty {
            server.whatsAppAppSecret = waAppSecret
        }
        let waVerifyToken = CredentialStore.shared.loadAPIKey(for: "gateway_whatsapp_verify_token") ?? ""
        if !waVerifyToken.isEmpty {
            server.whatsAppVerifyToken = waVerifyToken
        }
        let slackSigningSecret = CredentialStore.shared.loadAPIKey(for: "gateway_slack_signing_secret") ?? ""
        if !slackSigningSecret.isEmpty {
            server.slackSigningSecret = slackSigningSecret
        }

        if settingsStore.settings.localServerEnabled {
            Task {
                try? server.start(port: settingsStore.settings.localServerPort)
            }
        }

        // Multi-platform chat gateway (Phase 8) — only when DB is available
        // (it needs the platform session store).
        let chatPlatformGateway: ChatPlatformGateway?
        if let db = database {
            let sessStore = PlatformSessionStore(database: db)
            let gw = ChatPlatformGateway(
                chatVM: chat,
                conversationStore: ConversationStore.shared,
                settingsStore: settingsStore,
                sessionStore: sessStore
            )
            // Auto-deny MCP connection requests originating from a gateway turn —
            // the remote user can't see the Mac approval dialog, so we degrade
            // gracefully instead of leaving the agent suspended on a dialog.
            gw.approvalDelegate = GatewayApprovalDelegate(
                pluginManager: plugins,
                emailProvider: emailProvider
            )
            // tunnelManager is initialized on demand when webhook platforms are enabled.
            server.chatPlatformGateway = gw
            // Wire the bridge so the post-turn artifact delivery pass can
            // materialise agent-side workspace files (images, PDFs,
            // archives, etc.) onto the host disk before uploading them
            // back to the originating chat platform. The bridge is owned by
            // VMState; the gateway holds a weak ref so the bridge can be
            // torn down independently at app shutdown.
            gw.agentBridge = chat.vmState?.linuxBridge
            chatPlatformGateway = gw

            // Start gateway if enabled.
            if settingsStore.settings.platformGateway.isEnabled {
                gw.start(enabledPlatforms: settingsStore.settings.platformGateway.enabledPlatforms)
            }
        } else {
            chatPlatformGateway = nil
        }

        return Bundle(
            calendarTool: calTool,
            emailTool: emailProvider,
            pluginManager: plugins,
            customToolManager: customTools,
            localServer: server,
            pairingManager: pairing,
            chatPlatformGateway: chatPlatformGateway
        )
    }
}
