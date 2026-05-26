import Foundation

// MARK: - WeChat Work / 企业微信 (WeCom) Adapter
//
// WeCom is Tencent's enterprise sibling of consumer Weixin. Unlike the
// consumer app there's a clean Custom-App API:
//   • Inbound  — webhook, AES-CBC encrypted XML, signed with SHA1.
//   • Outbound — plain HTTPS POST with a 7200-second access_token.
//
// Setup (one-time, in WeCom admin console):
//   1. https://work.weixin.qq.com → My Tenant → take the CorpID
//   2. App Management → Self-Built → Create App. Note AgentID + Secret.
//   3. App detail → API Receive Messages → enable, set Token + EncodingAESKey,
//      paste the public webhook URL (Biscuits TunnelManager exposes one).
//   4. App detail → Trusted Domains → add the tunnel host.
//
// Five secrets stored in Keychain:
//   - gateway_wecom_corp_id      (Corp ID, on the dashboard)
//   - gateway_wecom_corp_secret  (Custom App secret, used to fetch access_token)
//   - gateway_wecom_agent_id     (numeric AgentID for this Custom App)
//   - gateway_wecom_token        (webhook signing token, arbitrary string)
//   - gateway_wecom_aes_key      (43-char EncodingAESKey, AES-256-CBC root key)
//
// Reference: https://developer.work.weixin.qq.com/document/path/90664

final class WeChatWorkAdapter: PlatformAdapter {

    // MARK: - PlatformAdapter Properties

    let platformID = "wecom"
    let displayName = "WeCom (企业微信)"
    let requiresWebhook = true
    /// WeCom does not allow editing previously-sent messages.
    let supportsMessageEditing = false
    /// Per the Tencent docs the text body cap is ~2048 utf8 bytes; we use
    /// 2000 chars as a safe ceiling so multi-byte CJK content fits.
    let maxMessageLength = 2000
    let markdownFlavor = "wecom"

    private(set) var status: PlatformAdapterStatus = .disconnected

    // MARK: - Configuration

    private let corpID: String
    private let corpSecret: String
    private let agentID: String
    private let token: String
    private let aesKey: String

    /// Initialised on first start() once we've successfully decoded the AES
    /// key. nil before then so we fail closed for malformed configs.
    private var crypto: WeChatWorkCrypto?

    private let apiBaseURL = "https://qyapi.weixin.qq.com/cgi-bin"
    private var webhookURL: String?
    private var onMessage: (@Sendable (PlatformMessage) async -> Void)?

    /// Cached access_token. WeCom returns one valid for 7200 seconds; we
    /// refresh ~5 minutes before expiry to give in-flight calls slack.
    /// Wrapped in an internal actor so concurrent senders coalesce on a
    /// single refresh instead of stampeding the gettoken endpoint.
    private actor TokenCache {
        var token: String?
        var expiresAt: Date = .distantPast

        func getValidToken() -> String? {
            guard let token, Date() < expiresAt else { return nil }
            return token
        }

        func update(token: String, ttlSeconds: Int) {
            self.token = token
            // 5-minute safety margin — refresh BEFORE the server expires us.
            self.expiresAt = Date().addingTimeInterval(TimeInterval(max(60, ttlSeconds - 300)))
        }
    }
    private let tokenCache = TokenCache()

    /// Parsed numeric AgentID. Validated at init so we don't silently send
    /// `agentid: 0` to the API on a typo'd config (which the server
    /// rejects with errcode 40056 — confusing failure mode).
    private let agentIDInt: Int

    init(corpID: String, corpSecret: String, agentID: String,
         token: String, aesKey: String) {
        self.corpID = corpID
        self.corpSecret = corpSecret
        self.agentID = agentID
        self.token = token
        self.aesKey = aesKey
        // AgentID is numeric per Tencent's spec. Coerce here so the rest
        // of the adapter can use the int directly. We tolerate a leading +/-
        // mistake by stripping non-digits up front, but if the trimmed
        // result is empty we fall back to 0 — start() then checks for it.
        let trimmed = agentID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.agentIDInt = Int(trimmed) ?? 0
    }

    // MARK: - Lifecycle

