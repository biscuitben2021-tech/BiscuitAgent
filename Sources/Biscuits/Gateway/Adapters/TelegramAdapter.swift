import Foundation

// MARK: - Telegram Adapter
// Connects to the Telegram Bot API using long polling (getUpdates).
// No public URL or webhook needed — the adapter polls Telegram's servers.
//
// Setup: Create a bot via @BotFather, copy the token, paste in settings.
// Supports message editing for streaming progressive responses.

final class TelegramAdapter: PlatformAdapter {

    // MARK: - PlatformAdapter Properties

    let platformID = "telegram"
    let displayName = "Telegram"
    let requiresWebhook = false
    let supportsMessageEditing = true
    let maxMessageLength = 4096
    let markdownFlavor = "telegram"

    private(set) var status: PlatformAdapterStatus = .disconnected

    // MARK: - Configuration

    private let botToken: String
    private let baseURL: String
    private var pollingTask: Task<Void, Never>?
    private var onMessage: (@Sendable (PlatformMessage) async -> Void)?
    private var lastUpdateID: Int = 0

    init(botToken: String) {
        self.botToken = botToken
        self.baseURL = "https://api.telegram.org/bot\(botToken)"
    }

    // MARK: - Lifecycle

    func start(webhookURL: String?, onMessage: @escaping @Sendable (PlatformMessage) async -> Void) async throws {
        self.onMessage = onMessage
        status = .connecting

        // Verify the token works
        guard try await testConnection() else {
            status = .error
            throw TelegramError.invalidToken
        }

        // Delete any existing webhook (we use long polling)
        try await deleteWebhook()

        status = .connected
        BiscuitsLog.gateway.info("Telegram adapter started — polling for updates")

        // Start the long-polling loop
        pollingTask = Task { [weak self] in
            await self?.pollLoop()
        }
    }

    func stop() async {
        pollingTask?.cancel()
        pollingTask = nil
        onMessage = nil
        status = .disconnected
        BiscuitsLog.gateway.info("Telegram adapter stopped")
    }

    // MARK: - Sending

    func sendMessage(chatID: String, text: String) async throws -> String {
        let params: [String: Any] = [
            "chat_id": chatID,
            "text": text,
            "parse_mode": "Markdown"
        ]

        let response = try await apiCall("sendMessage", params: params)

        guard let result = response["result"] as? [String: Any],
              let messageID = result["message_id"] as? Int else {
            throw TelegramError.invalidResponse
        }

        return String(messageID)
    }

    func editMessage(id: String, chatID: String, newText: String) async throws {
        guard !newText.isEmpty else { return }

        let params: [String: Any] = [
            "chat_id": chatID,
            "message_id": Int(id) ?? 0,
            "text": newText,
            "parse_mode": "Markdown"
        ]

        // editMessageText can fail if the text hasn't changed — that's fine
        _ = try? await apiCall("editMessageText", params: params)
    }

    func sendTypingIndicator(chatID: String) async throws {
        let params: [String: Any] = [
            "chat_id": chatID,
            "action": "typing"
        ]
        _ = try? await apiCall("sendChatAction", params: params)
    }

    func testConnection() async throws -> Bool {
        let response = try await apiCall("getMe", params: [:])
        return response["ok"] as? Bool == true
    }

    // MARK: - Long Polling

    /// Maximum number of unprocessed updates to queue. If the agent is
    /// slower than incoming messages, excess updates are dropped with a
    /// warning to prevent unbounded memory growth.
    private static let maxPendingUpdates = 100

    /// Count of updates currently being processed. Used for backpressure.
    private var pendingUpdateCount = 0

    private func pollLoop() async {
        var backoff: UInt64 = 1_000_000_000 // 1 second

        while !Task.isCancelled {
            do {
                let updates = try await getUpdates()
                backoff = 1_000_000_000 // reset on success

                // Backpressure: if too many updates are queued, skip this batch
                // and let the agent catch up. The updates are acknowledged (via
                // lastUpdateID) so Telegram won't re-deliver them.
                if self.pendingUpdateCount > Self.maxPendingUpdates {
                    BiscuitsLog.gateway.warning("Telegram backpressure: \(self.pendingUpdateCount) pending updates, dropping \(updates.count) new updates")
                    // Still update lastUpdateID so these are acknowledged
                    for update in updates {
                        if let uid = update["update_id"] as? Int {
                            lastUpdateID = max(lastUpdateID, uid)
                        }
                    }
                } else {
                    for update in updates {
                        guard !Task.isCancelled else { return }
                        pendingUpdateCount += 1
                        await processUpdate(update)
                        pendingUpdateCount -= 1
                    }
                }
            } catch {
                if Task.isCancelled { return }

                BiscuitsLog.gateway.error("Telegram poll error: \(error.localizedDescription)")
                status = .error

                // Exponential backoff up to 30 seconds
                try? await Task.sleep(nanoseconds: backoff)
                backoff = min(backoff * 2, 30_000_000_000)

                status = .connecting
            }
        }
    }

