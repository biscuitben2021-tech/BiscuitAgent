import Foundation
import CryptoKit

// MARK: - WhatsApp Adapter (Meta Cloud API)
// Connects to WhatsApp via the Meta Cloud API. Webhook-based — requires a public
// URL via TunnelManager so Meta's servers can deliver incoming messages.
//
// Setup:
//   1. Create a Meta Developer app at https://developers.facebook.com/
//   2. Add the WhatsApp product to the app
//   3. Generate a permanent access token (or use the temporary test token)
//   4. Note the Phone Number ID from the WhatsApp Sandbox/Production panel
//   5. Set the webhook URL to the tunnel URL + /webhook/whatsapp
//   6. Set a verify token (shared secret) for webhook verification
//   7. Subscribe to the "messages" webhook field
//
// Three secrets stored in Keychain:
//   - gateway_whatsapp_token       (permanent access token)
//   - gateway_whatsapp_phone_id    (phone number ID from Meta dashboard)
//   - gateway_whatsapp_app_secret  (app secret for webhook signature verification)

final class WhatsAppAdapter: PlatformAdapter {

    // MARK: - PlatformAdapter Properties

    let platformID = "whatsapp"
    let displayName = "WhatsApp"
    let requiresWebhook = true
    let supportsMessageEditing = false
    let maxMessageLength = 4096
    let markdownFlavor = "whatsapp"

    private(set) var status: PlatformAdapterStatus = .disconnected

    // MARK: - Configuration

    private let accessToken: String
    private let phoneNumberID: String
    private let appSecret: String
    private let apiBaseURL = "https://graph.facebook.com/v21.0"

    private var onMessage: (@Sendable (PlatformMessage) async -> Void)?
    private var webhookURL: String?

    init(accessToken: String, phoneNumberID: String, appSecret: String) {
        self.accessToken = accessToken
        self.phoneNumberID = phoneNumberID
        self.appSecret = appSecret
    }

    // MARK: - Lifecycle

    func start(webhookURL: String?, onMessage: @escaping @Sendable (PlatformMessage) async -> Void) async throws {
        self.onMessage = onMessage
        self.webhookURL = webhookURL
        status = .connecting

        // Verify the token and phone number ID work
        guard try await testConnection() else {
            status = .error
            throw WhatsAppError.invalidToken
        }

        if webhookURL == nil {
            BiscuitsLog.gateway.warning("WhatsApp adapter started without webhook URL — incoming messages won't be received. Enable the tunnel in settings.")
        }

        status = .connected
        BiscuitsLog.gateway.info("WhatsApp adapter started — webhook: \(webhookURL ?? "none")")
    }

    func stop() async {
        onMessage = nil
        webhookURL = nil
        status = .disconnected
        BiscuitsLog.gateway.info("WhatsApp adapter stopped")
    }

    // MARK: - Sending

    func sendMessage(chatID: String, text: String) async throws -> String {
        let body: [String: Any] = [
            "messaging_product": "whatsapp",
            "to": chatID,
            "type": "text",
            "text": ["body": text] as [String: Any]
        ]

        let response = try await apiCall(
            method: "POST",
            path: "/\(phoneNumberID)/messages",
            body: body
        )

        // Extract message ID from response
        if let messages = response["messages"] as? [[String: Any]],
           let first = messages.first,
           let messageID = first["id"] as? String {
            return messageID
        }

        throw WhatsAppError.invalidResponse
    }

    /// Agent-facing outbound send (tooladd4-22-4:16plan.md §2.3). Thin alias
    /// over `sendMessage`. The outbound tool's caller validates the phone
    /// number as E.164 before calling this.
    func sendToPhone(phone: String, text: String) async throws -> String {
        return try await sendMessage(chatID: phone, text: text)
    }

    func sendTypingIndicator(chatID: String) async throws {
        // WhatsApp Cloud API does not support typing indicators — no-op
    }

    var supportsFileAttachments: Bool { true }