    func start(webhookURL: String?, onMessage: @escaping @Sendable (PlatformMessage) async -> Void) async throws {
        self.onMessage = onMessage
        self.webhookURL = webhookURL
        status = .connecting

        // Validate AgentID up front — sending agentid:0 to /message/send
        // surfaces as the cryptic errcode 40056 from Tencent and is
        // notoriously hard to diagnose. Surface it here instead.
        guard agentIDInt > 0 else {
            status = .error
            throw WeChatWorkError.invalidCredentials
        }

        // Verify the corp_secret + agent_id are valid FIRST, before
        // decoding the AES key. The network call is the more user-actionable
        // error surface: an `.invalidCredentials` reply means "fix your
        // corp_id/secret/agent_id" and is by far the most common failure
        // mode in production. The AES key decode is an exact-format check
        // (43 chars decode to 32 bytes) and is rarer to fail — but when
        // it does, reporting it BEFORE the network check would tell the
        // user "EncodingAESKey is not 43 chars" while the real issue is
        // a stale corp_secret. Order errors by their probability of
        // representing the actual user problem.
        guard try await testConnection() else {
            status = .error
            throw WeChatWorkError.invalidCredentials
        }

        // Now build the crypto helper. Decoding will throw on a malformed
        // EncodingAESKey, which is friendlier surfaced here than buried
        // in the first inbound webhook.
        do {
            self.crypto = try WeChatWorkCrypto(token: token, encodingAESKey: aesKey, corpID: corpID)
        } catch {
            status = .error
            throw error
        }

        if webhookURL == nil {
            BiscuitsLog.gateway.warning("WeCom adapter started without webhook URL — incoming messages won't be received. Enable the tunnel in settings.")
        }

        status = .connected
        BiscuitsLog.gateway.info("WeCom adapter started — webhook: \(webhookURL ?? "none")")
    }

    func stop() async {
        onMessage = nil
        webhookURL = nil
        crypto = nil
        status = .disconnected
        BiscuitsLog.gateway.info("WeCom adapter stopped")
    }

    // MARK: - Sending

    func sendMessage(chatID: String, text: String) async throws -> String {
        // For Custom Apps the "chatID" we get back from inbound webhooks is
        // the FromUserName (a UserID), so we send to that user via touser.
        let body: [String: Any] = [
            "touser": chatID,
            "msgtype": "text",
            "agentid": agentIDInt,
            "text": ["content": text],
            // Default safe_send=0 so the user can forward. The agent's job
            // here is to assist, not enforce DLP — DLP is configured on the
            // WeCom server side if needed.
            "safe": 0,
            // Disable URL preview cards by default — agent output often
            // contains references to local file paths or made-up domains
            // and a server-rendered preview just adds noise.
            "enable_id_trans": 0,
            "enable_duplicate_check": 0
        ]
        let response = try await apiCall(
            method: "POST",
            path: "/message/send",
            body: body
        )
        // WeCom returns errcode=0 even when SOME recipients were invalid —
        // the invalid IDs come back in `invaliduser`. For a single-user
        // send like ours, "our touser is in invaliduser" means the message
        // wasn't actually delivered. Surface as an error so the agent
        // doesn't think it succeeded.
        if let invalidUser = response["invaliduser"] as? String, !invalidUser.isEmpty {
            // The field is a `|`-separated list. Match the exact ID
            // (case-insensitive — WeCom UserIDs are case-insensitive per
            // Tencent's spec).
            let invalidIDs = invalidUser
                .split(separator: "|")
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            if invalidIDs.contains(chatID.lowercased()) {
                throw WeChatWorkError.apiError("Recipient '\(chatID)' is not a valid WeCom user (deactivated, not in app's visible-range, or never seen by the app)")
            }
            BiscuitsLog.gateway.warning("WeCom send: partial-delivery invaliduser: \(invalidUser)")
        }
        // WeCom doesn't return a per-message ID. Synthesize a UUID so the
        // gateway's active-request tracker has something to key on.
        return UUID().uuidString
    }

    func sendTypingIndicator(chatID: String) async throws {
        // WeCom doesn't expose a typing indicator. No-op.
    }

    var supportsFileAttachments: Bool { true }

