import Foundation

// MARK: - Discord Adapter (Gateway WebSocket)
// Connects to Discord via the Gateway WebSocket API for real-time bot messaging.
// No public URL or webhook needed — the adapter maintains a persistent WebSocket
// connection to Discord's Gateway (wss://gateway.discord.gg).
//
// Setup:
//   1. Create a Discord application at https://discord.com/developers/applications
//   2. Create a bot under the application, copy the bot token
//   3. Enable MESSAGE CONTENT intent in the Bot settings
//   4. Invite the bot to a server with the necessary permissions
//   5. Paste the bot token in Biscuits Gateway settings
//
// Uses Gateway Intents: GUILD_MESSAGES | DIRECT_MESSAGES | MESSAGE_CONTENT = 34304

final class DiscordAdapter: PlatformAdapter {

    // MARK: - PlatformAdapter Properties

    let platformID = "discord"
    let displayName = "Discord"
    let requiresWebhook = false
    let supportsMessageEditing = true
    let maxMessageLength = 2000
    let markdownFlavor = "discord"

    private(set) var status: PlatformAdapterStatus = .disconnected

    // MARK: - Configuration

    private let botToken: String
    private let apiBaseURL = "https://discord.com/api/v10"
    /// Gateway Intents: GUILD_MESSAGES (1 << 9) | DIRECT_MESSAGES (1 << 12) | MESSAGE_CONTENT (1 << 15)
    private let gatewayIntents = 34304

    private var onMessage: (@Sendable (PlatformMessage) async -> Void)?
    private var connectionTask: Task<Void, Never>?

    // Gateway state
    private var session: URLSession!
    private var webSocketTask: URLSessionWebSocketTask?
    private var heartbeatTask: Task<Void, Never>?
    private var heartbeatIntervalMs: Int = 41250
    private var lastSequence: Int?
    private var sessionID: String?
    private var resumeGatewayURL: String?
    private var botUserID: String?
    // Zombie-connection detection: per Discord Gateway spec, every heartbeat
    // must be ACKed (opcode 11) before the next one is sent. A broken TCP
    // pipe behind NAT/mobile carrier can leave `task.send` silently
    // buffering while no inbound frames arrive, so timing is our only signal.
    //
    // BUG FIX: this flag is set by the heartbeat Task (after a send) and
    // cleared by the receive Task (on opcode 11). Those are concurrent Task
    // contexts; a Bool without synchronisation could tear or race, causing
    // either a false zombie kill (set seen as true after we just got an ACK)
    // or — much worse — a missed zombie kill (we lose the "still outstanding"
    // observation and keep buffering into a dead socket forever). Wrap reads
    // and writes through an NSLock so the heartbeat decision is consistent.
    private var outstandingHeartbeat: Bool = false
    private let heartbeatStateLock = NSLock()
    private func setOutstandingHeartbeat(_ v: Bool) {
        heartbeatStateLock.lock(); defer { heartbeatStateLock.unlock() }
        outstandingHeartbeat = v
    }
    private func readOutstandingHeartbeat() -> Bool {
        heartbeatStateLock.lock(); defer { heartbeatStateLock.unlock() }
        return outstandingHeartbeat
    }

    /// Consecutive INVALID_SESSION (opcode 9) events. When Discord
    /// repeatedly rejects RESUME attempts with `resumable: true`, we
    /// keep firing `sendResume` with the same stale `sessionID` —
    /// Discord rejects it again, the WebSocket cancels, the
    /// connection loop reconnects, the HELLO branch sees a non-nil
    /// `sessionID` and tries to RESUME yet again. After
    /// `invalidSessionResetThreshold` consecutive INVALID_SESSION
    /// events, force-clear session state so the next HELLO does a
    /// fresh IDENTIFY, and surface the stuck status to the UI.
    private var consecutiveInvalidSessions: Int = 0
    private static let invalidSessionResetThreshold: Int = 5

    init(botToken: String) {
        self.botToken = botToken
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        self.session = URLSession(configuration: config, delegate: nil, delegateQueue: nil)
    }

    // MARK: - Lifecycle

    func start(webhookURL: String?, onMessage: @escaping @Sendable (PlatformMessage) async -> Void) async throws {
        self.onMessage = onMessage
        status = .connecting

        // Verify the token works via REST
        guard try await testConnection() else {
            status = .error
            throw DiscordError.invalidToken
        }

        connectionTask = Task { [weak self] in
            await self?.connectionLoop()
        }

        status = .connected
        BiscuitsLog.gateway.info("Discord adapter started — Gateway WebSocket")
    }

