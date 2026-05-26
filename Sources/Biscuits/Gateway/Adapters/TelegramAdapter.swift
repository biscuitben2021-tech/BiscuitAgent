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
    /// Serializes access to `lastUpdateID` and `pendingUpdateCount`. These
    /// are mutated from both the poll loop task and any concurrent handler
    /// continuations; without synchronization we'd risk duplicate message
    /// delivery (re-processing an update) or dropped updates (losing a
    /// write). (Fix for M1.)
    private let stateLock = NSLock()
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
        // parse_mode is intentionally omitted. Agent output routinely contains
        // characters that are significant in Telegram's Markdown (`_`, `*`,
        // `` ` ``, `[`, `]`, `(`, `)` from code blocks, filenames with
        // underscores, etc.). Escaping every outbound message correctly for
        // MarkdownV2 is fragile; sending as plain text gives reliable
        // delivery at the cost of no rich formatting. (Fix for M2.)
        let params: [String: Any] = [
            "chat_id": chatID,
            "text": text
        ]

        let response = try await apiCall("sendMessage", params: params)

        guard let result = response["result"] as? [String: Any],
              let messageID = result["message_id"] as? Int else {
            throw TelegramError.invalidResponse
        }

        return String(messageID)
    }

    /// Agent-facing outbound send (tooladd4-22-4:16plan.md §2.3). Thin alias
    /// over `sendMessage`. The outbound tool's caller validates the chat ID
    /// grammar (signed int) before calling this.
    func sendToChat(chatID: String, text: String) async throws -> String {
        return try await sendMessage(chatID: chatID, text: text)
    }

    func editMessage(id: String, chatID: String, newText: String) async throws {
        guard !newText.isEmpty else { return }

        // See sendMessage above — parse_mode is intentionally omitted.
        let params: [String: Any] = [
            "chat_id": chatID,
            "message_id": Int(id) ?? 0,
            "text": newText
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

    var supportsFileAttachments: Bool { true }

    func sendFile(chatID: String, fileURL: URL, caption: String?, kind: PlatformFileKind) async throws {
        // Telegram exposes per-kind upload endpoints. Photos give a rich
        // preview but cap at 10 MB and may re-encode; sendDocument preserves
        // bytes up to 50 MB. We pick by `kind`.
        let (method, fieldName, action): (String, String, String) = {
            switch kind {
            case .image:    return ("sendPhoto",    "photo",    "upload_photo")
            case .audio:    return ("sendAudio",    "audio",    "upload_voice")
            case .video:    return ("sendVideo",    "video",    "upload_video")
            case .document: return ("sendDocument", "document", "upload_document")
            }
        }()
        let actionParams: [String: Any] = ["chat_id": chatID, "action": action]
        _ = try? await apiCall("sendChatAction", params: actionParams)

        let data = try Data(contentsOf: fileURL)
        let filename = fileURL.lastPathComponent
        let mime = kind.mimeType(for: filename)

        var form = MultipartFormBuilder()
        form.appendField(name: "chat_id", value: chatID)
        if let caption, !caption.isEmpty {
            // Truncate to Telegram's 1024 char caption cap to avoid the
            // server-side rejection that drops the whole upload.
            let capped = caption.utf16.count > 1024
                ? String(caption.prefix(1000)) + "…"
                : caption
            form.appendField(name: "caption", value: capped)
        }
        form.appendFile(name: fieldName, filename: filename, mime: mime, data: data)
        form.finalize()

        guard let url = URL(string: "\(baseURL)/\(method)") else {
            throw TelegramError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        request.httpBody = form.body

        let (respData, response) = try await URLSession.shared.loggedData(
            for: request,
            tool: "gateway_telegram",
            risk: .gateway
        )
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw TelegramError.invalidResponse
        }
        if let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
           let ok = json["ok"] as? Bool, ok == false {
            let desc = (json["description"] as? String) ?? "unknown"
            throw TelegramError.apiError(desc)
        }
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

    /// Pre-auth hard cap on the inbound text byte length per message.
    /// Telegram's documented `message.text` limit is 4096 UTF-16 chars
    /// (~12 KB UTF-8 worst case). We cap at 32 KB UTF-8 here — well
    /// inside Telegram's spec but below any reasonable abuse threshold.
    /// The gateway-level `isUserAuthorized` check runs AFTER this
    /// adapter materialises `PlatformMessage.text`, so the allowlist
    /// cannot defend against a hostile bot (e.g. an attacker who
    /// guessed the bot token from credential reuse) sending a multi-MB
    /// `text` to OOM the process before authorisation runs. The cap
    /// fails the message early — the update is acked so Telegram does
    /// not retry, and the user sees nothing.
    private static let maxInboundTextBytes = 32 * 1024

    /// Pre-auth hard cap on the entire `getUpdates` response body. A
    /// hostile bot token sender could craft a single 50 MB poll response.
    /// `URLSession.shared.loggedData` does not currently impose a body
    /// cap, so we set one explicitly here. 4 MB is plenty for a batch
    /// of ~100 normal messages even with maximum text size each.
    private static let maxPollResponseBytes = 4 * 1024 * 1024

    /// Count of updates currently being processed. Used for backpressure.
    private var pendingUpdateCount = 0

    private func pollLoop() async {
        var backoff: UInt64 = 1_000_000_000 // 1 second
        // Track consecutive parse/encode errors so a programming bug (not a
        // transient network error) is escalated rather than silently spinning
        // forever in the backoff loop. After `parseErrorThreshold`
        // consecutive errors that look like our own bug, log a one-shot
        // hard failure and stay in `.error` permanently rather than
        // transitioning back to `.connecting` and retrying.
        var consecutiveParseErrors = 0
        let parseErrorThreshold = 5

        while !Task.isCancelled {
            do {
                let updates = try await getUpdates()
                backoff = 1_000_000_000 // reset on success
                consecutiveParseErrors = 0
                // BUG FIX: after a recovery from an earlier poll error the status
                // was left at `.connecting` forever, even though messages were
                // flowing again. Reflect "we just successfully polled" so the
                // settings UI status pill recovers.
                if status != .connected { status = .connected }

                // Backpressure: if too many updates are queued, skip this batch
                // and let the agent catch up. The updates are acknowledged (via
                // lastUpdateID) so Telegram won't re-deliver them.
                let currentPending = stateLock.withLock { pendingUpdateCount }
                if currentPending > Self.maxPendingUpdates {
                    BiscuitsLog.gateway.warning("Telegram backpressure: \(currentPending) pending updates, dropping \(updates.count) new updates")
                    // Still update lastUpdateID so these are acknowledged
                    stateLock.withLock {
                        for update in updates {
                            if let uid = update["update_id"] as? Int {
                                lastUpdateID = max(lastUpdateID, uid)
                            }
                        }
                    }
                } else {
                    for update in updates {
                        guard !Task.isCancelled else { return }
                        stateLock.withLock { pendingUpdateCount += 1 }
                        await processUpdate(update)
                        stateLock.withLock { pendingUpdateCount -= 1 }
                    }
                }
            } catch {
                if Task.isCancelled { return }

                BiscuitsLog.gateway.error("Telegram poll error: \(error.localizedDescription)")
                status = .error

                // Differentiate transient (network/HTTP) errors from
                // permanent (programming) ones. `URLError` and
                // `TelegramError.invalidResponse` / `.apiError` /
                // `.rateLimitExhausted` represent transient or
                // server-side issues — keep retrying. A bare `Error`
                // from `JSONSerialization.data`-throwing on a bad
                // params dict, or a decode trap elsewhere, is a
                // programming bug — repeating it forever just spins
                // the loop without making progress. After
                // `parseErrorThreshold` consecutive non-network
                // errors, surface a permanent .error to the UI and
                // stop polling.
                let isTransient = (error is URLError) ||
                    (error is TelegramError)
                if isTransient {
                    consecutiveParseErrors = 0
                } else {
                    consecutiveParseErrors += 1
                    if consecutiveParseErrors >= parseErrorThreshold {
                        BiscuitsLog.gateway.error(
                            "Telegram poll loop hit \(consecutiveParseErrors) consecutive non-network errors — stopping. Likely a programming bug. Last error: \(error.localizedDescription)"
                        )
                        status = .error
                        return
                    }
                }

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
        let snapshot = stateLock.withLock { lastUpdateID }
        if snapshot > 0 {
            params["offset"] = snapshot + 1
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
        // BUG FIX (at-least-once delivery): the previous version advanced
        // `lastUpdateID` unconditionally before calling `onMessage`. If the
        // downstream handler threw or the app crashed mid-processing, the
        // update was already acknowledged on the next `getUpdates` offset
        // and Telegram would not redeliver it — the message was lost. Move
        // the ack to AFTER the handler completes so a failure leaves the
        // update on the server for retry (the `getUpdates` timeout / next
        // poll will re-deliver). This is at-least-once rather than
        // at-most-once semantics, which is the correct default for user
        // messages: delivering twice is an annoyance, dropping is a bug.

        guard let message = update["message"] as? [String: Any],
              let text = message["text"] as? String,
              let chat = message["chat"] as? [String: Any],
              let chatID = chat["id"],
              let from = message["from"] as? [String: Any],
              let userID = from["id"] else {
            // Updates we can't parse (non-message events, malformed) are safe
            // to ack — they won't succeed on retry and we'd loop forever.
            stateLock.withLock { lastUpdateID = max(lastUpdateID, updateID) }
            return
        }

        // Pre-auth hard cap: reject oversized `text` BEFORE handing off
        // to `onMessage` (which then runs the gateway-level allowlist).
        // An attacker who guessed the bot token could otherwise OOM the
        // process by sending a multi-MB `text` payload, even though the
        // message would ultimately be rejected by the allowlist. Acking
        // the update prevents Telegram from re-delivering the same
        // oversized payload. See `maxInboundTextBytes` doc.
        if text.utf8.count > Self.maxInboundTextBytes {
            let userIDDesc = "\(userID)"
            let chatIDDesc = "\(chatID)"
            BiscuitsLog.gateway.warning(
                "Telegram dropped oversized inbound message (\(text.utf8.count) bytes > cap \(Self.maxInboundTextBytes)) from user \(userIDDesc), chat \(chatIDDesc)"
            )
            stateLock.withLock { lastUpdateID = max(lastUpdateID, updateID) }
            return
        }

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
        // Ack only AFTER the handler completes. See the note at the top of
        // this method.
        stateLock.withLock { lastUpdateID = max(lastUpdateID, updateID) }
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

        let (data, response) = try await URLSession.shared.loggedData(
            for: request,
            tool: "gateway_telegram",
            risk: .gateway
        )

        // Pre-auth hard cap on response body. A hostile bot token sender
        // could craft a giant `getUpdates` response (5+ MB) and OOM the
        // adapter before per-message inspection. URLSession.loggedData
        // does not currently cap; enforce it here.
        guard data.count <= Self.maxPollResponseBytes else {
            BiscuitsLog.gateway.warning(
                "Telegram dropped oversized response body (\(data.count) bytes > cap \(Self.maxPollResponseBytes)) for method \(method)"
            )
            throw TelegramError.invalidResponse
        }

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