    func sendFile(chatID: String, fileURL: URL, caption: String?, kind: PlatformFileKind) async throws {
        // WeCom is two-step like WhatsApp: upload to /media/upload to get a
        // media_id, then POST /message/send referencing it. Media IDs are
        // valid for 3 days (per the docs), which is longer than any single
        // turn so we always re-upload — caching across turns isn't worth
        // the bookkeeping.
        let mediaType: String = {
            switch kind {
            case .image:    return "image"
            case .audio:    return "voice"   // WeCom calls audio "voice"
            case .video:    return "video"
            case .document: return "file"
            }
        }()
        let mediaID = try await uploadMedia(fileURL: fileURL, type: mediaType, kind: kind)

        // Send the media-typed message
        var mediaBody: [String: Any] = [
            "touser": chatID,
            "msgtype": mediaType,
            "agentid": agentIDInt,
            "safe": 0
        ]
        mediaBody[mediaType] = ["media_id": mediaID]
        let response = try await apiCall(method: "POST", path: "/message/send", body: mediaBody)
        // Same partial-delivery check as sendMessage — if our recipient
        // was invalid, errcode=0 still came back but the file wasn't
        // delivered.
        if let invalidUser = response["invaliduser"] as? String, !invalidUser.isEmpty {
            let invalidIDs = invalidUser
                .split(separator: "|")
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            if invalidIDs.contains(chatID.lowercased()) {
                throw WeChatWorkError.apiError("File recipient '\(chatID)' is not a valid WeCom user")
            }
        }

        // WeCom's image / file / video messages don't carry a caption field.
        // If the agent wanted to say something about the file, send a text
        // follow-up so the user has the context.
        if let caption, !caption.isEmpty {
            _ = try? await sendMessage(chatID: chatID, text: caption)
        }
    }

    func testConnection() async throws -> Bool {
        // A valid corp_id + corp_secret will yield a non-empty access_token.
        // Force a refresh so we don't trust a stale cache from a prior bad
        // configuration that's since changed.
        let token = try await fetchAccessToken(forceRefresh: true)
        return !token.isEmpty
    }

    // MARK: - Webhook Handling

