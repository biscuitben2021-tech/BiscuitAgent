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

    /// Agent-facing outbound send (tooladd4-22-4:16plan.md §2.3). Wraps
    /// `chat.postMessage` with optional `thread_ts` for threaded replies.
    /// Returns the Slack message timestamp on success.
    func sendToChannel(channelID: String, text: String, threadTS: String? = nil) async throws -> String {
        var params: [String: Any] = [
            "channel": channelID,
            "text": text
        ]
        if let thread = threadTS, !thread.isEmpty {
            params["thread_ts"] = thread
        }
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

    var supportsFileAttachments: Bool { true }

    func sendFile(chatID: String, fileURL: URL, caption: String?, kind: PlatformFileKind) async throws {
        // Slack's files.upload endpoint takes multipart/form-data with the
        // file in the `file` field, the channel in `channels`, and an
        // optional `initial_comment` for the caption. Same endpoint for
        // every kind — Slack auto-classifies. We deliberately keep the
        // legacy endpoint (rather than `files.uploadV2`) because it's a
        // single round-trip; the v2 flow needs three separate calls
        // (getUploadURL → PUT → completeUploadExternal) which has more
        // failure modes for marginal benefit on small artifacts.
        let data = try Data(contentsOf: fileURL)
        let filename = fileURL.lastPathComponent
        let mime = kind.mimeType(for: filename)

        var form = MultipartFormBuilder()
        form.appendField(name: "channels", value: chatID)
        form.appendField(name: "filename", value: filename)
        if let caption, !caption.isEmpty {
            form.appendField(name: "initial_comment", value: caption)
        }
        form.appendFile(name: "file", filename: filename, mime: mime, data: data)
        form.finalize()

        guard let url = URL(string: "https://slack.com/api/files.upload") else {
            throw SlackError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(botToken)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 60
        request.httpBody = form.body

        let (respData, response) = try await session.loggedData(
            for: request,
            tool: "gateway_slack",
            risk: .gateway
        )
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw SlackError.invalidResponse
        }
        if let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
           let ok = json["ok"] as? Bool, ok == false {
            let err = (json["error"] as? String) ?? "unknown"
            throw SlackError.apiError(err)
        }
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
        // Track consecutive permanent failures (auth, invalid token) so
        // the loop transitions to a permanent error state instead of
        // retrying every 30 seconds forever when the app token is
        // revoked or never worked. The user has no UI signal otherwise.
        var consecutivePermanentFailures = 0
        let permanentFailureThreshold = 5

        while !Task.isCancelled {
            do {
                // 1. Open a one-shot Socket Mode connection URL
                let wssURL = try await openSocketModeConnection()
                backoff = 1_000_000_000 // reset on success
                consecutivePermanentFailures = 0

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

                // Classify error: an auth/invalid-token failure is
                // permanent (no amount of retrying will fix it), while
                // a transient network blip is recoverable.
                let isPermanent: Bool
                if let slackErr = error as? SlackError {
                    switch slackErr {
                    case .invalidToken: isPermanent = true
                    case .apiError(let msg):
                        // Slack tags permanent auth errors with these
                        // strings in the response body.
                        isPermanent = msg.contains("invalid_auth") ||
                                      msg.contains("not_authed") ||
                                      msg.contains("token_revoked") ||
                                      msg.contains("token_expired")
                    default: isPermanent = false
                    }
                } else {
                    isPermanent = false
                }
                if isPermanent {
                    consecutivePermanentFailures += 1
                    if consecutivePermanentFailures >= permanentFailureThreshold {
                        BiscuitsLog.gateway.error(
                            "Slack adapter has hit \(consecutivePermanentFailures) consecutive permanent auth errors — stopping retry loop. Please re-authenticate via Settings > Gateway > Slack."
                        )
                        status = .error
                        return
                    }
                } else {
                    consecutivePermanentFailures = 0
                }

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

        // 5. Catch-all: ACK any frame that carries an `envelope_id`,
        //    regardless of `type`. Unknown frame types (e.g. a future
        //    `block_actions` envelope) would otherwise be silently
        //    ignored. Slack retries un-ACKed frames several times
        //    before giving up, so a missing ACK creates noise and
        //    duplicate delivery attempts. Cost of an extra ACK is
        //    one outbound WS frame — far cheaper than the retry
        //    storm.
        if let envelopeID = json["envelope_id"] as? String {
            let ack: [String: Any] = ["envelope_id": envelopeID]
            if let ackData = try? JSONSerialization.data(withJSONObject: ack),
               let ackStr = String(data: ackData, encoding: .utf8) {
                try? await task.send(.string(ackStr))
            }
            BiscuitsLog.gateway.debug("Slack ACK'd unknown frame type '\(type ?? "<nil>")' to suppress retries")
        }
    }

    private func processEvent(_ event: [String: Any]) async {
        let eventType = event["type"] as? String

        // We handle two cases: direct messages (im) and @mentions in channels.
        guard eventType == "message" || eventType == "app_mention" else { return }

        // Skip messages from bots (avoid loops)
        if event["bot_id"] != nil { return }

        // Filter out non-user subtypes. A blanket "any subtype → drop" rule
        // silently swallows legitimate user messages that Slack tags with
        // subtype=file_share, thread_broadcast, me_message, etc. Only drop
        // subtypes that are known system/edit/delete events.
        if let subtype = event["subtype"] as? String {
            let systemSubtypes: Set<String> = [
                "message_changed",
                "message_deleted",
                "message_replied",
                "channel_join",
                "channel_leave",
                "channel_topic",
                "channel_purpose",
                "channel_name",
                "channel_archive",
                "channel_unarchive",
                "group_join",
                "group_leave",
                "bot_message",
                "tombstone",
                "reminder_add",
                "pinned_item",
                "unpinned_item"
            ]
            if systemSubtypes.contains(subtype) { return }
            // Anything else (file_share, thread_broadcast, me_message, …)
            // falls through as a user-generated message.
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

        let (data, response) = try await session.loggedData(
            for: request,
            tool: "gateway_slack",
            risk: .gateway
        )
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