    func sendFile(chatID: String, fileURL: URL, caption: String?, kind: PlatformFileKind) async throws {
        // WhatsApp's flow is two-step: upload to /media to get a media_id,
        // then send a message of type=image|audio|video|document referencing
        // that media_id. media_ids are valid for ~30 days.
        let data = try Data(contentsOf: fileURL)
        let filename = fileURL.lastPathComponent
        let mime = kind.mimeType(for: filename)

        // Step 1: upload bytes
        var form = MultipartFormBuilder()
        form.appendField(name: "messaging_product", value: "whatsapp")
        form.appendField(name: "type", value: mime)
        form.appendFile(name: "file", filename: filename, mime: mime, data: data)
        form.finalize()

        guard let uploadURL = URL(string: "\(apiBaseURL)/\(phoneNumberID)/media") else {
            throw WhatsAppError.invalidResponse
        }
        var uploadRequest = URLRequest(url: uploadURL)
        uploadRequest.httpMethod = "POST"
        uploadRequest.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        uploadRequest.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        uploadRequest.timeoutInterval = 60
        uploadRequest.httpBody = form.body

        let (uploadData, uploadResponse) = try await URLSession.shared.loggedData(
            for: uploadRequest,
            tool: "gateway_whatsapp",
            risk: .gateway
        )
        guard let httpResp = uploadResponse as? HTTPURLResponse, httpResp.statusCode == 200,
              let uploadJSON = try? JSONSerialization.jsonObject(with: uploadData) as? [String: Any],
              let mediaID = uploadJSON["id"] as? String else {
            throw WhatsAppError.invalidResponse
        }

        // Step 2: send message referencing media_id. Map our coarse `kind`
        // to WhatsApp's message-type vocabulary. Caption is supported for
        // image / video / document; for audio we send a follow-up text.
        let mediaType: String = {
            switch kind {
            case .image:    return "image"
            case .audio:    return "audio"
            case .video:    return "video"
            case .document: return "document"
            }
        }()
        var mediaPayload: [String: Any] = ["id": mediaID]
        if let caption, !caption.isEmpty, kind != .audio {
            mediaPayload["caption"] = caption
        }
        if kind == .document {
            // Help the recipient by surfacing the original filename in their
            // chat — without this, WhatsApp shows a generic "Document".
            mediaPayload["filename"] = filename
        }
        let messageBody: [String: Any] = [
            "messaging_product": "whatsapp",
            "to": chatID,
            "type": mediaType,
            mediaType: mediaPayload
        ]
        _ = try await apiCall(
            method: "POST",
            path: "/\(phoneNumberID)/messages",
            body: messageBody
        )
        if let caption, !caption.isEmpty, kind == .audio {
            _ = try? await sendMessage(chatID: chatID, text: caption)
        }
    }

    func testConnection() async throws -> Bool {
        let response = try await apiCall(
            method: "GET",
            path: "/\(phoneNumberID)",
            body: nil
        )
        // A valid phone number ID returns the phone number details
        return response["id"] as? String != nil
    }

    // MARK: - Webhook Handling

    /// Called by LocalServer when a POST /webhook/whatsapp arrives.
    /// Parses the incoming webhook payload and dispatches messages.
    func handleWebhook(body: Data, headers: [String: String]) async -> Bool {
        // Signature verification is MANDATORY. Webhooks are the only trust
        // boundary for inbound WhatsApp messages — an attacker who knows the
        // public webhook URL can otherwise inject arbitrary messages if the
        // app secret is missing. Fail closed when no secret is configured.
        guard !appSecret.isEmpty else {
            BiscuitsLog.gateway.error("WhatsApp webhook rejected: no app secret configured — cannot verify signature")
            return false
        }
        guard verifySignature(body: body, headers: headers) else {
            BiscuitsLog.gateway.warning("WhatsApp webhook signature verification failed")
            return false
        }

        // Parse the webhook payload
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let entries = json["entry"] as? [[String: Any]] else {
            return false
        }

        for entry in entries {
            guard let changes = entry["changes"] as? [[String: Any]] else { continue }

            for change in changes {
                guard let value = change["value"] as? [String: Any] else { continue }

                // Process incoming messages
                if let messages = value["messages"] as? [[String: Any]] {
                    for message in messages {
                        await processIncomingMessage(message, metadata: value)
                    }
                }

                // Process message statuses (delivered, read, etc.) — log only
                if let statuses = value["statuses"] as? [[String: Any]] {
                    for statusEntry in statuses {
                        let statusValue = statusEntry["status"] as? String ?? "unknown"
                        let msgID = statusEntry["id"] as? String ?? ""
                        BiscuitsLog.gateway.debug("WhatsApp message \(msgID) status: \(statusValue)")
                    }
                }
            }
        }

        return true
    }

    // MARK: - Message Processing

