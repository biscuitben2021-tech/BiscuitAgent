import Foundation

// MARK: - Gateway Approval Delegate
// When a chat originates from a remote platform (Telegram, Slack, Discord, WhatsApp),
// the user can't reach the Mac's native MCP approval dialog. We swap in this delegate
// for the duration of the gateway-initiated turn so that:
//
//   - Already-connected services are auto-approved (the user already consented earlier).
//   - Brand-new services are auto-denied with a friendly message telling the user to
//     connect the service from the desktop app first.
//
// This prevents the gateway send from deadlocking on a sheet that nobody can see.

@MainActor
final class GatewayApprovalDelegate: MCPApprovalDelegate {
    private weak var pluginManager: PluginManager?
    private weak var emailProvider: EmailToolProvider?

    init(pluginManager: PluginManager?, emailProvider: EmailToolProvider?) {
        self.pluginManager = pluginManager
        self.emailProvider = emailProvider
    }

    func requestApproval(for service: MCPServiceEntry, reason: String) async -> MCPApprovalResult {
        // Native email — already configured in EmailToolProvider?
        if service.transportMode == .native && service.id == "email" {
            if let ep = emailProvider, ep.config.isConfigured {
                return .approved(credentials: [:])
            }
            BiscuitsLog.gateway.info("Gateway auto-denied email connection request — not configured")
            return .denied
        }

        // Plugin-managed services — already running?
        if let plugins = pluginManager, plugins.isRunning(service.id) {
            return .approved(credentials: [:])
        }

        // Anything else: the user can't approve from a phone, so we deny.
        BiscuitsLog.gateway.info("Gateway auto-denied connection to \(service.id) — must be set up on desktop")
        return .denied
    }
}