    func stop() async {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        connectionTask?.cancel()
        connectionTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        onMessage = nil
        sessionID = nil
        resumeGatewayURL = nil
        lastSequence = nil
        setOutstandingHeartbeat(false)
        status = .disconnected
        BiscuitsLog.gateway.info("Discord adapter stopped")
    }

    // MARK: - Sending (REST API)

    /// Validate that a Discord snowflake ID is numeric. Discord channel and
    /// message IDs are always 64-bit unsigned integers rendered as digit
    /// strings. Rejecting anything else prevents an agent-supplied ID like
    /// `123/456/../../billing` from traversing the REST URL path.
    /// Cap at 20 digits — max for a 64-bit unsigned integer is 20 decimal
    /// digits. The prior cap of 32 was overly permissive.
    private static func isValidSnowflake(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 20 else { return false }
        return s.allSatisfy { $0.isASCII && $0.isNumber }
    }

    func sendMessage(chatID: String, text: String) async throws -> String {
        guard Self.isValidSnowflake(chatID) else { throw DiscordError.invalidResponse }
        let body: [String: Any] = ["content": text]
        let response = try await restAPICall(
            method: "POST",
            path: "/channels/\(chatID)/messages",
            body: body
        )
        guard let messageID = response["id"] as? String else {
            throw DiscordError.invalidResponse
        }
        return messageID
    }

    /// Agent-facing outbound send (tooladd4-22-4:16plan.md §2.3). Thin alias
    /// over `sendMessage` that validates the channel ID as a Discord
    /// snowflake before the REST call.
    func sendToChannel(channelID: String, text: String) async throws -> String {
        guard Self.isValidSnowflake(channelID) else { throw DiscordError.invalidResponse }
        return try await sendMessage(chatID: channelID, text: text)
    }

    func editMessage(id: String, chatID: String, newText: String) async throws {
        guard !newText.isEmpty else { return }
        guard Self.isValidSnowflake(chatID), Self.isValidSnowflake(id) else { return }
        let body: [String: Any] = ["content": newText]
        _ = try? await restAPICall(
            method: "PATCH",
            path: "/channels/\(chatID)/messages/\(id)",
            body: body
        )
    }

    func sendTypingIndicator(chatID: String) async throws {
        guard Self.isValidSnowflake(chatID) else { return }
        _ = try? await restAPICall(
            method: "POST",
            path: "/channels/\(chatID)/typing",
            body: nil
        )
    }

    var supportsFileAttachments: Bool { true }

