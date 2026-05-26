import Foundation

// MARK: - Agent Network Bridge

/// Bridges between the agent pipeline and the agent network. Provides the
/// system prompt section that tells the agent about its network peers, and
/// handles routing incoming peer messages into the agent's conversation.
///
/// This is the glue between `AgentNetworkManager` (transport layer) and
/// `AssistantService` (agent loop). The bridge:
///
/// 1. Generates a system prompt section listing connected peers and their roles,
///    so the agent knows who it can communicate with.
/// 2. Subscribes to `AgentNetworkManager.onPeerMessage` to inject incoming
///    messages as context for the agent.
/// 3. Provides the `AgentNetworkToolProvider` with runtime state for tool execution.
@MainActor
final class AgentNetworkBridge: ObservableObject {
    private let manager: AgentNetworkManager
    private let settingsStore: BiscuitsSettingsStore

    /// Reference to the Linux bridge for file operations (sending files to peers).
    weak var linuxBridge: LinuxBridge?

    /// Queue of incoming messages that haven't been surfaced to the agent yet.
    /// The `network_receive_messages` tool drains this queue.
    @Published private(set) var pendingMessages: [NetworkMessage] = []

    /// Maximum pending messages before oldest are evicted.
    private static let maxPendingMessages = 50

    /// Per-bridge-instance UUID-to-opaque-token mapping for system-prompt
    /// surfacing. We replace the raw `peer.id.uuidString` in the system
    /// prompt with short opaque tokens like `peer_001` so a leaked system
    /// prompt (via prompt injection, log scrape, or training-data export)
    /// does not disclose the full set of network-peer UUIDs to the agent's
    /// adversary. The model uses the opaque token; this bridge resolves
    /// it back to the underlying UUID before calling the manager.
    ///
    /// The mapping is built lazily as peers are referenced in the system
    /// prompt — first reference gets `peer_001`, next gets `peer_002`,
    /// etc. The order is stable within a bridge instance (it follows
    /// `systemPromptSection`'s sort by `displayName`) but the tokens
    /// themselves carry zero semantic meaning, so revealing them doesn't
    /// leak UUIDs.
    private var peerTokenForward: [UUID: String] = [:]
    private var peerTokenReverse: [String: UUID] = [:]
    private var peerTokenCounter: Int = 0

    init(manager: AgentNetworkManager, settingsStore: BiscuitsSettingsStore) {
        self.manager = manager
        self.settingsStore = settingsStore

        // Subscribe to incoming peer messages
        manager.onPeerMessage = { [weak self] _, message in
            self?.handlePeerMessage(message)
        }
    }

    // MARK: - Opaque peer tokens

    /// Return the opaque token for `peerID`, allocating a new one on first
    /// reference. Stable across calls within a single bridge lifetime.
    func opaqueToken(for peerID: UUID) -> String {
        if let existing = peerTokenForward[peerID] { return existing }
        peerTokenCounter += 1
        let token = String(format: "peer_%03d", peerTokenCounter)
        peerTokenForward[peerID] = token
        peerTokenReverse[token] = peerID
        return token
    }

    /// Resolve an opaque token (or a raw UUID string for backward compat)
    /// to a UUID. Returns nil when neither form matches a known peer.
    func resolvePeerToken(_ raw: String) -> UUID? {
        if let mapped = peerTokenReverse[raw] { return mapped }
        // Backward compatibility: accept a raw UUID string and verify it
        // names an active peer. This keeps existing transcripts and any
        // out-of-band peer references working.
        if let uuid = UUID(uuidString: raw),
           manager.peer(for: uuid) != nil {
            return uuid
        }
        return nil
    }

    // MARK: - System Prompt Section

    /// Build the system prompt section that tells the agent about its network peers.
    /// Returns nil when the network is disabled or no peers are configured.
    func systemPromptSection() -> String? {
        let settings = settingsStore.settings
        guard settings.agentNetworkEnabled else { return nil }

        let activePeers = manager.peers.values.filter { $0.config.isActive }
        guard !activePeers.isEmpty else { return nil }

        var section = """
        ## Agent Network
        You have access to a network of external contacts. You can send messages, \
        share files, and receive instructions from these peers on behalf of the user.

        Connected peers:
        """

        for peer in activePeers.sorted(by: { $0.config.displayName < $1.config.displayName }) {
            let connected = peer.status.isConnected ? "connected" : "disconnected"
            // Use the opaque token (peer_001, peer_002, …) rather than the
            // raw UUID. A leaked system prompt should not disclose the
            // underlying UUID set. The model uses the token; the bridge
            // resolves it back via `resolvePeerToken`. Existing transcripts
            // with raw UUIDs continue to work — `resolvePeerToken` accepts
            // both forms.
            let token = opaqueToken(for: peer.id)
            section += """

            - **\(peer.config.displayName)** (\(peer.config.role.displayName), \(peer.config.platform), \(connected))
              ID: \(token)
              \(peer.config.role.description)
            """

            // Describe permissions
            let perms = peer.config.permissions
            var permList: [String] = []
            if perms.canSendMessages { permList.append("send messages") }
            if perms.canSendFiles { permList.append("send files") }
            if perms.canShareCode { permList.append("share code") }
            if perms.canReceiveMessages { permList.append("receive messages") }
            if perms.canReceiveFiles { permList.append("receive files") }
            section += "\n  Permissions: \(permList.joined(separator: ", "))"

            if !peer.agentStatusText.isEmpty {
                section += "\n  Current status: \(peer.agentStatusText)"
            }
        }

        // Note pending messages
        if !pendingMessages.isEmpty {
            section += "\n\nYou have \(pendingMessages.count) unread message(s) from peers. "
            section += "Use network_receive_messages to read them."
        }

        section += """

        \nUse the network_* tools to communicate:
        - network_send_message: Send a text message to a peer
        - network_send_file: Send a workspace file to a peer
        - network_list_peers: List all connected peers and their status
        - network_receive_messages: Read unread messages from peers
        - network_set_status: Update your status text for a peer
        """

        return section
    }

    // MARK: - Message Handling

    /// Handle an incoming message from a network peer.
    private func handlePeerMessage(_ message: NetworkMessage) {
        pendingMessages.append(message)
        if pendingMessages.count > Self.maxPendingMessages {
            pendingMessages.removeFirst(pendingMessages.count - Self.maxPendingMessages)
        }
    }

    /// Drain pending messages. Called by `network_receive_messages` tool.
    func drainPendingMessages(from peerID: UUID? = nil) -> [NetworkMessage] {
        if let id = peerID {
            let matching = pendingMessages.filter { $0.peerID == id }
            pendingMessages.removeAll { $0.peerID == id }
            return matching
        }
        let all = pendingMessages
        pendingMessages.removeAll()
        return all
    }
}
