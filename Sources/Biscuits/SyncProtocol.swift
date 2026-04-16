import Foundation

// MARK: - Sync Protocol
// Defines message types for cross-device communication between Mac server and phone web client.
// All messages are JSON-encoded with a "type" discriminator.

struct SyncEnvelope: Codable {
    let type: String
    let data: SyncPayload

    enum SyncPayload: Codable {
        case conversationList([ConversationSummary])
        case conversationDetail(Conversation)
        case messageAdded(MessageAddedPayload)
        case streamingDelta(StreamingDeltaPayload)
        case agentStatus(AgentStatusPayload)
        case sendMessage(SendMessagePayload)
        case cancelRequest
        case pairingRequest(PairingRequestPayload)
        case pairingResponse(PairingResponsePayload)
        case error(ErrorPayload)

        // Custom Codable to use "type" discriminator
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            // Decoding is handled by SyncEnvelope.init
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Use SyncEnvelope for decoding")
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .conversationList(let v): try container.encode(v)
            case .conversationDetail(let v): try container.encode(v)
            case .messageAdded(let v): try container.encode(v)
            case .streamingDelta(let v): try container.encode(v)
            case .agentStatus(let v): try container.encode(v)
            case .sendMessage(let v): try container.encode(v)
            case .cancelRequest: try container.encode(EmptyPayload())
            case .pairingRequest(let v): try container.encode(v)
            case .pairingResponse(let v): try container.encode(v)
            case .error(let v): try container.encode(v)
            }
        }
    }
}

// MARK: - Payload Types

struct ConversationSummary: Codable, Identifiable {
    let id: UUID
    let title: String
    let preview: String
    let messageCount: Int
    let updatedAt: Date

    init(from conversation: Conversation) {
        self.id = conversation.id
        self.title = conversation.title
        self.preview = conversation.previewText
        self.messageCount = conversation.messages.count
        self.updatedAt = conversation.updatedAt
    }
}

struct MessageAddedPayload: Codable {
    let conversationID: UUID
    let message: AssistantMessage
}

struct StreamingDeltaPayload: Codable {
    let text: String
    let tokensPerSecond: Double?
    let outputTokens: Int?
    let elapsedSeconds: Double?
}

struct AgentStatusPayload: Codable {
    let isProcessing: Bool
    let currentTask: String?
    let assistantName: String?
}

struct SendMessagePayload: Codable {
    let conversationID: UUID?
    let text: String
}

struct PairingRequestPayload: Codable {
    let pin: String
    let deviceName: String
}

struct PairingResponsePayload: Codable {
    let success: Bool
    let deviceName: String
    let token: String?
}

struct ErrorPayload: Codable {
    let message: String
}

private struct EmptyPayload: Codable {}

// MARK: - Envelope Helpers

extension SyncEnvelope {
    static func conversationList(_ conversations: [Conversation]) -> Data? {
        let summaries = conversations.map { ConversationSummary(from: $0) }
        return encode(type: "conversationList", payload: .conversationList(summaries))
    }

    static func conversationDetail(_ conversation: Conversation) -> Data? {
        encode(type: "conversationDetail", payload: .conversationDetail(conversation))
    }

    static func messageAdded(conversationID: UUID, message: AssistantMessage) -> Data? {
        encode(type: "messageAdded", payload: .messageAdded(MessageAddedPayload(conversationID: conversationID, message: message)))
    }

    static func streamingDelta(text: String, metrics: StreamingMetrics?) -> Data? {
        encode(type: "streamingDelta", payload: .streamingDelta(StreamingDeltaPayload(
            text: text,
            tokensPerSecond: metrics?.tokensPerSecond,
            outputTokens: metrics.map { $0.outputChunksSoFar },
            elapsedSeconds: metrics?.elapsedSeconds
        )))
    }

    static func agentStatus(isProcessing: Bool, task: String?, assistantName: String?) -> Data? {
        encode(type: "agentStatus", payload: .agentStatus(AgentStatusPayload(
            isProcessing: isProcessing, currentTask: task, assistantName: assistantName
        )))
    }

    static func pairingResponse(success: Bool, deviceName: String, token: String?) -> Data? {
        encode(type: "pairingResponse", payload: .pairingResponse(PairingResponsePayload(
            success: success, deviceName: deviceName, token: token
        )))
    }

    static func error(_ message: String) -> Data? {
        encode(type: "error", payload: .error(ErrorPayload(message: message)))
    }

    private static func encode(type: String, payload: SyncPayload) -> Data? {
        let envelope = SyncEnvelope(type: type, data: payload)
        return try? BiscuitsStorage.makeEncoder().encode(envelope)
    }
}

// MARK: - Incoming Message Parsing

extension SyncEnvelope {
    /// Parse an incoming JSON message from the phone client.
    static func parseIncoming(_ data: Data) -> IncomingAction? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String,
              let payload = json["data"] as? [String: Any] else { return nil }

        switch type {
        case "sendMessage":
            guard let text = payload["text"] as? String else { return nil }
            let convID = (payload["conversationID"] as? String).flatMap { UUID(uuidString: $0) }
            return .sendMessage(conversationID: convID, text: text)
        case "cancelRequest":
            return .cancelRequest
        case "pairingRequest":
            guard let pin = payload["pin"] as? String else { return nil }
            let deviceName = payload["deviceName"] as? String ?? "Phone"
            return .pairingRequest(pin: pin, deviceName: deviceName)
        case "selectConversation":
            guard let idStr = payload["conversationID"] as? String,
                  let id = UUID(uuidString: idStr) else { return nil }
            return .selectConversation(id)
        case "requestConversationList":
            return .requestConversationList
        default:
            return nil
        }
    }

    enum IncomingAction {
        case sendMessage(conversationID: UUID?, text: String)
        case cancelRequest
        case pairingRequest(pin: String, deviceName: String)
        case selectConversation(UUID)
        case requestConversationList
    }
}