    func sendFile(chatID: String, fileURL: URL, caption: String?, kind: PlatformFileKind) async throws {
        guard Self.isValidSnowflake(chatID) else { throw DiscordError.invalidResponse }
        let data = try Data(contentsOf: fileURL)
        let filename = fileURL.lastPathComponent
        let mime = kind.mimeType(for: filename)

        var form = MultipartFormBuilder()
        // Discord wants the JSON in a `payload_json` part and the file in
        // `files[0]`. The payload references the same filename so Discord
        // can match them up. `content` is the optional message body.
        let payload: [String: Any] = [
            "content": caption ?? "",
            "attachments": [
                ["id": 0, "filename": filename]
            ] as [Any]
        ]
        let payloadJSON = (try? JSONSerialization.data(withJSONObject: payload))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        form.appendField(name: "payload_json", value: payloadJSON)
        form.appendFile(name: "files[0]", filename: filename, mime: mime, data: data)
        form.finalize()

        guard let url = URL(string: "https://discord.com/api/v10/channels/\(chatID)/messages") else {
            throw DiscordError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("Bot \(botToken)", forHTTPHeaderField: "Authorization")
        request.setValue("Biscuits/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 60
        request.httpBody = form.body

        let (_, response) = try await URLSession.shared.loggedData(
            for: request,
            tool: "gateway_discord",
            risk: .gateway
        )
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw DiscordError.apiError("file upload failed")
        }
    }

    func testConnection() async throws -> Bool {
        let response = try await restAPICall(method: "GET", path: "/users/@me", body: nil)
        return response["id"] as? String != nil
    }

    // MARK: - Gateway WebSocket Connection Loop

    private func connectionLoop() async {
        var backoff: UInt64 = 1_000_000_000 // 1 second

        while !Task.isCancelled {
            do {
                // Determine the gateway URL
                let gatewayURL: String
                if let resumeURL = resumeGatewayURL, sessionID != nil {
                    gatewayURL = resumeURL
                } else {
                    gatewayURL = try await fetchGatewayURL()
                }

                backoff = 1_000_000_000 // reset on success

                // Open WebSocket to the Gateway
                let wsURLString = "\(gatewayURL)?v=10&encoding=json"
                guard let url = URL(string: wsURLString) else {
                    throw DiscordError.gatewayError("Invalid gateway URL")
                }
                let task = session.webSocketTask(with: url)
                webSocketTask = task
                task.resume()

                BiscuitsLog.gateway.info("Discord Gateway WebSocket opened")
                status = .connected

                // Receive loop — runs until disconnect or error
                try await receiveLoop(task: task)

            } catch {
                if Task.isCancelled { return }

                BiscuitsLog.gateway.error("Discord connection error: \(error.localizedDescription)")
                status = .error

                // Stop heartbeat on disconnect
                heartbeatTask?.cancel()
                heartbeatTask = nil

                // Exponential backoff up to 30 seconds
                try? await Task.sleep(nanoseconds: backoff)
                backoff = min(backoff * 2, 30_000_000_000)

                status = .connecting
            }
        }
    }

    private func fetchGatewayURL() async throws -> String {
        let response = try await restAPICall(method: "GET", path: "/gateway/bot", body: nil)
        guard let url = response["url"] as? String else {
            throw DiscordError.gatewayError("No gateway URL returned")
        }
        return url
    }

    // MARK: - Receive Loop

    private func receiveLoop(task: URLSessionWebSocketTask) async throws {
        while !Task.isCancelled {
            let message = try await task.receive()
            switch message {
            case .string(let text):
                try await handleGatewayPayload(text: text, task: task)
            case .data(let data):
                if let text = String(data: data, encoding: .utf8) {
                    try await handleGatewayPayload(text: text, task: task)
                }
            @unknown default:
                continue
            }
        }
    }

    // MARK: - Gateway Payload Handling

    private func handleGatewayPayload(text: String, task: URLSessionWebSocketTask) async throws {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        let opcode = json["op"] as? Int ?? -1
        let eventName = json["t"] as? String

        // Update sequence number if present
        if let seq = json["s"] as? Int {
            lastSequence = seq
        }

        switch opcode {
        case 10: // HELLO — start heartbeat and identify/resume
            if let d = json["d"] as? [String: Any],
               let interval = d["heartbeat_interval"] as? Int {
                heartbeatIntervalMs = interval
            }
            startHeartbeat(task: task)

            if let sid = sessionID, let seq = lastSequence {
                // Attempt RESUME
                try await sendResume(task: task, sessionID: sid, sequence: seq)
            } else {
                // Fresh IDENTIFY
                try await sendIdentify(task: task)
            }

        case 11: // HEARTBEAT_ACK — good, connection is alive
            setOutstandingHeartbeat(false)

        case 1: // HEARTBEAT REQUEST from server — respond immediately
            try await sendHeartbeat(task: task)

        case 0: // DISPATCH — event
            if let d = json["d"] as? [String: Any] {
                await handleDispatchEvent(name: eventName, data: d)
            }

        case 7: // RECONNECT — server is asking us to reconnect
            BiscuitsLog.gateway.info("Discord Gateway requested reconnect (opcode 7)")
            task.cancel(with: .goingAway, reason: nil)

        case 9: // INVALID_SESSION — may or may not be resumable
            let resumable = json["d"] as? Bool ?? false
            consecutiveInvalidSessions += 1
            // Bounded retry: if Discord keeps rejecting RESUME (even with
            // resumable=true), we churn forever — cancel WS, reconnect,
            // HELLO sees sessionID non-nil, sendResume again, rejected
            // again. After N consecutive INVALID_SESSION events, force
            // a clean slate so the next HELLO does a fresh IDENTIFY. Also
            // surface .error so the settings UI shows a stuck integration
            // rather than a perpetual "connecting" spinner.
            if !resumable || consecutiveInvalidSessions >= Self.invalidSessionResetThreshold {
                if resumable && consecutiveInvalidSessions >= Self.invalidSessionResetThreshold {
                    BiscuitsLog.gateway.error(
                        "Discord rejected RESUME \(self.consecutiveInvalidSessions) times in a row — forcing fresh IDENTIFY and surfacing error state"
                    )
                    status = .error
                }
                sessionID = nil
                resumeGatewayURL = nil
                lastSequence = nil
            }
            BiscuitsLog.gateway.info("Discord invalid session (resumable: \(resumable), consecutive: \(self.consecutiveInvalidSessions))")
            // Wait 1-5 seconds as recommended by Discord
            try await Task.sleep(nanoseconds: UInt64.random(in: 1_000_000_000...5_000_000_000))
            task.cancel(with: .goingAway, reason: nil)

        default:
            break
        }
    }

    // MARK: - Dispatch Events

    private func handleDispatchEvent(name: String?, data: [String: Any]) async {
        switch name {
        case "READY":
            if let sid = data["session_id"] as? String {
                sessionID = sid
            }
            if let resumeURL = data["resume_gateway_url"] as? String {
                resumeGatewayURL = resumeURL
            }
            if let user = data["user"] as? [String: Any] {
                botUserID = user["id"] as? String
            }
            // Successful identification — reset the INVALID_SESSION counter so
            // a future stuck-session run can fire its own reset threshold.
            consecutiveInvalidSessions = 0
            BiscuitsLog.gateway.info("Discord READY — session: \(self.sessionID ?? "nil"), bot user: \(self.botUserID ?? "nil")")

        case "RESUMED":
            // Successful resume — reset the INVALID_SESSION counter; the
            // session is genuinely live again.
            consecutiveInvalidSessions = 0
            BiscuitsLog.gateway.info("Discord session resumed successfully")

        case "MESSAGE_CREATE":
            await processMessageCreate(data)

        default:
            break
        }
    }

    private func processMessageCreate(_ data: [String: Any]) async {
        // Extract author info
        guard let author = data["author"] as? [String: Any],
              let authorID = author["id"] as? String else { return }

        // Ignore bot messages (including our own)
        if author["bot"] as? Bool == true { return }

        // Extract message content
        guard let content = data["content"] as? String, !content.isEmpty,
              let channelID = data["channel_id"] as? String,
              let messageID = data["id"] as? String else { return }

        let username = author["username"] as? String
        let globalName = author["global_name"] as? String
        let displayName = globalName ?? username

        // Parse timestamp
        let timestamp: Date
        if let ts = data["timestamp"] as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            timestamp = formatter.date(from: ts) ?? Date()
        } else {
            timestamp = Date()
        }

        let platformMessage = PlatformMessage(
            platform: platformID,
            platformUserID: authorID,
            platformChatID: channelID,
            platformMessageID: messageID,
            text: content,
            attachments: [],
            replyToMessageID: data["message_reference"] != nil
                ? (data["message_reference"] as? [String: Any])?["message_id"] as? String
                : nil,
            timestamp: timestamp,
            userName: displayName
        )

        await onMessage?(platformMessage)
    }

