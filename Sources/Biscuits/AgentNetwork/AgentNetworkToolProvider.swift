import Foundation

// MARK: - Agent Network Tool Provider

/// Exposes network communication tools to the agent:
///   - `network_send_message` — Send a text message to a network peer
///   - `network_send_file` — Send a workspace file to a network peer
///   - `network_list_peers` — List all configured peers and their status
///   - `network_receive_messages` — Read unread messages from peers
///   - `network_set_status` — Update the agent's status text for a peer
///
/// All tools enforce per-peer permissions configured in `AgentNetworkPeerConfig`.
@MainActor
final class AgentNetworkToolProvider: AgentToolProvider {
    let appID = "agent_network"
    let providedToolNames = [
        "network_send_message",
        "network_send_file",
        "network_list_peers",
        "network_receive_messages",
        "network_set_status"
    ]
    let toolVersion = "1.0.0"

    private let manager: AgentNetworkManager
    private let bridge: AgentNetworkBridge

    /// Reference to the Linux bridge for reading files to send.
    weak var linuxBridge: LinuxBridge?

    init(manager: AgentNetworkManager, bridge: AgentNetworkBridge) {
        self.manager = manager
        self.bridge = bridge
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(
                name: "network_send_message",
                description: "Send a text message to a network peer (another person or agent). The peer must be configured and connected. Messages are sent via the peer's platform (Telegram, Slack, etc.).",
                schema: h.schema(properties: [
                    "peer_id": h.stringProp("Opaque peer token (e.g. peer_001) as shown in the system prompt or network_list_peers output. Raw UUIDs are also accepted for backward compatibility."),
                    "message": h.stringProp("The text message to send.")
                ], required: ["peer_id", "message"]),
                format: format
            ),
            h.tool(
                name: "network_send_file",
                description: "Send a file from the workspace to a network peer. The file is read from the VM filesystem and sent as a text message with the contents.",
                schema: h.schema(properties: [
                    "peer_id": h.stringProp("Opaque peer token (e.g. peer_001) to send the file to. Raw UUIDs are also accepted for backward compatibility."),
                    "file_path": h.stringProp("Absolute path to the file in the VM workspace (e.g. /root/Workspace/report.md).")
                ], required: ["peer_id", "file_path"]),
                format: format
            ),
            h.tool(
                name: "network_list_peers",
                description: "List all configured network peers with their status, role, and permissions. Use this to discover who you can communicate with.",
                schema: h.schema(properties: [:]),
                format: format
            ),
            h.tool(
                name: "network_receive_messages",
                description: "Read unread messages from network peers. Returns all pending messages and clears the queue. Optionally filter by peer ID.",
                schema: h.schema(properties: [
                    "peer_id": h.stringProp("Optional: opaque peer token (e.g. peer_001) for a specific peer to receive messages from. Omit to get messages from all peers. Raw UUIDs are also accepted for backward compatibility.")
                ]),
                format: format
            ),
            h.tool(
                name: "network_set_status",
                description: "Update your status text for a specific peer. The status is visible in the network dashboard and can be queried by the peer's platform (if supported).",
                schema: h.schema(properties: [
                    "peer_id": h.stringProp("Opaque peer token (e.g. peer_001) of the peer to update status for. Raw UUIDs are also accepted for backward compatibility."),
                    "status": h.stringProp("Status text (e.g. 'Working on your request', 'Task complete', 'Waiting for input').")
                ], required: ["peer_id", "status"]),
                format: format
            )
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()

        switch input.toolName {
        case "network_send_message":
            return await executeSendMessage(input, start: start)
        case "network_send_file":
            return await executeSendFile(input, start: start)
        case "network_list_peers":
            return executeListPeers(start: start)
        case "network_receive_messages":
            return executeReceiveMessages(input, start: start)
        case "network_set_status":
            return executeSetStatus(input, start: start)
        default:
            return .failure(
                .permanent("Unknown tool: \(input.toolName)"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
    }

    // MARK: - Tool Implementations

    private func executeSendMessage(_ input: AgentToolInput, start: Date) async -> AgentToolOutput {
        guard let peerIDStr = input.parameters["peer_id"]?.stringValue,
              let peerID = bridge.resolvePeerToken(peerIDStr) else {
            return .failure(
                .permanent("Missing or invalid 'peer_id' parameter (expected opaque token like peer_001 or a known peer UUID)."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        guard let message = input.parameters["message"]?.stringValue,
              !message.trimmedBiscuitsValue.isEmpty else {
            return .failure(
                .permanent("Missing or empty 'message' parameter."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        do {
            let msgID = try await manager.sendMessage(to: peerID, text: message)
            let peerName = manager.peer(for: peerID)?.config.displayName ?? peerIDStr
            return .success(
                .text("Message sent to \(peerName) (platform message ID: \(msgID))"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        } catch {
            return .failure(
                .permanent(error.localizedDescription),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
    }

    private func executeSendFile(_ input: AgentToolInput, start: Date) async -> AgentToolOutput {
        guard let peerIDStr = input.parameters["peer_id"]?.stringValue,
              let peerID = bridge.resolvePeerToken(peerIDStr) else {
            return .failure(
                .permanent("Missing or invalid 'peer_id' parameter (expected opaque token like peer_001 or a known peer UUID)."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        guard let filePath = input.parameters["file_path"]?.stringValue,
              !filePath.trimmedBiscuitsValue.isEmpty else {
            return .failure(
                .permanent("Missing or empty 'file_path' parameter."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        do {
            let msgID = try await manager.sendFile(to: peerID, filePath: filePath, bridge: linuxBridge)
            let peerName = manager.peer(for: peerID)?.config.displayName ?? peerIDStr
            let fileName = (filePath as NSString).lastPathComponent
            return .success(
                .text("File '\(fileName)' sent to \(peerName) (platform message ID: \(msgID))"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        } catch {
            return .failure(
                .permanent(error.localizedDescription),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
    }

    private func executeListPeers(start: Date) -> AgentToolOutput {
        let allPeers = manager.peers.values.sorted { $0.config.displayName < $1.config.displayName }

        if allPeers.isEmpty {
            return .success(
                .text("No network peers configured. Add peers in Settings > Agent Network."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        var output = "Network Peers (\(allPeers.count)):\n\n"
        for peer in allPeers {
            let config = peer.config
            output += "- **\(config.displayName)** [\(peer.status.displayName)]\n"
            // Surface the opaque token (peer_001 etc) rather than the raw
            // UUID to align with the system prompt and avoid bleeding
            // UUIDs into tool-result content that may be persisted to
            // replay logs / training data / FTS5 index.
            output += "  ID: \(bridge.opaqueToken(for: peer.id))\n"
            // HIGH fix (deep-bug-hunt): strip config.identifier (platform-
            // native chat/channel/user ID) from tool output to prevent PII
            // (phone numbers, Slack channel IDs, Discord snowflakes) from
            // leaking into replay logs, FTS5 index, and training data.
            output += "  Platform: \(config.platform)\n"
            output += "  Role: \(config.role.displayName) — \(config.role.description)\n"

            let perms = config.permissions
            var permList: [String] = []
            if perms.canSendMessages { permList.append("send_messages") }
            if perms.canSendFiles { permList.append("send_files") }
            if perms.canShareCode { permList.append("share_code") }
            if perms.canReceiveMessages { permList.append("receive_messages") }
            if perms.canReceiveFiles { permList.append("receive_files") }
            output += "  Permissions: \(permList.joined(separator: ", "))\n"

            let inboxCount = peer.inboxMessages.count
            let outboxCount = peer.outboxMessages.count
            output += "  Messages: \(inboxCount) received, \(outboxCount) sent\n"

            if !peer.agentStatusText.isEmpty {
                output += "  Agent status: \(peer.agentStatusText)\n"
            }
            output += "\n"
        }
        return .success(
            .text(output),
            metadata: .measured(start: start, toolVersion: toolVersion)
        )
    }

    private func executeReceiveMessages(_ input: AgentToolInput, start: Date) -> AgentToolOutput {
        let peerID: UUID?
        // BUG FIX: previously, if `peer_id` was supplied but did not parse as a
        // valid UUID, `peerID` silently fell through to `nil` and we drained
        // EVERY peer's messages instead of just the requested one. That is a
        // cross-peer information leak — the caller asked for messages from
        // peer X but received messages from peers A, B, C, … as well. Reject
        // the call with a permanent failure when the supplied id is malformed.
        //
        // Accept either an opaque token (peer_001) or a raw UUID via
        // `bridge.resolvePeerToken`. The same cross-peer leak applies:
        // unrecognised token must hard-fail, not silently fall through.
        if let idStr = input.parameters["peer_id"]?.stringValue,
           !idStr.trimmedBiscuitsValue.isEmpty {
            guard let parsed = bridge.resolvePeerToken(idStr.trimmedBiscuitsValue) else {
                return .failure(
                    .permanent("Invalid 'peer_id' parameter — must be an opaque peer token (peer_NNN) or a known peer UUID."),
                    metadata: .measured(start: start, toolVersion: toolVersion)
                )
            }
            peerID = parsed
        } else {
            peerID = nil
        }

        let messages = bridge.drainPendingMessages(from: peerID)

        if messages.isEmpty {
            return .success(
                .text("No unread messages from network peers."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        let formatter = ISO8601DateFormatter()
        var output = "Unread Messages (\(messages.count)):\n\n"
        for msg in messages {
            // HIGH fix (deep-bug-hunt): never echo raw UUIDs into tool output.
            let peerName = manager.peer(for: msg.peerID)?.config.displayName ?? "peer"
            let time = formatter.string(from: msg.timestamp)
            output += "[\(time)] From: \(peerName)\n"
            output += msg.text + "\n"
            if let file = msg.fileName {
                output += "  Attachment: \(file)\n"
            }
            output += "\n"
        }
        return .success(
            .text(output),
            metadata: .measured(start: start, toolVersion: toolVersion)
        )
    }

    private func executeSetStatus(_ input: AgentToolInput, start: Date) -> AgentToolOutput {
        guard let peerIDStr = input.parameters["peer_id"]?.stringValue,
              let peerID = bridge.resolvePeerToken(peerIDStr) else {
            return .failure(
                .permanent("Missing or invalid 'peer_id' parameter (expected opaque token like peer_001 or a known peer UUID)."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
        guard let status = input.parameters["status"]?.stringValue else {
            return .failure(
                .permanent("Missing 'status' parameter."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        do {
            try manager.setStatus(for: peerID, text: status)
            let peerName = manager.peer(for: peerID)?.config.displayName ?? peerIDStr
            return .success(
                .text("Status updated for \(peerName): \(status)"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        } catch {
            return .failure(
                .permanent(error.localizedDescription),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }
    }

    // MARK: - VMAppToolProvider

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "network_send_message":
            return "Send message to network peer"
        case "network_send_file":
            let file = call.arguments["file_path"]?.stringValue ?? "file"
            return "Send file '\(file)' to network peer"
        case "network_list_peers":
            return "List network peers"
        case "network_receive_messages":
            return "Check for messages from network peers"
        case "network_set_status":
            let status = call.arguments["status"]?.stringValue ?? ""
            return "Set network status: \(status)"
        default:
            return "Network operation"
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        switch toolName {
        case "network_list_peers", "network_receive_messages":
            return true
        default:
            return false
        }
    }

    /// AgentNetworkToolProvider definitively knows whether each tool mutates
    /// remote peer state. `network_send_message` and `network_send_file` push
    /// data to a peer; `network_set_status` updates the peer's view of the
    /// agent's status (cosmetic but still a remote mutation). The router
    /// uses this signal to escalate any `.auto` matrix rule that maps onto a
    /// non-read-only network tool — every auto-approved tool must be
    /// read-only by construction.
    func reportsAuthoritativeMutationStatus(for toolName: String) -> Bool {
        return providedToolNames.contains(toolName)
    }
}
