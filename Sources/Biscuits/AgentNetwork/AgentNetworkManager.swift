import Foundation
import Combine

// MARK: - Agent Network Manager

/// Manages agent network connections — the system where the user's Biscuits
/// agent communicates with OTHER people on their behalf.
///
/// This is fundamentally different from `ChatPlatformGateway`:
///   - Gateway: user talks to THEIR OWN agent from a remote platform.
///   - Network: agent talks to OTHER PEOPLE on behalf of the user.
///
/// The manager maintains a pool of `AgentNetworkPeer` objects, each backed by
/// a platform adapter connection. Incoming messages from peers are buffered in
/// the peer's inbox and exposed via the `network_receive_messages` tool.
/// Outgoing messages are sent via the `network_send_message` tool.
///
/// Follows the same `@MainActor ObservableObject` pattern as `ChatPlatformGateway`.
@MainActor
final class AgentNetworkManager: ObservableObject {
    @Published private(set) var peers: [UUID: AgentNetworkPeer] = [:]
    @Published private(set) var isRunning: Bool = false

    private let settingsStore: BiscuitsSettingsStore
    private let gateway: ChatPlatformGateway?
    private var cancellables = Set<AnyCancellable>()

    /// Callback fired when a new message arrives from any peer. The bridge
    /// subscribes to this to inject messages into the agent pipeline.
    var onPeerMessage: ((AgentNetworkPeer, NetworkMessage) -> Void)?

    init(settingsStore: BiscuitsSettingsStore, gateway: ChatPlatformGateway?) {
        self.settingsStore = settingsStore
        self.gateway = gateway
    }

    // MARK: - Lifecycle

    /// Start the network manager. Creates peers from settings and connects them.
    func start() {
        guard !isRunning else { return }
        let settings = settingsStore.settings
        guard settings.agentNetworkEnabled else {
            BiscuitsLog.gateway.info("Agent Network is disabled in settings.")
            return
        }

        isRunning = true
        BiscuitsLog.gateway.info("Starting Agent Network with \(settings.agentNetworkPeers.count) configured peers")

        for config in settings.agentNetworkPeers where config.isActive {
            let peer = AgentNetworkPeer(config: config)
            peers[config.id] = peer
            connectPeer(peer)
        }
    }

    /// Stop the network manager and disconnect all peers.
    func stop() {
        BiscuitsLog.gateway.info("Stopping Agent Network")
        for (_, peer) in peers {
            peer.markDisconnected()
        }
        peers.removeAll()
        isRunning = false
        cancellables.removeAll()
    }

    // MARK: - Peer Management

    /// Add a new peer at runtime (e.g. from settings changes).
    func addPeer(config: AgentNetworkPeerConfig) {
        guard peers[config.id] == nil else { return }
        let peer = AgentNetworkPeer(config: config)
        peers[config.id] = peer
        if isRunning && config.isActive {
            connectPeer(peer)
        }
    }

    /// Remove a peer by ID.
    func removePeer(id: UUID) {
        guard let peer = peers.removeValue(forKey: id) else { return }
        peer.markDisconnected()
    }

    /// Get a peer by its UUID.
    func peer(for id: UUID) -> AgentNetworkPeer? {
        peers[id]
    }

    /// Get a peer by platform + identifier.
    func peer(platform: String, identifier: String) -> AgentNetworkPeer? {
        peers.values.first { $0.config.platform == platform && $0.config.identifier == identifier }
    }

    /// List all active, connected peers.
    func connectedPeers() -> [AgentNetworkPeer] {
        peers.values.filter { $0.status.isConnected }
    }

    // MARK: - Messaging

    /// Send a text message to a peer. Returns the platform message ID.
    func sendMessage(to peerID: UUID, text: String) async throws -> String {
        guard let peer = peers[peerID] else {
            throw AgentNetworkError.peerNotFound(peerID.uuidString)
        }
        guard peer.config.permissions.canSendMessages else {
            throw AgentNetworkError.permissionDenied("Not allowed to send messages to '\(peer.config.displayName)'")
        }
        guard peer.status.isConnected else {
            throw AgentNetworkError.peerNotConnected(peer.config.displayName)
        }
        guard let adapter = peer.adapter else {
            throw AgentNetworkError.adapterNotAvailable(peer.config.platform)
        }

        // Enforce message length limits
        let maxLen = peer.config.permissions.maxMessageLength > 0
            ? peer.config.permissions.maxMessageLength
            : adapter.maxMessageLength
        let truncatedText = text.count > maxLen ? String(text.prefix(maxLen)) : text

        let platformMsgID = try await adapter.sendMessage(chatID: peer.config.identifier, text: truncatedText)

        let message = NetworkMessage(
            direction: .outgoing,
            peerID: peerID,
            text: truncatedText,
            platformMessageID: platformMsgID
        )
        peer.recordOutgoing(message)

        BiscuitsLog.gateway.info("Sent message to peer '\(peer.config.displayName)' on \(peer.config.platform)")
        return platformMsgID
    }

