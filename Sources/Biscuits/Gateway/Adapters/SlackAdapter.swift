import Foundation

// MARK: - Slack Adapter (Socket Mode)
// Connects to Slack via Socket Mode — no public webhook required.
// Uses an outbound WebSocket so it works behind NAT, perfect for a local Mac app.
//
// Setup (one-time, in Slack App config):
//   1. Create a Slack app at https://api.slack.com/apps
//   2. Enable Socket Mode and generate an app-level token (`xapp-...`) with `connections:write` scope
//   3. Add bot scopes: chat:write, app_mentions:read, im:history, im:read, im:write
//   4. Install the app to a workspace and copy the bot token (`xoxb-...`)
//   5. Subscribe to events: message.im, app_mention
//
// Two tokens stored in Keychain:
//   - gateway_slack_bot_token  (xoxb-...)
//   - gateway_slack_app_token  (xapp-...)

final class SlackAdapter: NSObject, PlatformAdapter {

    // MARK: - PlatformAdapter Properties

    let platformID = "slack"
    let displayName = "Slack"
    let requiresWebhook = false
    let supportsMessageEditing = true
    let maxMessageLength = 4000
    let markdownFlavor = "slack"

    private(set) var status: PlatformAdapterStatus = .disconnected

    // MARK: - Configuration

    private let botToken: String      // xoxb-...
    private let appToken: String      // xapp-...
    private var onMessage: (@Sendable (PlatformMessage) async -> Void)?

    private var session: URLSession!
    private var webSocketTask: URLSessionWebSocketTask?
    private var connectionTask: Task<Void, Never>?

    init(botToken: String, appToken: String) {
        self.botToken = botToken
        self.appToken = appToken
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        self.session = URLSession(configuration: config, delegate: nil, delegateQueue: nil)
    }

    // MARK: - Lifecycle

    func start(webhookURL: String?, onMessage: @escaping @Sendable (PlatformMessage) async -> Void) async throws {
        self.onMessage = onMessage
        status = .connecting

        guard try await testConnection() else {
            status = .error
            throw SlackError.invalidToken
        }

        connectionTask = Task { [weak self] in
            await self?.connectionLoop()
        }

        status = .connected
        BiscuitsLog.gateway.info("Slack adapter started — Socket Mode WebSocket")
    }

    func stop() async {
        connectionTask?.cancel()
        connectionTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        onMessage = nil
        status = .disconnected
        BiscuitsLog.gateway.info("Slack adapter stopped")
    }

    // MARK: - Sending

    func sendMessage(chatID: String, text: String) async throws -> String {
        let params: [String: Any] = [
            "channel": chatID,
            "text": text
        ]
        let response = try await webAPICall("chat.postMessage", params: params, useBotToken: true)
        guard let ts = response["ts"] as? String else {
            throw SlackError.invalidResponse
        }
        return ts
    }

    func editMessage(id: String, chatID: String, newText: String) async throws {
        guard !newText.isEmpty else { return }
        let params: [String: Any] = [
            "channel": chatID,
            "ts": id,
            "text": newText
        ]
        // chat.update can fail benignly if text hasn't changed — ignore errors here
        _ = try? await webAPICall("chat.update", params: params, useBotToken: true)
    }

    func sendTypingIndicator(chatID: String) async throws {
        // Slack has no public typing indicator API in the Web API.
        // (assistant.threads.setStatus is for AI assistants but only in the new Apps integration.)
        // No-op.
    }

    func testConnection() async throws -> Bool {
        let response = try await webAPICall("auth.test", params: [:], useBotToken: true)
        return response["ok"] as? Bool == true
    }

    // MARK: - Socket Mode Connection Loop

    private func connectionLoop() async {
        var backoff: UInt64 = 1_000_000_000 // 1 second

        while !Task.isCancelled {
            do {
                // 1. Open a one-shot Socket Mode connection URL
                let wssURL = try await openSocketModeConnection()
                backoff = 1_000_000_000 // reset on success

                // 2. Open a WebSocket to that URL
                guard let url = URL(string: wssURL) else {
                    throw SlackError.invalidResponse
                }
                let task = session.webSocketTask(with: url)
                webSocketTask = task
                task.resume()

                BiscuitsLog.gateway.info("Slack Socket Mode WebSocket opened")
                status = .connected

                // 3. Receive loop
                try await receiveLoop(task: task)

            } catch {
                if Task.isCancelled { return }

                BiscuitsLog.gateway.error("Slack connection error: \(error.localizedDescription)")
                status = .error

                try? await Task.sleep(nanoseconds: backoff)
                backoff = min(backoff * 2, 30_000_000_000)

                status = .connecting
            }
        }
    }