    private func processIncomingMessage(_ message: [String: Any], metadata: [String: Any]) async {
        guard let from = message["from"] as? String,
              let messageID = message["id"] as? String,
              let type = message["type"] as? String else { return }

        // Only handle text messages for now. For image / audio / document
        // / video types, surface a friendly reply so the sender isn't left
        // wondering why their photo disappeared. Stickers / reactions /
        // location / contacts are still silently dropped — they're rarely
        // user-intent signals and a "I can't handle this" reply for every
        // reaction would be obnoxious.
        guard type == "text",
              let textObj = message["text"] as? [String: Any],
              let body = textObj["body"] as? String, !body.isEmpty else {
            BiscuitsLog.gateway.info("WhatsApp received non-text message type: \(type) — skipping")
            // Send a friendly reply for the attachment kinds users
            // actually expect a response to.
            switch type {
            case "image", "audio", "document", "video":
                _ = try? await sendMessage(
                    chatID: from,
                    text: "I received your \(type) but I can't process attachments yet — please describe what you'd like me to help with."
                )
            default:
                break
            }
            return
        }

        // Parse timestamp
        let timestamp: Date
        if let ts = message["timestamp"] as? String, let tsInterval = TimeInterval(ts) {
            timestamp = Date(timeIntervalSince1970: tsInterval)
        } else {
            timestamp = Date()
        }

        // Extract sender name from contacts metadata. WhatsApp display
        // names are sender-controlled, untrusted strings — they end up in
        // the agent's system prompt, the UI, and conversation history.
        // An attacker can inject control characters or markdown link
        // syntax into their display name (`[click here](evil)`,
        // newlines, RTL overrides, zero-width characters). Sanitize at
        // adapter ingestion so the bad string never reaches downstream
        // surfaces. Strip control + bidi-override codepoints and cap
        // length at 64 chars — comfortably above any legitimate name
        // and small enough that an injected name can't dominate a
        // system-prompt block. Mirrors the sanitisation in
        // `AgentNetworkManager.setStatus` for the same threat class.
        var senderName: String? = nil
        if let contacts = metadata["contacts"] as? [[String: Any]],
           let contact = contacts.first,
           let profile = contact["profile"] as? [String: Any],
           let raw = profile["name"] as? String {
            senderName = Self.sanitizeDisplayName(raw)
        }

        let platformMessage = PlatformMessage(
            platform: platformID,
            platformUserID: from,
            platformChatID: from, // WhatsApp uses phone number as both user and chat ID
            platformMessageID: messageID,
            text: body,
            attachments: [],
            replyToMessageID: (message["context"] as? [String: Any])?["id"] as? String,
            timestamp: timestamp,
            userName: senderName
        )

        // Send read receipt (best-effort)
        await sendReadReceipt(messageID: messageID)

        // Deliver to gateway
        await onMessage?(platformMessage)
    }