    // MARK: - Gateway Send Helpers

    private func sendIdentify(task: URLSessionWebSocketTask) async throws {
        let identify: [String: Any] = [
            "op": 2,
            "d": [
                "token": botToken,
                "intents": gatewayIntents,
                "properties": [
                    "os": "macOS",
                    "browser": "Biscuits",
                    "device": "Biscuits"
                ] as [String: Any]
            ] as [String: Any]
        ]
        try await sendJSON(identify, task: task)
    }

    private func sendResume(task: URLSessionWebSocketTask, sessionID: String, sequence: Int) async throws {
        let resume: [String: Any] = [
            "op": 6,
            "d": [
                "token": botToken,
                "session_id": sessionID,
                "seq": sequence
            ] as [String: Any]
        ]
        try await sendJSON(resume, task: task)
        BiscuitsLog.gateway.info("Discord sent RESUME for session \(sessionID), seq \(sequence)")
    }

    private func sendHeartbeat(task: URLSessionWebSocketTask) async throws {
        let heartbeat: [String: Any]
        if let seq = lastSequence {
            heartbeat = ["op": 1, "d": seq]
        } else {
            heartbeat = ["op": 1, "d": NSNull()]
        }
        try await sendJSON(heartbeat, task: task)
    }

    private func sendJSON(_ json: [String: Any], task: URLSessionWebSocketTask) async throws {
        let data = try JSONSerialization.data(withJSONObject: json)
        guard let text = String(data: data, encoding: .utf8) else { return }
        try await task.send(.string(text))
    }

    // MARK: - Heartbeat