    private func openSocketModeConnection() async throws -> String {
        let response = try await webAPICall("apps.connections.open", params: [:], useBotToken: false)
        guard response["ok"] as? Bool == true,
              let url = response["url"] as? String else {
            let err = (response["error"] as? String) ?? "no url returned"
            throw SlackError.apiError("apps.connections.open: \(err)")
        }
        return url
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async throws {
        while !Task.isCancelled {
            let message = try await task.receive()
            switch message {
            case .string(let text):
                await handleSocketFrame(text: text, task: task)
            case .data(let data):
                if let text = String(data: data, encoding: .utf8) {
                    await handleSocketFrame(text: text, task: task)
                }
            @unknown default:
                continue
            }
        }
    }

    private func handleSocketFrame(text: String, task: URLSessionWebSocketTask) async {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        let type = json["type"] as? String

        // 1. Hello frame — connection established
        if type == "hello" {
            return
        }

        // 2. Disconnect frame — server asked us to reconnect
        if type == "disconnect" {
            BiscuitsLog.gateway.info("Slack server requested reconnect")
            task.cancel(with: .goingAway, reason: nil)
            return
        }

        // 3. Events API event — must be ack'd
        if type == "events_api" {
            // ACK first (within 3 seconds or Slack will resend)
            if let envelopeID = json["envelope_id"] as? String {
                let ack: [String: Any] = ["envelope_id": envelopeID]
                if let ackData = try? JSONSerialization.data(withJSONObject: ack),
                   let ackStr = String(data: ackData, encoding: .utf8) {
                    try? await task.send(.string(ackStr))
                }
            }

            // Process the event
            guard let payload = json["payload"] as? [String: Any],
                  let event = payload["event"] as? [String: Any] else { return }
            await processEvent(event)
            return
        }

        // 4. Slash command / interactive — also need ack but we don't handle them
        if type == "slash_commands" || type == "interactive" {
            if let envelopeID = json["envelope_id"] as? String {
                let ack: [String: Any] = ["envelope_id": envelopeID]
                if let ackData = try? JSONSerialization.data(withJSONObject: ack),
                   let ackStr = String(data: ackData, encoding: .utf8) {
                    try? await task.send(.string(ackStr))
                }
            }
            return
        }
    }

    private func processEvent(_ event: [String: Any]) async {
        let eventType = event["type"] as? String

        // We handle two cases: direct messages (im) and @mentions in channels.
        guard eventType == "message" || eventType == "app_mention" else { return }

        // Skip messages from bots (avoid loops)
        if event["bot_id"] != nil { return }
        if (event["subtype"] as? String) != nil {
            // message_changed, message_deleted, etc. — ignore
            return
        }

        guard let text = event["text"] as? String, !text.isEmpty,
              let user = event["user"] as? String,
              let channel = event["channel"] as? String,
              let ts = event["ts"] as? String else { return }

        // Strip the bot mention prefix if present (e.g., "<@U123ABC> hello" → "hello")
        let cleanText = stripMentionPrefix(text)

        let timestamp: Date = {
            if let tsDouble = Double(ts) {
                return Date(timeIntervalSince1970: tsDouble)
            }
            return Date()
        }()

        let platformMessage = PlatformMessage(
            platform: platformID,
            platformUserID: user,
            platformChatID: channel,
            platformMessageID: ts,
            text: cleanText,
            attachments: [],
            replyToMessageID: nil,
            timestamp: timestamp,
            userName: user
        )

        await onMessage?(platformMessage)
    }

    private func stripMentionPrefix(_ text: String) -> String {
        // Pattern: "<@USERID> rest of text" → "rest of text"
        guard text.hasPrefix("<@") else { return text }
        guard let closeIdx = text.firstIndex(of: ">") else { return text }
        let afterMention = text.index(after: closeIdx)
        return String(text[afterMention...]).trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Web API Helpers

    @discardableResult
    private func webAPICall(_ method: String, params: [String: Any], useBotToken: Bool, retryCount: Int = 0) async throws -> [String: Any] {
        guard let url = URL(string: "https://slack.com/api/\(method)") else {
            throw SlackError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let token = useBotToken ? botToken : appToken
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        request.httpBody = try JSONSerialization.data(withJSONObject: params)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw SlackError.invalidResponse
        }

        // Rate limit handling — cap retries to prevent stack overflow from persistent 429s
        if httpResponse.statusCode == 429 {
            guard retryCount < 5 else {
                BiscuitsLog.gateway.error("Slack rate limit retries exhausted (\(retryCount) attempts) for \(method)")
                throw SlackError.rateLimitExhausted(method)
            }
            let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After")
                .flatMap(Double.init) ?? 5.0
            BiscuitsLog.gateway.warning("Slack rate limited — retry \(retryCount + 1)/5 after \(retryAfter)s")
            try await Task.sleep(nanoseconds: UInt64(retryAfter * 1_000_000_000))
            return try await webAPICall(method, params: params, useBotToken: useBotToken, retryCount: retryCount + 1)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SlackError.invalidResponse
        }
        return json
    }
}

// MARK: - Errors

enum SlackError: LocalizedError {
    case invalidToken
    case invalidResponse
    case apiError(String)
    case rateLimitExhausted(String)

    var errorDescription: String? {
        switch self {
        case .invalidToken: return "Invalid Slack token"
        case .invalidResponse: return "Invalid response from Slack API"
        case .apiError(let msg): return "Slack API error: \(msg)"
        case .rateLimitExhausted(let method): return "Slack rate limit retries exhausted for \(method)"
        }
    }
}