    /// Sanitise a sender-supplied WhatsApp display name. Strips ASCII +
    /// Unicode control characters (NUL, BEL, ESC, etc.), bidi-override
    /// codepoints (U+202A–U+202E, U+2066–U+2069 — used for right-to-left
    /// trickery in chat displays), and zero-width characters (U+200B–U+200F,
    /// U+FEFF — used to hide payloads in apparently-empty strings). Caps
    /// length at 64 chars so a giant adversarial name cannot dominate a
    /// system-prompt block or push other context out. Returns nil for
    /// strings that are empty after sanitisation.
    private static func sanitizeDisplayName(_ raw: String) -> String? {
        var allowed = CharacterSet()
        // Letters, numbers, punctuation, symbols, separators — everything
        // that's normally fine in a name. Reject control / format /
        // private-use scalars where injection lives.
        allowed.formUnion(.letters)
        allowed.formUnion(.decimalDigits)
        allowed.formUnion(.punctuationCharacters)
        allowed.formUnion(.symbols)
        allowed.formUnion(.whitespaces)
        // The bidi-override range (U+202A–U+202E, U+2066–U+2069) and the
        // zero-width range (U+200B–U+200F, U+FEFF) fall under the
        // `.symbols` and `.whitespaces` umbrella in some Unicode tables.
        // Explicitly subtract them.
        let bidiOverrides: [UInt32] = [
            0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
            0x2066, 0x2067, 0x2068, 0x2069,
            0x200B, 0x200C, 0x200D, 0x200E, 0x200F,
            0xFEFF
        ]
        for cp in bidiOverrides {
            if let scalar = Unicode.Scalar(cp) {
                allowed.remove(scalar)
            }
        }
        var cleaned = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            // Newlines and tabs are stripped — display name is a single
            // line, no exceptions.
            if scalar == "\n" || scalar == "\r" || scalar == "\t" { continue }
            if allowed.contains(scalar) {
                cleaned.append(scalar)
            }
        }
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        // Cap at 64 UTF-16 chars (Telegram, Slack, Discord all converge
        // around this size for display name caps).
        if trimmed.count <= 64 { return trimmed }
        return String(trimmed.prefix(64))
    }

    // MARK: - Read Receipts

    private func sendReadReceipt(messageID: String) async {
        let body: [String: Any] = [
            "messaging_product": "whatsapp",
            "status": "read",
            "message_id": messageID
        ]
        _ = try? await apiCall(
            method: "POST",
            path: "/\(phoneNumberID)/messages",
            body: body
        )
    }

    // MARK: - Signature Verification

    /// Verify the X-Hub-Signature-256 header using HMAC-SHA256 of the body
    /// with the app secret. This ensures the webhook payload is genuinely
    /// from Meta and hasn't been tampered with.
    private func verifySignature(body: Data, headers: [String: String]) -> Bool {
        guard let signature = headers["x-hub-signature-256"] else {
            return false
        }

        // Signature format: "sha256=<hex>"
        guard signature.hasPrefix("sha256=") else {
            return false
        }

        let expectedHex = String(signature.dropFirst(7))
        let key = SymmetricKey(data: Data(appSecret.utf8))

        // Decode the expected HMAC to raw bytes so we can use CryptoKit's
        // `isValidAuthenticationCode` — which is a true constant-time
        // compare. The previous hand-rolled `if a != b { match = false }`
        // loop has a data-dependent branch that a sufficiently-smart
        // compiler can hoist into an early-exit, leaking the position of
        // the first mismatching byte through wall-clock timing.
        guard let expectedBytes = hexToData(expectedHex) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            expectedBytes, authenticating: body, using: key
        )
    }

    /// Decode a hex string to raw bytes. Returns nil on odd length or
    /// any non-hex character.
    private func hexToData(_ hex: String) -> Data? {
        let chars = Array(hex.lowercased())
        guard chars.count % 2 == 0 else { return nil }
        var data = Data(capacity: chars.count / 2)
        var idx = 0
        while idx < chars.count {
            let high = hexNibble(chars[idx])
            let low = hexNibble(chars[idx + 1])
            guard let h = high, let l = low else { return nil }
            data.append((h << 4) | l)
            idx += 2
        }
        return data
    }

    private func hexNibble(_ c: Character) -> UInt8? {
        // BUG FIX (force unwrap): even though the range patterns below only
        // match characters that should have an asciiValue, a multi-scalar
        // grapheme cluster could in principle compare within the range and
        // have a nil asciiValue (Character.asciiValue is nil for any cluster
        // wider than one ASCII scalar). Use a non-trapping path instead of
        // `c.asciiValue!` so a malformed hex byte returns nil cleanly.
        guard let v = c.asciiValue else { return nil }
        switch c {
        case "0"..."9": return v - 0x30          // '0' == 0x30
        case "a"..."f": return v - 0x61 + 10     // 'a' == 0x61
        default: return nil
        }
    }

    // MARK: - API Helpers

    @discardableResult
    private func apiCall(method: String, path: String, body: [String: Any]?, retryCount: Int = 0) async throws -> [String: Any] {
        guard let url = URL(string: "\(apiBaseURL)\(path)") else {
            throw WhatsAppError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15

        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await URLSession.shared.loggedData(
            for: request,
            tool: "gateway_whatsapp",
            risk: .gateway
        )

        guard let httpResponse = response as? HTTPURLResponse else {
            throw WhatsAppError.invalidResponse
        }

        // Rate limit handling
        if httpResponse.statusCode == 429 {
            guard retryCount < 5 else {
                BiscuitsLog.gateway.error("WhatsApp rate limit retries exhausted (\(retryCount) attempts) for \(method) \(path)")
                throw WhatsAppError.rateLimitExhausted
            }
            let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After")
                .flatMap(Double.init) ?? 5.0
            BiscuitsLog.gateway.warning("WhatsApp rate limited — retry \(retryCount + 1)/5 after \(retryAfter)s")
            try await Task.sleep(nanoseconds: UInt64(retryAfter * 1_000_000_000))
            return try await apiCall(method: method, path: path, body: body, retryCount: retryCount + 1)
        }

        // Handle auth errors
        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            throw WhatsAppError.invalidToken
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WhatsAppError.invalidResponse
        }

        // Check for Meta API error structure
        if let error = json["error"] as? [String: Any],
           let message = error["message"] as? String {
            let code = error["code"] as? Int ?? 0
            throw WhatsAppError.apiError("\(code): \(message)")
        }

        return json
    }
}

// MARK: - Errors

enum WhatsAppError: LocalizedError {
    case invalidToken
    case invalidResponse
    case apiError(String)
    case rateLimitExhausted
    case webhookVerificationFailed

    var errorDescription: String? {
        switch self {
        case .invalidToken: return "Invalid WhatsApp access token or phone number ID"
        case .invalidResponse: return "Invalid response from WhatsApp API"
        case .apiError(let msg): return "WhatsApp API error: \(msg)"
        case .rateLimitExhausted: return "WhatsApp rate limit retries exhausted"
        case .webhookVerificationFailed: return "WhatsApp webhook signature verification failed"
        }
    }
}
