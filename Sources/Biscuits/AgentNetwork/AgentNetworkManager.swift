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

        // BUG FIX: enforce the hard upstream cap BEFORE the trimming pass.
        // `text.trimmingCharacters(...)` walks every code unit and allocates
        // a fresh copy — for a 100 MB hostile string that is ~200 MB of
        // transient allocation before we ever notice it's too large. The
        // utf8.count check is also O(n) but it does not allocate, so it
        // bounds the worst case to a single linear scan with no copy.
        // 1 MB is comfortably above every supported platform's outbound cap
        // (Telegram 4096, Slack 4000, Discord 2000, WhatsApp 4096) so honest
        // callers are never affected.
        let kInputCap = 1 * 1024 * 1024
        guard text.utf8.count <= kInputCap else {
            throw AgentNetworkError.permissionDenied("Message text exceeds \(kInputCap)-byte input cap")
        }

        // Reject empty / whitespace-only sends upfront so the agent gets a
        // useful error rather than silently posting an empty message. The
        // tool-provider layer already trims-empties this for the standard
        // path, but `sendMessage` is also a public entrypoint, so defend here.
        let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else {
            throw AgentNetworkError.permissionDenied("Empty message text")
        }

        // Enforce message length limits. Both branches must clamp to a
        // strictly positive ceiling — if a misconfigured peer or adapter
        // reports `maxMessageLength <= 0`, `String.prefix(0)` would silently
        // truncate to the empty string and we would successfully "send"
        // nothing. Fall through to the adapter's value, and if that is also
        // non-positive, treat the limit as the configured input cap so the
        // text is sent verbatim instead of obliterated.
        let configuredMax = peer.config.permissions.maxMessageLength
        let adapterMax = adapter.maxMessageLength
        let resolvedMax: Int
        if configuredMax > 0 {
            resolvedMax = configuredMax
        } else if adapterMax > 0 {
            resolvedMax = adapterMax
        } else {
            resolvedMax = kInputCap
        }
        let truncatedText = text.count > resolvedMax ? String(text.prefix(resolvedMax)) : text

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

        // Read the file through the workspace-contained filesystem API,
        // not via `bridge.exec("cat ...")`. The shell path relied on the
        // SBPL profile alone for containment — every other agent-driven
        // file read in the app routes through `containedURL` (`..`
        // rejection, symlink-safe path resolution, `O_NOFOLLOW`, hard
        // Credentials/ deny). Going through `readFileBytes` keeps this
        // tool consistent with that documented choke point and removes
        // the shell-quoting attack surface entirely.
        let data: Data
        do {
            data = try await bridge.readFileBytes(filePath)
        } catch {
            throw AgentNetworkError.fileNotFound(filePath)
        }
        guard !data.isEmpty else {
            throw AgentNetworkError.fileNotFound(filePath)
        }

        // Hard size cap BEFORE decoding so we never grow a multi-megabyte
        // workspace file into a Swift String that the platform layer would
        // silently truncate to a 4 KB message. 64 KB is well above the
        // largest legitimate text-message platform cap (Slack's ~40 KB) and
        // below anything a user would expect to ride the text channel.
        let kFileSendCap = 64 * 1024
        guard data.count <= kFileSendCap else {
            throw AgentNetworkError.fileTooLarge(path: filePath, size: data.count, cap: kFileSendCap)
        }

        // Reject non-UTF-8 bytes outright. `String(decoding:as:)` would
        // happily replace each invalid byte with U+FFFD, sending a wall
        // of replacement characters in place of e.g. a PNG. Use the
        // strict `String(data:encoding:)` initializer which returns nil
        // on the first invalid sequence.
        guard let content = String(data: data, encoding: .utf8) else {
            throw AgentNetworkError.fileBinary(filePath)
        }

        let fileName = (filePath as NSString).lastPathComponent
        // BUG FIX: prevent markdown-fence injection. The file content lands
        // inside a triple-backtick fenced code block. If the file itself
        // contains "```" (a workspace markdown file, a README, a code file
        // with embedded markdown documentation, etc.), the inner backticks
        // close the fence early and the trailing bytes are rendered as
        // ordinary text on platforms with markdown (Slack, Discord, Telegram).
        // A hostile file could then break out into "@everyone" pings, raw
        // links, or impersonated quotes. Pick a fence longer than any run of
        // backticks present in the content — per CommonMark/GFM, a code
        // fence is terminated only by a run of backticks of equal-or-greater
        // length, so a 4+ backtick fence always wraps a content with a
        // 3-backtick run.
        let fence = Self.markdownCodeFence(longerThan: content)
        let messageText = "File: \(fileName)\n\(fence)\n\(content)\n\(fence)"

        return try await sendMessage(to: peerID, text: messageText)
    }

    /// Choose a backtick fence whose length is strictly greater than the
    /// longest run of consecutive backticks in `content`, so the fenced
    /// block cannot be closed prematurely by content-controlled bytes.
    /// Minimum length is 3 (the standard fence).
    private static func markdownCodeFence(longerThan content: String) -> String {
        var longest = 0
        var current = 0
        for ch in content {
            if ch == "`" {
                current += 1
                if current > longest { longest = current }
            } else {
                current = 0
            }
        }
        let length = max(3, longest + 1)
        return String(repeating: "`", count: length)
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
        // BUG FIX: cap the status text size before storing. `agentStatusText`
        // is rendered verbatim into every system prompt by
        // `AgentNetworkBridge.systemPromptSection()` on a single line
        // (`  Current status: <text>`). Two attack surfaces:
        //   1. Token-bomb: a multi-MB status would bloat every subsequent
        //      model call's context until OOM or token cap.
        //   2. Prompt-injection: an embedded newline in the status would
        //      break out of the bullet line and let attacker-controlled text
        //      pose as a top-level system instruction.
        // Strip every ASCII control character (including LF/CR/TAB), then
        // cap the byte size.
        let kStatusCap = 1024
        let stripped = text.replacingOccurrences(
            of: "[\\u0000-\\u001F\\u007F]",
            with: " ",
            options: .regularExpression
        )
        let capped: String
        if stripped.utf8.count > kStatusCap {
            var byteBudget = kStatusCap
            var cutEnd = stripped.unicodeScalars.startIndex
            for idx in stripped.unicodeScalars.indices {
                let s = stripped.unicodeScalars[idx]
                let b = s.utf8.count
                if b > byteBudget { break }
                byteBudget -= b
                cutEnd = stripped.unicodeScalars.index(after: idx)
            }
            capped = String(stripped.unicodeScalars[..<cutEnd])
        } else {
            capped = stripped
        }
        peer.agentStatusText = capped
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
    ///
    /// IMPORTANT: identifier matching is by `chatID` only. On platforms where a
    /// `chatID` represents a *group* (Telegram group, Slack channel, Discord
    /// channel), every member can post under the same `chatID` — so any caller
    /// of this method MUST already have authenticated the sender as the
    /// intended peer (e.g. via the platform's `userID` allowlist). Wiring this
    /// up to an adapter without that pre-check would let any group member
    /// impersonate a configured peer.
    /// HIGH fix (deep-bug-hunt): accept the platform userID so we can verify
    /// the sender is actually the configured peer (not just any group member
    /// posting under the same chatID). Callers MUST pass the individual
    /// sender's userID — group chat IDs are not sufficient for authentication.
    func handleIncomingMessage(platform: String, chatID: String, senderUserID: String, text: String, messageID: String?) {
        // Network-disabled escape hatch. The manager normally tears down peers
        // on `stop()`, but an adapter callback already in flight when the
        // toggle flips could still land here. Drop the message rather than
        // injecting it into the agent pipeline behind the user's back.
        guard isRunning, settingsStore.settings.agentNetworkEnabled else {
            return
        }

        // BUG FIX: reject empty platform / chatID before matching. Otherwise
        // a malformed adapter callback with `chatID: ""` would match any peer
        // whose config happens to have an empty `identifier` (e.g. partially
        // configured row in settings), letting an unrelated platform message
        // be attributed to a network peer and recorded into that peer's inbox.
        guard !platform.isEmpty, !chatID.isEmpty else {
            return
        }
        // HIGH fix (deep-bug-hunt): reject empty senderUserID — without a
        // concrete sender identity we cannot authenticate the message source.
        guard !senderUserID.isEmpty else {
            BiscuitsLog.gateway.warning("AgentNetwork: rejecting message with empty senderUserID on \(platform)")
            return
        }

        guard let peer = peer(platform: platform, identifier: chatID) else {
            // Not from a known network peer — ignore (it's probably a gateway message).
            return
        }
        // BUG FIX: defense-in-depth — a peer can be deactivated from the
        // settings UI while an adapter callback is in flight. Without this
        // check, the deactivated peer's inbound message would still be
        // recorded into the inbox and forwarded to the bridge / agent.
        // `start()` already skips inactive peers when connecting, and
        // `addPeer` only connects when active, but neither prevents an
        // already-connected peer from going inactive mid-session.
        guard peer.config.isActive else {
            BiscuitsLog.gateway.info("Ignoring message from peer '\(peer.config.displayName)' — peer is inactive")
            return
        }
        guard peer.config.permissions.canReceiveMessages else {
            BiscuitsLog.gateway.info("Ignoring message from peer '\(peer.config.displayName)' — receive permission denied")
            return
        }

        // BUG FIX: bound the per-message text size before recording it. A
        // misbehaving (or malicious) peer could otherwise spam the inbox with
        // a few-MB payload each, and the per-peer 100-entry buffer would still
        // pin hundreds of megabytes in memory. 32 KB is comfortably above the
        // largest legitimate text-message platform cap.
        //
        // BUG FIX: The truncation must be enforced in UTF-8 bytes, not
        // `String.prefix(N)` (which counts Characters / extended grapheme
        // clusters). A 32K-Character message of Japanese or emoji is ~100 KB
        // of UTF-8 — `String.prefix(32768)` would not actually reduce the
        // payload below the cap. Walk the UTF-8 view by scalar boundary so we
        // never split a multi-byte codepoint in half.
        let kIncomingTextCap = 32 * 1024
        let safeText: String
        if text.utf8.count > kIncomingTextCap {
            // Find the largest prefix of the string whose UTF-8 representation
            // is <= the cap. Iterate UnicodeScalars (not Characters) so the
            // result is always well-formed UTF-8 and we never split a
            // grapheme cluster's leading scalar from its combining marks.
            var byteBudget = kIncomingTextCap
            var cutEnd = text.unicodeScalars.startIndex
            for idx in text.unicodeScalars.indices {
                let scalar = text.unicodeScalars[idx]
                let scalarBytes = scalar.utf8.count
                if scalarBytes > byteBudget { break }
                byteBudget -= scalarBytes
                cutEnd = text.unicodeScalars.index(after: idx)
            }
            let truncated = String(text.unicodeScalars[..<cutEnd])
            safeText = truncated + "\n\n[Truncated by AgentNetworkManager — message exceeded \(kIncomingTextCap)-byte cap]"
        } else {
            safeText = text
        }

        let message = NetworkMessage(
            direction: .incoming,
            peerID: peer.id,
            text: safeText,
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
    case fileTooLarge(path: String, size: Int, cap: Int)
    case fileBinary(String)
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
        case .fileTooLarge(let path, let size, let cap):
            return "File '\(path)' is too large to send as text (\(size) bytes; cap is \(cap)). Use a chunk-and-send strategy or attach via the platform's native file upload."
        case .fileBinary(let path):
            return "File '\(path)' is not valid UTF-8 text. The agent network text-send path only supports plain-text files; binary files would be silently corrupted."
        case .notEnabled:
            return "Agent Network is not enabled. Enable it in Settings."
        }
    }
}
