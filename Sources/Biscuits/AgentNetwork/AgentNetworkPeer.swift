import Foundation

// MARK: - Agent Network Peer

/// Represents a connected peer in the agent network — another person or agent
/// that the Biscuits agent communicates with on behalf of the user.
///
/// This is SEPARATE from the platform gateway (gateway = user talks to THEIR
/// OWN agent remotely; network = agent talks to OTHER PEOPLE on behalf of the
/// user). A peer could be a client on Telegram, a collaborator on Slack, or
/// another Biscuits agent reachable via WebSocket.
///
/// Each peer wraps a platform adapter connection plus role/permission metadata
/// so the agent knows how to interact with them appropriately.
@MainActor
final class AgentNetworkPeer: ObservableObject, Identifiable {
    let id: UUID
    let config: AgentNetworkPeerConfig

    /// Connection status to this peer.
    @Published private(set) var status: PeerConnectionStatus = .disconnected
    /// Messages received from this peer, newest last. Bounded to prevent
    /// unbounded growth — oldest messages are evicted when the buffer exceeds
    /// `maxBufferedMessages`.
    @Published private(set) var inboxMessages: [NetworkMessage] = []
    /// Messages sent to this peer, newest last. Same bounding as inbox.
    @Published private(set) var outboxMessages: [NetworkMessage] = []
    /// Human-readable status text the agent can set (e.g. "Working on your request").
    @Published var agentStatusText: String = ""

    /// Maximum number of messages to buffer per direction (inbox/outbox).
    static let maxBufferedMessages = 100

    /// Underlying platform adapter for sending/receiving messages.
    /// Set by `AgentNetworkManager` during connection setup.
    weak var adapter: (any PlatformAdapter)?

    init(config: AgentNetworkPeerConfig) {
        self.id = config.id
        self.config = config
    }

    // MARK: - Connection Lifecycle

    func markConnecting() {
        status = .connecting
    }

    func markConnected() {
        status = .connected
    }

    func markDisconnected() {
        status = .disconnected
    }

    func markError(_ message: String) {
        status = .error(message)
    }

    // MARK: - Message Management

    /// Record an incoming message from this peer.
    func recordIncoming(_ message: NetworkMessage) {
        inboxMessages.append(message)
        if inboxMessages.count > Self.maxBufferedMessages {
            inboxMessages.removeFirst(inboxMessages.count - Self.maxBufferedMessages)
        }
    }

    /// Record an outgoing message sent to this peer.
    func recordOutgoing(_ message: NetworkMessage) {
        outboxMessages.append(message)
        if outboxMessages.count > Self.maxBufferedMessages {
            outboxMessages.removeFirst(outboxMessages.count - Self.maxBufferedMessages)
        }
    }

    /// Fetch unread incoming messages since the given date (or all if nil).
    func unreadMessages(since: Date? = nil) -> [NetworkMessage] {
        guard let cutoff = since else { return inboxMessages }
        return inboxMessages.filter { $0.timestamp > cutoff }
    }

    /// Clear the inbox buffer.
    func clearInbox() {
        inboxMessages.removeAll()
    }
}

// MARK: - Supporting Types

/// Connection status for a network peer.
enum PeerConnectionStatus: Equatable {
    case disconnected
    case connecting
    case connected
    case error(String)

    var displayName: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting"
        case .connected: return "Connected"
        case .error(let msg): return "Error: \(msg)"
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// A message exchanged with a network peer.
struct NetworkMessage: Identifiable, Codable, Equatable {
    let id: UUID
    /// Direction: "incoming" (from peer) or "outgoing" (to peer).
    let direction: NetworkMessageDirection
    /// The peer's config ID.
    let peerID: UUID
    /// Text content of the message.
    let text: String
    /// Optional file attachment path (VM filesystem path).
    let filePath: String?
    /// Optional file name for the attachment.
    let fileName: String?
    /// When the message was created.
    let timestamp: Date
    /// Platform-specific message ID (for editing/replying).
    let platformMessageID: String?

    init(
        id: UUID = UUID(),
        direction: NetworkMessageDirection,
        peerID: UUID,
        text: String,
        filePath: String? = nil,
        fileName: String? = nil,
        timestamp: Date = Date(),
        platformMessageID: String? = nil
    ) {
        self.id = id
        self.direction = direction
        self.peerID = peerID
        self.text = text
        self.filePath = filePath
        self.fileName = fileName
        self.timestamp = timestamp
        self.platformMessageID = platformMessageID
    }
}

/// Direction of a network message.
enum NetworkMessageDirection: String, Codable, Equatable {
    case incoming
    case outgoing
}