    /// Send a file to a peer. Reads the file from the VM workspace and sends
    /// it as a text message with the file contents (platform file upload is
    /// not yet supported across all adapters).
    func sendFile(to peerID: UUID, filePath: String, bridge: LinuxBridge?) async throws -> String {
        guard let peer = peers[peerID] else {
            throw AgentNetworkError.peerNotFound(peerID.uuidString)
        }
        guard peer.config.permissions.canSendFiles else {
            throw AgentNetworkError.permissionDenied("Not allowed to send files to '\(peer.config.displayName)'")
        }
        guard peer.status.isConnected else {
            throw AgentNetworkError.peerNotConnected(peer.config.displayName)
        }
        guard let bridge = bridge else {
            throw AgentNetworkError.bridgeNotAvailable
        }

        // Read the file from the VM
        let result = await bridge.exec("cat '\(filePath)' 2>/dev/null", timeout: 10)
        let content = result.stdout
        guard !content.isEmpty else {
            throw AgentNetworkError.fileNotFound(filePath)
        }

        let fileName = (filePath as NSString).lastPathComponent
        let messageText = "File: \(fileName)\n```\n\(content)\n```"

        return try await sendMessage(to: peerID, text: messageText)
    }

    /// Receive pending messages from a specific peer or all peers.
    func receiveMessages(from peerID: UUID? = nil, since: Date? = nil) -> [NetworkMessage] {
        if let id = peerID, let peer = peers[id] {
            return peer.unreadMessages(since: since)
        }
        // All peers
        return peers.values
            .flatMap { $0.unreadMessages(since: since) }
            .sorted { $0.timestamp < $1.timestamp }
    }

    /// Update the agent's status text for a specific peer.
    func setStatus(for peerID: UUID, text: String) throws {
        guard let peer = peers[peerID] else {
            throw AgentNetworkError.peerNotFound(peerID.uuidString)
        }
        peer.agentStatusText = text
    }

    // MARK: - Connection Management

    /// Connect a single peer via its platform adapter.
    private func connectPeer(_ peer: AgentNetworkPeer) {
        peer.markConnecting()

        // Reuse existing gateway adapters when possible.
        // The agent network piggybacks on the same adapter pool the gateway uses,
        // but routes messages through a separate pipeline.
        if let existingAdapter = gateway?.adapters[peer.config.platform] {
            peer.adapter = existingAdapter
            peer.markConnected()
            BiscuitsLog.gateway.info("Agent Network peer '\(peer.config.displayName)' connected via existing \(peer.config.platform) adapter")
            return
        }

        // If no gateway adapter exists for this platform, create a standalone one.
        // For now, peers on platforms without an active gateway adapter are marked
        // as disconnected with a descriptive error.
        peer.markError("Platform adapter for '\(peer.config.platform)' is not running. Enable it in Platform Gateway settings.")
        BiscuitsLog.gateway.warning("Agent Network peer '\(peer.config.displayName)' could not connect: no \(peer.config.platform) adapter running")
    }

    /// Handle an incoming message from a platform adapter. Routes it to the
    /// appropriate peer based on chat ID matching.
    func handleIncomingMessage(platform: String, chatID: String, text: String, messageID: String?) {
        guard let peer = peer(platform: platform, identifier: chatID) else {
            // Not from a known network peer — ignore (it's probably a gateway message).
            return
        }
        guard peer.config.permissions.canReceiveMessages else {
            BiscuitsLog.gateway.info("Ignoring message from peer '\(peer.config.displayName)' — receive permission denied")
            return
        }

        let message = NetworkMessage(
            direction: .incoming,
            peerID: peer.id,
            text: text,
            platformMessageID: messageID
        )
        peer.recordIncoming(message)
        onPeerMessage?(peer, message)

        BiscuitsLog.gateway.info("Received message from network peer '\(peer.config.displayName)' on \(platform)")
    }
}

// MARK: - Errors

enum AgentNetworkError: LocalizedError {
    case peerNotFound(String)
    case peerNotConnected(String)
    case permissionDenied(String)
    case adapterNotAvailable(String)
    case bridgeNotAvailable
    case fileNotFound(String)
    case notEnabled

    var errorDescription: String? {
        switch self {
        case .peerNotFound(let id):
            return "Network peer '\(id)' not found. Use network_list_peers to see available peers."
        case .peerNotConnected(let name):
            return "Network peer '\(name)' is not connected."
        case .permissionDenied(let reason):
            return "Permission denied: \(reason)"
        case .adapterNotAvailable(let platform):
            return "No adapter available for platform '\(platform)'. Enable it in settings."
        case .bridgeNotAvailable:
            return "Linux bridge is not available — cannot read workspace files."
        case .fileNotFound(let path):
            return "File not found or empty: \(path)"
        case .notEnabled:
            return "Agent Network is not enabled. Enable it in Settings."
        }
    }
}
