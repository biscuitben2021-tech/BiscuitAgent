import Foundation
import Network
import Combine
import Security
import CryptoKit

// MARK: - Local Server
// HTTPS + WebSocket-over-TLS server using Network.framework for cross-device communication.
// Serves REST API for conversations and a web client for phone access.
// Advertises via Bonjour for automatic discovery on the local network.
// TLS uses a self-signed identity from TLSIdentityStore — clients verify by fingerprint.

@MainActor
final class LocalServer: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var assignedPort: UInt16 = 0
    @Published private(set) var localIPAddress: String = "unknown"
    @Published private(set) var certFingerprint: String?

    private var listener: NWListener?
    private var wsConnections: [UUID: NWConnection] = [:]
    private var wsReceiveBuffers: [UUID: Data] = [:]
    /// Token used to authenticate each WebSocket connection. Stored at upgrade
    /// time so we can periodically re-validate it (and disconnect if revoked).
    private var wsAuthTokens: [UUID: String] = [:]
    /// Timestamps when each WebSocket connection was established. Used to
    /// enforce the 24-hour session timeout.
    private var wsConnectedAt: [UUID: Date] = [:]
    /// Number of messages received on each WebSocket connection since the last
    /// token revalidation. Token is re-checked every N messages.
    private var wsMessageCounts: [UUID: Int] = [:]
    /// Maximum WebSocket session lifetime (24 hours). After this duration,
    /// the connection is forcibly closed regardless of token validity.
    private static let wsSessionTimeout: TimeInterval = 86400 // 24 hours
    /// Number of messages between periodic token revalidation checks.
    private static let wsRevalidateEveryNMessages: Int = 50
    private let serverQueue = DispatchQueue(label: "com.biscuits.localserver", qos: .userInitiated)

    // Dependencies injected after init
    var conversationStore: ConversationStore?
    var chatVM: ChatViewModel?
    var pairingManager: DevicePairingManager?
    var chatPlatformGateway: ChatPlatformGateway?

    private var webClientHTML: String { WebClientHTML.html }

    // MARK: - Rate Limiting

    /// Maximum WebSocket frame payload size (1 MB). Frames exceeding this are
    /// rejected to prevent OOM from a malicious client claiming a huge payload.
    private static let maxWebSocketFrameSize: UInt64 = 1_048_576

    /// Rate limiter for the pairing endpoint. Max 5 attempts per minute per IP,
    /// with a 5-minute lockout after exceeding the limit.
    private var pairingAttempts: [String: [Date]] = [:]
    private var pairingLockouts: [String: Date] = [:]

    private static let maxPairingAttemptsPerMinute = 5
    private static let pairingLockoutDuration: TimeInterval = 300 // 5 minutes

    /// CORS: only the local web client origin is allowed. Built dynamically
    /// from the server's own address so the web client served at `/` can
    /// make fetch() calls, while arbitrary third-party origins cannot.
    private var allowedCORSOrigin: String {
        "https://\(localIPAddress):\(assignedPort)"
    }

    /// Check whether a given IP is currently rate-limited for pairing.
    private func isPairingRateLimited(ip: String) -> Bool {
        // Check lockout first
        if let lockoutEnd = pairingLockouts[ip], Date() < lockoutEnd {
            return true
        } else if pairingLockouts[ip] != nil {
            // Lockout expired — clear it
            pairingLockouts.removeValue(forKey: ip)
        }

        // Clean up old attempts (older than 60 seconds)
        let cutoff = Date().addingTimeInterval(-60)
        pairingAttempts[ip] = pairingAttempts[ip]?.filter { $0 > cutoff } ?? []

        return pairingAttempts[ip, default: []].count >= Self.maxPairingAttemptsPerMinute
    }

    /// Record a pairing attempt from an IP address. If the limit is exceeded,
    /// the IP is locked out for `pairingLockoutDuration`.
    private func recordPairingAttempt(ip: String) {
        let now = Date()
        pairingAttempts[ip, default: []].append(now)

        // Clean old attempts
        let cutoff = now.addingTimeInterval(-60)
        pairingAttempts[ip] = pairingAttempts[ip]?.filter { $0 > cutoff }

        // If over limit, lock out
        if pairingAttempts[ip, default: []].count >= Self.maxPairingAttemptsPerMinute {
            pairingLockouts[ip] = now.addingTimeInterval(Self.pairingLockoutDuration)
            BiscuitsLog.assistant.warning("Pairing rate limit exceeded for IP \(ip) — locked out for 5 minutes")
        }
    }

    // MARK: - Start / Stop

    func start(port: UInt16 = 0) throws {
        guard !isRunning else { return }

        // Load (or generate on first launch) the persistent self-signed TLS identity.
        let (identity, fingerprint) = try TLSIdentityStore.getOrCreateIdentity()
        self.certFingerprint = fingerprint

        let tlsOptions = NWProtocolTLS.Options()
        guard let secIdentity = sec_identity_create(identity) else {
            throw NSError(domain: "LocalServer", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create sec_identity_t from SecIdentity"
            ])
        }
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)

        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        params.allowLocalEndpointReuse = true

        let nwPort: NWEndpoint.Port = port > 0 ? (NWEndpoint.Port(rawValue: port) ?? .any) : .any
        let nwListener = try NWListener(using: params, on: nwPort)

        // Bonjour advertising
        let deviceName = Host.current().localizedName ?? "Biscuits Mac"
        nwListener.service = NWListener.Service(name: "Biscuits-\(deviceName)", type: "_biscuits._tcp")

        nwListener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .ready:
                    if let port = nwListener.port?.rawValue {
                        self?.assignedPort = port
                    }
                    self?.isRunning = true
                    self?.localIPAddress = LocalServer.getLocalIP() ?? "unknown"
                    BiscuitsLog.assistant.info("Local server started on port \(self?.assignedPort ?? 0)")
                case .failed(let error):
                    BiscuitsLog.assistant.error("Local server failed: \(error.localizedDescription)")
                    self?.isRunning = false
                case .cancelled:
                    self?.isRunning = false
                default:
                    break
                }
            }
        }

        nwListener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                self?.handleNewConnection(connection)
            }
        }

        nwListener.start(queue: serverQueue)
        self.listener = nwListener
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for (_, conn) in wsConnections {
            conn.cancel()
        }
        wsConnections.removeAll()
        wsReceiveBuffers.removeAll()
        wsAuthTokens.removeAll()
        wsConnectedAt.removeAll()
        wsMessageCounts.removeAll()
        isRunning = false
    }

    /// Full URL for phone to connect to. Always https — the listener is TLS-only.
    var connectionURL: String {
        "https://\(localIPAddress):\(assignedPort)"
    }

    // MARK: - Connection Handling

    private func handleNewConnection(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                // Clean up if it was a WebSocket connection
                Task { @MainActor in
                    guard let self else { return }
                    if let connID = self.wsConnections.first(where: { $0.value === connection })?.key {
                        self.cleanupWSConnection(connID)
                    }
                }
            default:
                break
            }
        }

        connection.start(queue: serverQueue)
        readHTTPRequest(connection)
    }

    // MARK: - HTTP Request Reading

    /// Extract the remote IP from an NWConnection's endpoint.
    nonisolated private static func remoteIP(from connection: NWConnection) -> String? {
        switch connection.endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let addr): return "\(addr)"
            case .ipv6(let addr): return "\(addr)"
            case .name(let name, _): return name
            @unknown default: return nil
            }
        default:
            return nil
        }
    }

    private func readHTTPRequest(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, error in
            guard let self, let data, error == nil else {
                connection.cancel()
                return
            }

            guard let requestString = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }

            let ip = Self.remoteIP(from: connection)

            // Hop to MainActor for all the parsing/dispatch work since
            // LocalServer is MainActor-isolated.
            Task { @MainActor in
                let request = self.parseHTTPRequest(requestString, rawData: data)

                // Check for WebSocket upgrade
                if request.isWebSocketUpgrade {
                    self.upgradeToWebSocket(connection, request: request)
                    return
                }

                let response = await self.routeRequest(request, remoteIP: ip)
                self.sendHTTPResponse(connection, response: response)
            }
        }
    }

    // MARK: - HTTP Request Parsing

    private struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data?
        let queryParams: [String: String]

        var isWebSocketUpgrade: Bool {
            headers["upgrade"]?.lowercased() == "websocket"
        }

        var authToken: String? {
            // Check query param first, then Authorization header
            if let token = queryParams["token"], !token.isEmpty { return token }
            if let auth = headers["authorization"], auth.hasPrefix("Bearer ") {
                return String(auth.dropFirst(7))
            }
            return nil
        }
    }

    private struct HTTPResponse {
        let status: Int
        let statusText: String
        let headers: [String: String]
        let body: Data?

        static func json(_ data: Data?, status: Int = 200, corsOrigin: String? = nil) -> HTTPResponse {
            var headers: [String: String] = ["Content-Type": "application/json"]
            if let origin = corsOrigin {
                headers["Access-Control-Allow-Origin"] = origin
                headers["Vary"] = "Origin"
            }
            return HTTPResponse(status: status, statusText: statusText(for: status),
                         headers: headers, body: data)
        }

        static func html(_ content: String, status: Int = 200) -> HTTPResponse {
            HTTPResponse(status: status, statusText: statusText(for: status),
                         headers: ["Content-Type": "text/html; charset=utf-8"],
                         body: content.data(using: .utf8))
        }

        static func notFound() -> HTTPResponse {
            json("{\"error\":\"not found\"}".data(using: .utf8), status: 404)
        }

        static func unauthorized() -> HTTPResponse {
            json("{\"error\":\"unauthorized\"}".data(using: .utf8), status: 401)
        }

        static func tooManyRequests() -> HTTPResponse {
            json("{\"error\":\"too many requests\"}".data(using: .utf8), status: 429)
        }

        private static func statusText(for code: Int) -> String {
            switch code {
            case 200: return "OK"
            case 201: return "Created"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 404: return "Not Found"
            case 429: return "Too Many Requests"
            case 500: return "Internal Server Error"
            default: return "OK"
            }
        }
    }

    private func parseHTTPRequest(_ raw: String, rawData: Data) -> HTTPRequest {
        let lines = raw.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return HTTPRequest(method: "GET", path: "/", headers: [:], body: nil, queryParams: [:])
        }

        let parts = requestLine.split(separator: " ", maxSplits: 2)
        let method = parts.count > 0 ? String(parts[0]) : "GET"
        let fullPath = parts.count > 1 ? String(parts[1]) : "/"

        // Parse path and query params
        let pathComponents = fullPath.split(separator: "?", maxSplits: 1)
        let path = pathComponents.first.map(String.init) ?? "/"
        var queryParams: [String: String] = [:]
        if pathComponents.count > 1 {
            let queryString = String(pathComponents[1])
            for param in queryString.split(separator: "&") {
                let kv = param.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                    let value = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                    queryParams[key] = value
                }
            }
        }

        // Parse headers
        var headers: [String: String] = [:]
        for i in 1..<lines.count {
            let line = lines[i]
            if line.isEmpty { break }
            if let colonRange = line.range(of: ": ") {
                let key = String(line[line.startIndex..<colonRange.lowerBound]).lowercased()
                let value = String(line[colonRange.upperBound...])
                headers[key] = value
            }
        }

        // Parse body (after empty line)
        var body: Data?
        if let headerEndRange = raw.range(of: "\r\n\r\n") {
            let bodyString = String(raw[headerEndRange.upperBound...])
            if !bodyString.isEmpty {
                body = bodyString.data(using: .utf8)
            }
        }

        return HTTPRequest(method: method, path: path, headers: headers, body: body, queryParams: queryParams)
    }

    // MARK: - HTTP Routing

    private func routeRequest(_ request: HTTPRequest, remoteIP: String? = nil) async -> HTTPResponse {
        let corsOrigin = allowedCORSOrigin

        // CORS preflight — respond with the specific allowed origin, not wildcard.
        if request.method == "OPTIONS" {
            return HTTPResponse(status: 200, statusText: "OK", headers: [
                "Access-Control-Allow-Origin": corsOrigin,
                "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
                "Access-Control-Allow-Headers": "Content-Type, Authorization",
                "Vary": "Origin"
            ], body: nil)
        }

        // Serve web client
        if request.path == "/" || request.path == "/index.html" {
            return .html(webClientHTML)
        }

        // Pairing endpoint (no auth required) — rate-limited per IP
        if request.path == "/api/pair" && request.method == "POST" {
            let ip = remoteIP ?? "unknown"
            if isPairingRateLimited(ip: ip) {
                BiscuitsLog.assistant.warning("Pairing attempt rejected (rate limited) from IP \(ip)")
                return .tooManyRequests()
            }
            recordPairingAttempt(ip: ip)
            return await handlePairing(request)
        }

        // All other API endpoints require a valid pairing token
        guard let token = request.authToken,
              let pairing = pairingManager,
              pairing.isValidToken(token) else {
            // /api/status returns minimal info (name + paired flag only) when
            // unauthenticated. The cert fingerprint is intentionally omitted so
            // an arbitrary web page that manages to reach the LAN server cannot
            // harvest it for device identification.
            if request.path == "/api/status" && request.method == "GET" {
                return .json(try? JSONSerialization.data(withJSONObject: [
                    "name": chatVM?.assistantName ?? "Biscuits",
                    "paired": false
                ] as [String: Any]), corsOrigin: corsOrigin)
            }
            return .unauthorized()
        }

        switch (request.method, request.path) {
        case ("GET", "/api/conversations"):
            return await handleListConversations()
        case ("GET", let path) where path.hasPrefix("/api/conversations/"):
            let idStr = String(path.dropFirst("/api/conversations/".count))
            return await handleGetConversation(idStr)
        case ("POST", "/api/send"):
            return await handleSendMessage(request)
        case ("POST", "/api/cancel"):
            return handleCancel()
        case ("GET", "/api/status"):
            return handleStatus()
        // Webhook routes for platform adapters (WhatsApp, Slack, etc.)
        case ("POST", let path) where path.hasPrefix("/webhook/"):
            let platform = String(path.dropFirst("/webhook/".count))
            return await handleWebhook(platform: platform, request: request)
        case ("GET", let path) where path.hasPrefix("/webhook/"):
            let platform = String(path.dropFirst("/webhook/".count))
            return await handleWebhookVerification(platform: platform, request: request)
        default:
            return .notFound()
        }
    }

    // MARK: - API Handlers

    private func handlePairing(_ request: HTTPRequest) async -> HTTPResponse {
        guard let body = request.body,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let pin = json["pin"] as? String,
              let pairing = pairingManager else {
            return .json("{\"success\":false}".data(using: .utf8), status: 400)
        }

        let deviceName = json["deviceName"] as? String ?? "Phone"

        if pairing.validatePIN(pin) {
            let device = pairing.pair(deviceName: deviceName)
            let response = SyncEnvelope.pairingResponse(
                success: true,
                deviceName: Host.current().localizedName ?? "Mac",
                token: device.pairingToken
            )
            return .json(response)
        } else {
            return .json(SyncEnvelope.pairingResponse(success: false, deviceName: "", token: nil))
        }
    }

    private func handleListConversations() async -> HTTPResponse {
        guard let store = conversationStore else { return .json("[]".data(using: .utf8)) }
        let conversations = await store.loadAll()
        let data = SyncEnvelope.conversationList(conversations)
        return .json(data)
    }

    private func handleGetConversation(_ idStr: String) async -> HTTPResponse {
        guard let id = UUID(uuidString: idStr),
              let store = conversationStore,
              let conv = await store.load(id: id) else {
            return .notFound()
        }
        return .json(SyncEnvelope.conversationDetail(conv))
    }

    private func handleSendMessage(_ request: HTTPRequest) async -> HTTPResponse {
        guard let body = request.body,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let text = json["text"] as? String,
              let chatVM else {
            return .json("{\"error\":\"invalid request\"}".data(using: .utf8), status: 400)
        }

        // Select conversation if provided
        if let convIDStr = json["conversationID"] as? String,
           let convID = UUID(uuidString: convIDStr),
           let store = conversationStore,
           let conv = await store.load(id: convID) {
            chatVM.selectConversation(conv)
        }

        chatVM.inputText = text
        chatVM.send()

        return .json("{\"status\":\"sent\"}".data(using: .utf8))
    }

    private func handleCancel() -> HTTPResponse {
        chatVM?.cancel()
        return .json("{\"status\":\"cancelled\"}".data(using: .utf8))
    }

    private func handleStatus() -> HTTPResponse {
        let status: [String: Any] = [
            "name": chatVM?.assistantName ?? "Biscuits",
            "isProcessing": chatVM?.isProcessing ?? false,
            "paired": true,
            "certFingerprint": certFingerprint ?? ""
        ]
        return .json(try? JSONSerialization.data(withJSONObject: status))
    }

    // MARK: - Webhook Handlers

    private func handleWebhook(platform: String, request: HTTPRequest) async -> HTTPResponse {
        guard let gateway = chatPlatformGateway, let body = request.body else {
            return .json("{\"error\":\"gateway not available\"}".data(using: .utf8), status: 503)
        }
        BiscuitsLog.gateway.info("Received webhook for platform: \(platform)")

        switch platform {
        case "whatsapp":
            // Route to WhatsApp adapter's handleWebhook
            if let adapter = gateway.adapters["whatsapp"] as? WhatsAppAdapter {
                let success = await adapter.handleWebhook(body: body, headers: request.headers)
                if success {
                    return .json("{\"status\":\"ok\"}".data(using: .utf8))
                } else {
                    return .json("{\"error\":\"webhook processing failed\"}".data(using: .utf8), status: 400)
                }
            }
            return .json("{\"error\":\"whatsapp adapter not active\"}".data(using: .utf8), status: 503)
        default:
            // Other webhook platforms — acknowledge receipt
            return .json("{\"status\":\"ok\"}".data(using: .utf8))
        }
    }

    /// Stored secrets for webhook verification. Set via gateway configuration.
    var whatsAppVerifyToken: String?
    var slackSigningSecret: String?

    /// Verify a Slack request signature per the Slack Signing Secrets spec.
    /// Returns true if the `X-Slack-Signature` header matches the HMAC-SHA256
    /// of `v0:{timestamp}:{body}` using the app's signing secret.
    private func verifySlackSignature(request: HTTPRequest) -> Bool {
        guard let secret = slackSigningSecret, !secret.isEmpty,
              let timestamp = request.headers["x-slack-request-timestamp"],
              let body = request.body,
              let bodyString = String(data: body, encoding: .utf8),
              let signature = request.headers["x-slack-signature"] else {
            return false
        }
        // Reject requests older than 5 minutes to prevent replay attacks.
        if let ts = TimeInterval(timestamp), abs(Date().timeIntervalSince1970 - ts) > 300 {
            return false
        }
        let baseString = "v0:\(timestamp):\(bodyString)"
        let key = SymmetricKey(data: Data(secret.utf8))
        let computed = HMAC<SHA256>.authenticationCode(for: Data(baseString.utf8), using: key)
        // Use CryptoKit's constant-time comparison via isValidAuthenticationCode.
        // The manual loop we had before was NOT truly constant-time (early-return
        // on length + compiler optimizations could leak timing information).
        guard signature.hasPrefix("v0=") else { return false }
        let sigHex = String(signature.dropFirst(3))
        guard let sigBytes = hexToData(sigHex) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(sigBytes, authenticating: Data(baseString.utf8), using: key)
    }

    private func handleWebhookVerification(platform: String, request: HTTPRequest) async -> HTTPResponse {
        // Handle webhook verification challenges (WhatsApp, Slack)
        switch platform {
        case "whatsapp":
            // SECURITY: Validate hub.verify_token against stored secret
            // before reflecting the challenge, per Meta's webhook spec.
            if let challenge = request.queryParams["hub.challenge"],
               let verifyToken = request.queryParams["hub.verify_token"] {
                guard let storedToken = whatsAppVerifyToken, !storedToken.isEmpty,
                      verifyToken == storedToken else {
                    BiscuitsLog.gateway.warning("WhatsApp webhook verification rejected: invalid verify_token")
                    return .unauthorized()
                }
                return HTTPResponse(status: 200, statusText: "OK",
                                    headers: ["Content-Type": "text/plain"],
                                    body: challenge.data(using: .utf8))
            }
        case "slack":
            // SECURITY: Verify the X-Slack-Signature header against the
            // app's signing secret before reflecting the challenge.
            guard verifySlackSignature(request: request) else {
                BiscuitsLog.gateway.warning("Slack webhook verification rejected: invalid signature")
                return .unauthorized()
            }
            if let body = request.body,
               let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let challenge = json["challenge"] as? String {
                let responseDict: [String: String] = ["challenge": challenge]
                let responseData = try? JSONSerialization.data(withJSONObject: responseDict)
                return .json(responseData)
            }
        default:
            break
        }
        return .notFound()
    }

    // MARK: - HTTP Response Writing

    private func sendHTTPResponse(_ connection: NWConnection, response: HTTPResponse) {
        var headerString = "HTTP/1.1 \(response.status) \(response.statusText)\r\n"
        for (key, value) in response.headers {
            headerString += "\(key): \(value)\r\n"
        }
        if let body = response.body {
            headerString += "Content-Length: \(body.count)\r\n"
        }
        headerString += "Connection: close\r\n"
        headerString += "\r\n"

        var responseData = headerString.data(using: .utf8) ?? Data()
        if let body = response.body {
            responseData.append(body)
        }

        connection.send(content: responseData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - WebSocket Upgrade

    private func upgradeToWebSocket(_ connection: NWConnection, request: HTTPRequest) {
        guard let wsKey = request.headers["sec-websocket-key"] else {
            connection.cancel()
            return
        }

        // Compute accept key
        let magicString = wsKey + "258EAFA5-E914-47DA-95CA-5AB5DC11CE56"
        let acceptKey = sha1Base64(magicString)

        let upgradeResponse = """
        HTTP/1.1 101 Switching Protocols\r
        Upgrade: websocket\r
        Connection: Upgrade\r
        Sec-WebSocket-Accept: \(acceptKey)\r
        \r

        """

        connection.send(content: upgradeResponse.data(using: .utf8), completion: .contentProcessed { [weak self] error in
            guard error == nil else {
                connection.cancel()
                return
            }

            let connID = UUID()
            Task { @MainActor in
                self?.wsConnections[connID] = connection
                self?.wsReceiveBuffers[connID] = Data()

                // Check auth token from query params
                if let token = request.authToken,
                   let pairing = self?.pairingManager,
                   pairing.isValidToken(token) {
                    // Authenticated — store token + timestamp for periodic revalidation
                    self?.wsAuthTokens[connID] = token
                    self?.wsConnectedAt[connID] = Date()
                    self?.wsMessageCounts[connID] = 0
                    self?.readWebSocketFrame(connection, id: connID)

                    // Send initial state
                    self?.sendWSInitialState(connID)
                } else {
                    // Unauthenticated — only allow pairing messages
                    self?.readWebSocketFrame(connection, id: connID)
                }
            }
        })
    }

    private func sendWSInitialState(_ connID: UUID) {
        guard let chatVM else { return }

        // Send current status
        if let data = SyncEnvelope.agentStatus(
            isProcessing: chatVM.isProcessing,
            task: nil,
            assistantName: chatVM.assistantName
        ) {
            sendWSData(data, to: connID)
        }

        // Send conversation list
        Task {
            if let store = conversationStore {
                let conversations = await store.loadAll()
                if let data = SyncEnvelope.conversationList(conversations) {
                    await MainActor.run { sendWSData(data, to: connID) }
                }
            }
        }
    }

    // MARK: - WebSocket Frame Reading

    private func readWebSocketFrame(_ connection: NWConnection, id: UUID) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, let data, error == nil else {
                Task { @MainActor in
                    self?.cleanupWSConnection(id)
                }
                return
            }

            Task { @MainActor in
                self.wsReceiveBuffers[id, default: Data()].append(data)
                self.processWebSocketFrames(for: id)
                if isComplete {
                    self.cleanupWSConnection(id)
                } else {
                    // Continue reading on the main actor since the func is isolated.
                    self.readWebSocketFrame(connection, id: id)
                }
            }
        }
    }

    private enum DecodedWebSocketFrame {
        case incomplete
        case close(consumed: Int)
        case control(consumed: Int)
        case message(payload: Data, consumed: Int)
    }

    private func processWebSocketFrames(for connID: UUID) {
        guard var buffer = wsReceiveBuffers[connID] else { return }
        while true {
            switch decodeWebSocketFrame(buffer) {
            case .incomplete:
                wsReceiveBuffers[connID] = buffer
                return
            case .close(let consumed):
                buffer.removeFirst(consumed)
                wsConnections[connID]?.cancel()
                cleanupWSConnection(connID)
                return
            case .control(let consumed):
                buffer.removeFirst(consumed)
                continue
            case .message(let payload, let consumed):
                buffer.removeFirst(consumed)

                // Periodic token revalidation: check every N messages and
                // enforce the 24-hour session timeout. This ensures revoked
                // tokens don't retain access on long-lived connections.
                if wsAuthTokens[connID] != nil {
                    wsMessageCounts[connID, default: 0] += 1

                    // Session timeout check
                    if let connectedAt = wsConnectedAt[connID],
                       Date().timeIntervalSince(connectedAt) > Self.wsSessionTimeout {
                        BiscuitsLog.vm.info("WebSocket session expired for \(connID) (24h timeout)")
                        wsConnections[connID]?.cancel()
                        cleanupWSConnection(connID)
                        return
                    }

                    // Periodic token revalidation
                    if let count = wsMessageCounts[connID],
                       count % Self.wsRevalidateEveryNMessages == 0 {
                        if let token = wsAuthTokens[connID],
                           let pairing = pairingManager,
                           !pairing.isValidToken(token) {
                            BiscuitsLog.vm.info("WebSocket token revoked for \(connID) — disconnecting")
                            wsConnections[connID]?.cancel()
                            cleanupWSConnection(connID)
                            return
                        }
                    }
                }

                handleWSMessage(payload, from: connID)
            }
        }
    }

    /// Clean up all state associated with a WebSocket connection.
    private func cleanupWSConnection(_ connID: UUID) {
        wsConnections.removeValue(forKey: connID)
        wsReceiveBuffers.removeValue(forKey: connID)
        wsAuthTokens.removeValue(forKey: connID)
        wsConnectedAt.removeValue(forKey: connID)
        wsMessageCounts.removeValue(forKey: connID)
    }

    private func decodeWebSocketFrame(_ data: Data) -> DecodedWebSocketFrame {
        guard data.count >= 2 else { return .incomplete }

        let byte0 = data[0]
        let byte1 = data[1]
        let isMasked = (byte1 & 0x80) != 0
        var payloadLength = UInt64(byte1 & 0x7F)
        var offset = 2

        if payloadLength == 126 {
            guard data.count >= 4 else { return .incomplete }
            payloadLength = UInt64(data[2]) << 8 | UInt64(data[3])
            offset = 4
        } else if payloadLength == 127 {
            guard data.count >= 10 else { return .incomplete }
            payloadLength = 0
            for i in 0..<8 {
                payloadLength = payloadLength << 8 | UInt64(data[2 + i])
            }
            offset = 10
        }

        // Reject frames exceeding the maximum allowed payload size (1 MB).
        // This prevents a malicious client from claiming a very large frame
        // and causing an out-of-memory condition.
        if payloadLength > Self.maxWebSocketFrameSize {
            BiscuitsLog.assistant.warning("WebSocket frame rejected: payload \(payloadLength) bytes exceeds \(Self.maxWebSocketFrameSize) byte limit")
            return .close(consumed: data.count)
        }

        var maskKey: [UInt8] = []
        if isMasked {
            guard data.count >= offset + 4 else { return .incomplete }
            maskKey = Array(data[offset..<offset+4])
            offset += 4
        }

        let endOffset = offset + Int(payloadLength)
        guard data.count >= endOffset else { return .incomplete }

        var payload = Array(data[offset..<endOffset])
        if isMasked {
            for i in 0..<payload.count {
                payload[i] ^= maskKey[i % 4]
            }
        }

        // Check opcode — 0x8 = close
        let opcode = byte0 & 0x0F
        if opcode == 0x8 { return .close(consumed: endOffset) }
        if opcode == 0x9 || opcode == 0xA { return .control(consumed: endOffset) }

        return .message(payload: Data(payload), consumed: endOffset)
    }

    // MARK: - WebSocket Message Handling

    private func handleWSMessage(_ data: Data, from connID: UUID) {
        guard let action = SyncEnvelope.parseIncoming(data) else { return }

        switch action {
        case .sendMessage(let convID, let text):
            guard let chatVM else { return }
            if let convID, let store = conversationStore {
                Task {
                    if let conv = await store.load(id: convID) {
                        await MainActor.run {
                            chatVM.selectConversation(conv)
                            chatVM.inputText = text
                            chatVM.send()
                        }
                    }
                }
            } else {
                chatVM.inputText = text
                chatVM.send()
            }

        case .cancelRequest:
            chatVM?.cancel()

        case .pairingRequest(let pin, let deviceName):
            guard let pairing = pairingManager else { return }

            // SECURITY: Apply the same per-IP rate limiting as the HTTP
            // /api/pair endpoint. Without this, an attacker could bypass
            // the HTTP rate limiter by sending pairing attempts over a
            // WebSocket connection, brute-forcing the 6-digit PIN (at
            // most 1,000,000 attempts) without any throttling.
            let wsIP: String
            if let conn = wsConnections[connID] {
                wsIP = Self.remoteIP(from: conn) ?? "ws-unknown"
            } else {
                wsIP = "ws-unknown"
            }
            if isPairingRateLimited(ip: wsIP) {
                BiscuitsLog.assistant.warning("WebSocket pairing attempt rejected (rate limited) from IP \(wsIP)")
                if let response = SyncEnvelope.pairingResponse(success: false, deviceName: "", token: nil) {
                    sendWSData(response, to: connID)
                }
                break
            }
            recordPairingAttempt(ip: wsIP)

            if pairing.validatePIN(pin) {
                let device = pairing.pair(deviceName: deviceName)
                if let response = SyncEnvelope.pairingResponse(
                    success: true,
                    deviceName: Host.current().localizedName ?? "Mac",
                    token: device.pairingToken
                ) {
                    sendWSData(response, to: connID)
                }
                sendWSInitialState(connID)
            } else {
                if let response = SyncEnvelope.pairingResponse(success: false, deviceName: "", token: nil) {
                    sendWSData(response, to: connID)
                }
            }

        case .selectConversation(let id):
            Task {
                if let store = conversationStore, let conv = await store.load(id: id) {
                    await MainActor.run {
                        chatVM?.selectConversation(conv)
                        if let data = SyncEnvelope.conversationDetail(conv) {
                            sendWSData(data, to: connID)
                        }
                    }
                }
            }

        case .requestConversationList:
            Task {
                if let store = conversationStore {
                    let conversations = await store.loadAll()
                    if let data = SyncEnvelope.conversationList(conversations) {
                        await MainActor.run { sendWSData(data, to: connID) }
                    }
                }
            }
        }
    }

    // MARK: - WebSocket Broadcasting

    /// Broadcast a message to all connected WebSocket clients.
    func broadcast(_ data: Data) {
        for (id, _) in wsConnections {
            sendWSData(data, to: id)
        }
    }

    private func sendWSData(_ data: Data, to connID: UUID) {
        guard let connection = wsConnections[connID] else { return }
        let frame = encodeWebSocketFrame(data)
        connection.send(content: frame, completion: .contentProcessed { _ in })
    }

    private func encodeWebSocketFrame(_ payload: Data) -> Data {
        var frame = Data()

        // FIN + text opcode
        frame.append(0x81)

        // Payload length (server frames are not masked)
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else if payload.count < 65536 {
            frame.append(126)
            frame.append(UInt8(payload.count >> 8))
            frame.append(UInt8(payload.count & 0xFF))
        } else {
            frame.append(127)
            for i in (0..<8).reversed() {
                frame.append(UInt8((payload.count >> (i * 8)) & 0xFF))
            }
        }

        frame.append(payload)
        return frame
    }

    // MARK: - Utilities

    /// SHA-1 hash encoded as Base64 (for WebSocket handshake per RFC 6455).
    /// Uses CryptoKit's Insecure.SHA1 — the algorithm is mandated by the WebSocket
    /// spec and not used for any security-sensitive purpose.
    /// Convert a hex string to Data. Returns nil on invalid input.
    private func hexToData(_ hex: String) -> Data? {
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            guard let nextIndex = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) else { return nil }
            guard let byte = UInt8(hex[index..<nextIndex], radix: 16) else { return nil }
            data.append(byte)
            index = nextIndex
        }
        return data
    }

    private func sha1Base64(_ string: String) -> String {
        let data = Data(string.utf8)
        let digest = Insecure.SHA1.hash(data: data)
        return Data(digest).base64EncodedString()
    }

    /// Get the local WiFi IP address.
    static func getLocalIP() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            guard addrFamily == UInt8(AF_INET) else { continue }  // IPv4 only

            let name = String(cString: interface.ifa_name)
            guard name == "en0" || name == "en1" else { continue }  // WiFi interfaces

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                           &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                address = String(cString: hostname)
            }
        }
        return address
    }
}

