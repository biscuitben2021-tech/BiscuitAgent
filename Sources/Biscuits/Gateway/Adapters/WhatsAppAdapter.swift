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

    func sendTypingIndicator(chatID: String) async throws {
        // WhatsApp Cloud API does not support typing indicators — no-op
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
        // Verify webhook signature if app secret is configured
        if !appSecret.isEmpty {
            guard verifySignature(body: body, headers: headers) else {
                BiscuitsLog.gateway.warning("WhatsApp webhook signature verification failed")
                return false
            }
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

        // Only handle text messages for now
        guard type == "text",
              let textObj = message["text"] as? [String: Any],
              let body = textObj["body"] as? String, !body.isEmpty else {
            BiscuitsLog.gateway.info("WhatsApp received non-text message type: \(type) — skipping")
            return
        }

        // Parse timestamp
        let timestamp: Date
        if let ts = message["timestamp"] as? String, let tsInterval = TimeInterval(ts) {
            timestamp = Date(timeIntervalSince1970: tsInterval)
        } else {
            timestamp = Date()
        }

        // Extract sender name from contacts metadata
        var senderName: String? = nil
        if let contacts = metadata["contacts"] as? [[String: Any]],
           let contact = contacts.first,
           let profile = contact["profile"] as? [String: Any] {
            senderName = profile["name"] as? String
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
        let hmac = HMAC<SHA256>.authenticationCode(for: body, using: key)
        let computedHex = hmac.map { String(format: "%02x", $0) }.joined()

        // Constant-time comparison to prevent timing attacks
        guard computedHex.count == expectedHex.count else { return false }
        var match = true
        for (a, b) in zip(computedHex.utf8, expectedHex.utf8) {
            if a != b { match = false }
        }
        return match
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

        let (data, response) = try await URLSession.shared.data(for: request)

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
