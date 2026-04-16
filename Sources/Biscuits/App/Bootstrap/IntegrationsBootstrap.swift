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