    private func getUpdates() async throws -> [[String: Any]] {
        var params: [String: Any] = [
            "timeout": 30,         // Long-poll timeout in seconds
            "allowed_updates": ["message"]
        ]
        if lastUpdateID > 0 {
            params["offset"] = lastUpdateID + 1
        }

        let response = try await apiCall("getUpdates", params: params, timeout: 35)

        guard let ok = response["ok"] as? Bool, ok,
              let result = response["result"] as? [[String: Any]] else {
            throw TelegramError.invalidResponse
        }

        return result
    }

    private func processUpdate(_ update: [String: Any]) async {
        guard let updateID = update["update_id"] as? Int else { return }
        lastUpdateID = max(lastUpdateID, updateID)

        guard let message = update["message"] as? [String: Any],
              let text = message["text"] as? String,
              let chat = message["chat"] as? [String: Any],
              let chatID = chat["id"],
              let from = message["from"] as? [String: Any],
              let userID = from["id"] else { return }

        let chatIDStr = "\(chatID)"
        let userIDStr = "\(userID)"
        let messageID = message["message_id"] as? Int ?? 0

        // Build user display name
        let firstName = from["first_name"] as? String
        let lastName = from["last_name"] as? String
        let username = from["username"] as? String
        let displayName = [firstName, lastName].compactMap { $0 }.joined(separator: " ")
            .nilIfBiscuitsEmpty ?? username

        let platformMessage = PlatformMessage(
            platform: platformID,
            platformUserID: userIDStr,
            platformChatID: chatIDStr,
            platformMessageID: String(messageID),
            text: text,
            attachments: [],  // TODO: handle photo/document attachments in future
            replyToMessageID: nil,
            timestamp: Date(timeIntervalSince1970: TimeInterval(message["date"] as? Int ?? 0)),
            userName: displayName
        )

        await onMessage?(platformMessage)
    }

    // MARK: - API Helpers

    @discardableResult
    private func apiCall(_ method: String, params: [String: Any], timeout: TimeInterval = 10, retryCount: Int = 0) async throws -> [String: Any] {
        guard let url = URL(string: "\(baseURL)/\(method)") else {
            throw TelegramError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        request.httpBody = try JSONSerialization.data(withJSONObject: params)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw TelegramError.invalidResponse
        }

        // Rate limiting — cap retries to prevent stack overflow from persistent 429s
        if httpResponse.statusCode == 429 {
            guard retryCount < 5 else {
                BiscuitsLog.gateway.error("Telegram rate limit retries exhausted (\(retryCount) attempts) for \(method)")
                throw TelegramError.rateLimitExhausted(method)
            }
            let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After")
                .flatMap(Double.init) ?? 5.0
            BiscuitsLog.gateway.warning("Telegram rate limited — retry \(retryCount + 1)/5 after \(retryAfter)s")
            try await Task.sleep(nanoseconds: UInt64(retryAfter * 1_000_000_000))
            return try await apiCall(method, params: params, timeout: timeout, retryCount: retryCount + 1)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TelegramError.invalidResponse
        }

        return json
    }

    private func deleteWebhook() async throws {
        _ = try await apiCall("deleteWebhook", params: [:])
    }
}

// MARK: - Errors

enum TelegramError: LocalizedError {
    case invalidToken
    case invalidResponse
    case apiError(String)
    case rateLimitExhausted(String)

    var errorDescription: String? {
        switch self {
        case .invalidToken: return "Invalid Telegram bot token"
        case .invalidResponse: return "Invalid response from Telegram API"
        case .apiError(let msg): return "Telegram API error: \(msg)"
        case .rateLimitExhausted(let method): return "Telegram rate limit retries exhausted for \(method)"
        }
    }
}