    private func startHeartbeat(task: URLSessionWebSocketTask) {
        heartbeatTask?.cancel()
        setOutstandingHeartbeat(false)
        heartbeatTask = Task { [weak self] in
            guard let self else { return }
            // Discord recommends jittering the first heartbeat
            let jitter = Double.random(in: 0..<1)
            let firstDelay = UInt64(Double(self.heartbeatIntervalMs) * jitter * 1_000_000)
            try? await Task.sleep(nanoseconds: firstDelay)

            while !Task.isCancelled {
                // Zombie-connection check: if the last heartbeat was never
                // ACKed, per Discord spec we MUST terminate with a non-1000
                // close code and reconnect. Otherwise `task.send` can keep
                // buffering heartbeats into a dead socket forever.
                if self.readOutstandingHeartbeat() {
                    BiscuitsLog.gateway.warning("Discord heartbeat unacked — closing zombie connection")
                    task.cancel(with: .abnormalClosure, reason: nil)
                    break
                }
                do {
                    try await self.sendHeartbeat(task: task)
                    self.setOutstandingHeartbeat(true)
                } catch {
                    // Heartbeat send failed — connection is likely dead
                    BiscuitsLog.gateway.warning("Discord heartbeat send failed: \(error.localizedDescription)")
                    break
                }
                try? await Task.sleep(nanoseconds: UInt64(self.heartbeatIntervalMs) * 1_000_000)
            }
        }
    }


    // MARK: - REST API Helpers

    @discardableResult
    private func restAPICall(method: String, path: String, body: [String: Any]?, retryCount: Int = 0) async throws -> [String: Any] {
        guard let url = URL(string: "\(apiBaseURL)\(path)") else {
            throw DiscordError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bot \(botToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("DiscordBot (Biscuits, 1.0)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await URLSession.shared.loggedData(
            for: request,
            tool: "gateway_discord",
            risk: .gateway
        )

        guard let httpResponse = response as? HTTPURLResponse else {
            throw DiscordError.invalidResponse
        }

        // Rate limit handling
        if httpResponse.statusCode == 429 {
            guard retryCount < 5 else {
                BiscuitsLog.gateway.error("Discord rate limit retries exhausted (\(retryCount) attempts) for \(method) \(path)")
                throw DiscordError.rateLimitExhausted
            }

            // Check Retry-After header (seconds, possibly fractional).
            // BUG FIX (CRITICAL): a negative, NaN, or infinite Retry-After
            // value would trap on the UInt64() conversion. Clamp to [0, 60].
            let rawRetryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After")
                .flatMap(Double.init) ?? 5.0
            let retryAfter = min(max(rawRetryAfter.isNaN ? 5.0 : rawRetryAfter, 0), 60)
            BiscuitsLog.gateway.warning("Discord rate limited — retry \(retryCount + 1)/5 after \(retryAfter)s")
            try await Task.sleep(nanoseconds: UInt64(retryAfter * 1_000_000_000))
            return try await restAPICall(method: method, path: path, body: body, retryCount: retryCount + 1)
        }

        // Check X-RateLimit-Remaining proactively.
        // BUG FIX (CRITICAL): same negative/NaN/infinity guard as above.
        if let remaining = httpResponse.value(forHTTPHeaderField: "X-RateLimit-Remaining"),
           let remainingCount = Int(remaining), remainingCount == 0,
           let resetAfter = httpResponse.value(forHTTPHeaderField: "X-RateLimit-Reset-After"),
           let rawResetDelay = Double(resetAfter) {
            let resetDelay = min(max(rawResetDelay.isNaN ? 5.0 : rawResetDelay, 0), 60)
            BiscuitsLog.gateway.info("Discord rate limit bucket exhausted — preemptive wait \(resetDelay)s")
            try await Task.sleep(nanoseconds: UInt64(resetDelay * 1_000_000_000))
        }

        // For 204 No Content (typing indicator), return empty dict
        if httpResponse.statusCode == 204 {
            return [:]
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // Check for API error responses
            if httpResponse.statusCode == 401 {
                throw DiscordError.invalidToken
            }
            throw DiscordError.invalidResponse
        }

        // Check for Discord API error
        if let code = json["code"] as? Int, let message = json["message"] as? String {
            if code == 0 && httpResponse.statusCode == 401 {
                throw DiscordError.invalidToken
            }
            throw DiscordError.apiError("\(code): \(message)")
        }

        return json
    }
}

// MARK: - Errors

enum DiscordError: LocalizedError {
    case invalidToken
    case invalidResponse
    case apiError(String)
    case rateLimitExhausted
    case gatewayError(String)

    var errorDescription: String? {
        switch self {
        case .invalidToken: return "Invalid Discord bot token"
        case .invalidResponse: return "Invalid response from Discord API"
        case .apiError(let msg): return "Discord API error: \(msg)"
        case .rateLimitExhausted: return "Discord rate limit retries exhausted"
        case .gatewayError(let msg): return "Discord Gateway error: \(msg)"
        }
    }
}