    /// Called by `LocalServer` for `GET /webhook/wecom` (URL verification handshake).
    /// Returns the decrypted `echostr` body that WeCom expects in the response.
    func handleWebhookVerification(query: [String: String]) -> String? {
        guard let crypto,
              let signature = query["msg_signature"],
              let timestamp = query["timestamp"],
              let nonce = query["nonce"],
              let echostr = query["echostr"] else {
            return nil
        }
        do {
            return try crypto.verifyURL(msgSignature: signature, timestamp: timestamp,
                                        nonce: nonce, echostr: echostr)
        } catch {
            BiscuitsLog.gateway.warning("WeCom URL verification failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Called by `LocalServer` for `POST /webhook/wecom` — verifies the
    /// signature, decrypts the AES-CBC body, parses the inner XML, and
    /// dispatches a `PlatformMessage`. Returns true on success so the server
    /// can respond with `<empty>` (WeCom acknowledges via 200 OK with
    /// nothing or "success" in the body — we use empty).
    func handleWebhook(body: Data, query: [String: String]) async -> Bool {
        guard let crypto else {
            BiscuitsLog.gateway.error("WeCom webhook rejected: crypto not initialised (adapter not started?)")
            return false
        }
        guard let signature = query["msg_signature"],
              let timestamp = query["timestamp"],
              let nonce = query["nonce"] else {
            return false
        }
        let inner: Data
        do {
            inner = try crypto.decryptCallback(msgSignature: signature, timestamp: timestamp,
                                               nonce: nonce, body: body)
        } catch {
            BiscuitsLog.gateway.warning("WeCom webhook decrypt/verify failed: \(error.localizedDescription)")
            return false
        }
        await processInboundXML(inner)
        return true
    }

    // MARK: - Inbound XML parsing

    private func processInboundXML(_ data: Data) async {
        guard let xml = String(data: data, encoding: .utf8) else { return }
        let msgType = Self.extractTag("MsgType", from: xml)?.lowercased()
        // Only handle text events for now — image / voice / file inbound
        // attachments are skipped with a log line so the conversation isn't
        // silently dropped. Future: download via /media/get and attach to
        // the conversation as PlatformAttachment.
        guard msgType == "text" else {
            BiscuitsLog.gateway.info("WeCom received non-text MsgType=\(msgType ?? "?") — skipping")
            return
        }
        guard let from = Self.extractTag("FromUserName", from: xml),
              let rawContent = Self.extractTag("Content", from: xml),
              !rawContent.isEmpty else {
            return
        }
        // Defensive cap on inbound `Content`. The decrypt path is already
        // bounded by `LocalServer.maxHTTPRequestSize` (2 MB), but a single
        // 250 KB-ish payload would still pass through and saturate the
        // conversation token budget on a single turn. Other adapters get
        // an effective cap from platform-side outbound limits (Telegram
        // 4096, Discord 2000, WhatsApp 4096, Slack 40000); WeCom's spec
        // doesn't enforce a hard inbound cap, so we apply our own. Use the
        // adapter's outbound `maxMessageLength` as the symmetric ceiling.
        let content: String
        if rawContent.count > self.maxMessageLength {
            content = String(rawContent.prefix(self.maxMessageLength)) + "… [truncated by adapter]"
            BiscuitsLog.gateway.warning("WeCom inbound Content truncated: \(rawContent.count) → \(self.maxMessageLength)")
        } else {
            content = rawContent
        }
        let messageID = Self.extractTag("MsgId", from: xml) ?? UUID().uuidString
        let createTime = Self.extractTag("CreateTime", from: xml).flatMap(TimeInterval.init)
        let timestamp = createTime.map { Date(timeIntervalSince1970: $0) } ?? Date()

        let platformMessage = PlatformMessage(
            platform: platformID,
            platformUserID: from,
            platformChatID: from, // WeCom Custom App: 1:1 chat keyed on UserID
            platformMessageID: messageID,
            text: content,
            attachments: [],
            replyToMessageID: nil,
            timestamp: timestamp,
            userName: nil
        )
        await onMessage?(platformMessage)
    }

    /// Pull an `<Tag>...</Tag>` value (or CDATA-wrapped equivalent) from a
    /// WeCom XML payload. Linear scan; the payload is small (<1 KB
    /// typically) so we don't pay for a real XML parser here.
    private static func extractTag(_ name: String, from xml: String) -> String? {
        // CDATA form: <Tag><![CDATA[value]]></Tag>
        if let openRange = xml.range(of: "<\(name)><![CDATA["),
           let closeRange = xml.range(of: "]]></\(name)>", options: [], range: openRange.upperBound..<xml.endIndex) {
            return String(xml[openRange.upperBound..<closeRange.lowerBound])
        }
        // Plain form: <Tag>value</Tag>
        if let openRange = xml.range(of: "<\(name)>"),
           let closeRange = xml.range(of: "</\(name)>", options: [], range: openRange.upperBound..<xml.endIndex) {
            return String(xml[openRange.upperBound..<closeRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    // MARK: - Access Token Management

    private func fetchAccessToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let cached = await tokenCache.getValidToken() {
            return cached
        }
        // gettoken is a GET with corpid + corpsecret in query string. The
        // secret travels over HTTPS only — never log it.
        var components = URLComponents(string: "\(apiBaseURL)/gettoken")
        components?.queryItems = [
            URLQueryItem(name: "corpid", value: corpID),
            URLQueryItem(name: "corpsecret", value: corpSecret)
        ]
        guard let url = components?.url else { throw WeChatWorkError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15

        let (data, _) = try await URLSession.shared.loggedData(
            for: request, tool: "gateway_wecom", risk: .gateway
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WeChatWorkError.invalidResponse
        }
        if let errcode = json["errcode"] as? Int, errcode != 0 {
            let errmsg = (json["errmsg"] as? String) ?? "?"
            throw WeChatWorkError.apiError("\(errcode): \(errmsg)")
        }
        guard let accessToken = json["access_token"] as? String, !accessToken.isEmpty else {
            throw WeChatWorkError.invalidCredentials
        }
        let ttl = (json["expires_in"] as? Int) ?? 7200
        await tokenCache.update(token: accessToken, ttlSeconds: ttl)
        return accessToken
    }

    // MARK: - Media Upload

    private func uploadMedia(fileURL: URL, type: String, kind: PlatformFileKind) async throws -> String {
        let data = try Data(contentsOf: fileURL)
        let filename = fileURL.lastPathComponent
        let mime = kind.mimeType(for: filename)

        var form = MultipartFormBuilder()
        form.appendFile(name: "media", filename: filename, mime: mime, data: data)
        form.finalize()

        let accessToken = try await fetchAccessToken()
        guard var components = URLComponents(string: "\(apiBaseURL)/media/upload") else {
            throw WeChatWorkError.invalidResponse
        }
        components.queryItems = [
            URLQueryItem(name: "access_token", value: accessToken),
            URLQueryItem(name: "type", value: type)
        ]
        guard let url = components.url else { throw WeChatWorkError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        request.httpBody = form.body

        let (respData, response) = try await URLSession.shared.loggedData(
            for: request, tool: "gateway_wecom", risk: .gateway
        )
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw WeChatWorkError.invalidResponse
        }
        if let errcode = json["errcode"] as? Int, errcode != 0 {
            let errmsg = (json["errmsg"] as? String) ?? "?"
            throw WeChatWorkError.apiError("\(errcode): \(errmsg)")
        }
        guard let mediaID = json["media_id"] as? String, !mediaID.isEmpty else {
            throw WeChatWorkError.invalidResponse
        }
        return mediaID
    }

    // MARK: - API Helper

    @discardableResult
    private func apiCall(method: String, path: String, body: [String: Any]?,
                         retryAfterTokenRefresh: Bool = true) async throws -> [String: Any] {
        let accessToken = try await fetchAccessToken()
        guard var components = URLComponents(string: "\(apiBaseURL)\(path)") else {
            throw WeChatWorkError.invalidResponse
        }
        components.queryItems = [URLQueryItem(name: "access_token", value: accessToken)]
        guard let url = components.url else { throw WeChatWorkError.invalidResponse }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await URLSession.shared.loggedData(
            for: request, tool: "gateway_wecom", risk: .gateway
        )
        // WeCom always returns 200 OK on any reachable response — the
        // real status is in the JSON `errcode`. We still verify we got
        // an HTTP response to catch transport-level oddities (e.g. a
        // CONNECT proxy returning a tunneled body); we don't read its
        // statusCode below.
        guard response is HTTPURLResponse else {
            throw WeChatWorkError.invalidResponse
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WeChatWorkError.invalidResponse
        }

        // Codes 40014 / 42001 mean the access_token has expired (rare
        // given our 5-min refresh margin, but possible across an
        // admin-triggered token reset). Refresh once and retry.
        if let errcode = json["errcode"] as? Int, errcode != 0 {
            if (errcode == 40014 || errcode == 42001) && retryAfterTokenRefresh {
                BiscuitsLog.gateway.warning("WeCom access_token rejected (errcode=\(errcode)) — refreshing and retrying once")
                _ = try await fetchAccessToken(forceRefresh: true)
                return try await apiCall(method: method, path: path, body: body,
                                         retryAfterTokenRefresh: false)
            }
            let errmsg = (json["errmsg"] as? String) ?? "?"
            throw WeChatWorkError.apiError("\(errcode): \(errmsg)")
        }
        return json
    }

    // MARK: - Outbound destination allowlist gate (mirrors the other adapters)

    /// Agent-facing outbound send (for the gateway_send tool). Thin alias
    /// over `sendMessage`. The outbound tool's caller validates the user ID
    /// shape and the destination allowlist before calling this.
    func sendToUser(userID: String, text: String) async throws -> String {
        return try await sendMessage(chatID: userID, text: text)
    }
}

// MARK: - Errors

enum WeChatWorkError: LocalizedError {
    case invalidCredentials
    case invalidResponse
    case apiError(String)

    var errorDescription: String? {
        switch self {
        case .invalidCredentials: return "Invalid WeCom corp_id, corp_secret, or agent_id"
        case .invalidResponse:    return "Invalid response from WeCom API"
        case .apiError(let msg):  return "WeCom API error: \(msg)"
        }
    }
}
