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
    /// Hard cap on distinct IPs tracked. An attacker spraying from varied
    /// source IPs on a noisy LAN could otherwise grow these dicts without
    /// bound over a long-running daemon. (Third-pass bug hunt R4.)
    private static let maxPairingTrackingEntries = 1024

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

        // Age out empty buckets so the dict doesn't leak one entry per probed IP.
        if pairingAttempts[ip]?.isEmpty == true {
            pairingAttempts.removeValue(forKey: ip)
        }

        // If over limit, lock out
        if pairingAttempts[ip, default: []].count >= Self.maxPairingAttemptsPerMinute {
            pairingLockouts[ip] = now.addingTimeInterval(Self.pairingLockoutDuration)
            BiscuitsLog.assistant.warning("Pairing rate limit exceeded for IP \(ip) — locked out for 5 minutes")
        }

        // Drop expired lockouts so that dict also bounds naturally.
        pairingLockouts = pairingLockouts.filter { $0.value > now }

        // Hard cap as a last line of defense against a spray attack.
        // Why: bounds memory under any distribution — the stats we drop here
        // are the OLDEST entries, which is a safe approximation of LFU for
        // a sliding-60s rate limiter.
        if pairingAttempts.count > Self.maxPairingTrackingEntries {
            let ordered = pairingAttempts
                .map { (ip: $0.key, newest: $0.value.max() ?? .distantPast) }
                .sorted { $0.newest < $1.newest }
            let evictCount = pairingAttempts.count - Self.maxPairingTrackingEntries
            for entry in ordered.prefix(evictCount) {
                pairingAttempts.removeValue(forKey: entry.ip)
            }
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

    /// Maximum total HTTP request size (headers + body). Prevents a malicious
    /// client from keeping the socket open and streaming infinite bytes.
    /// Picked to comfortably accommodate webhook payloads (Meta Cloud API
    /// messages are capped around 128 KB).
    nonisolated private static let maxHTTPRequestSize = 2 * 1024 * 1024 // 2 MB

    private func readHTTPRequest(_ connection: NWConnection) {
        readHTTPRequestRecursive(connection, accumulated: Data())
    }

    /// Accumulate HTTP request bytes across multiple `receive` calls until
    /// the full body (per Content-Length) has arrived. A single `receive`
    /// call returns only one TCP chunk (~MTU-sized), so webhook POSTs larger
    /// than a single segment were previously truncated — and truncated
    /// bodies fail HMAC signature verification on WhatsApp/Slack webhooks
    /// and fail JSON parse on any sizeable payload.
    private func readHTTPRequestRecursive(_ connection: NWConnection, accumulated: Data) {
        if accumulated.count > Self.maxHTTPRequestSize {
            connection.cancel()
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard error == nil else {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }

            // Have we received the full header block yet?
            let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
            guard let headerEnd = buffer.range(of: headerTerminator) else {
                if isComplete || (data?.isEmpty ?? true) {
                    connection.cancel()
                    return
                }
                self.readHTTPRequestRecursive(connection, accumulated: buffer)
                return
            }

            // Parse headers-only slice to find Content-Length.
            let headerData = buffer.subdata(in: 0..<headerEnd.lowerBound)
            guard let headerString = String(data: headerData, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let bodyStart = headerEnd.upperBound
            let expectedBodyLength = Self.parseContentLength(headerString)
            // Oversized Content-Length sentinel from parseContentLength.
            // Cancel rather than clamp (prevents request smuggling).
            if expectedBodyLength < 0 {
                connection.cancel()
                return
            }
            let haveBodyLength = buffer.count - bodyStart

            if haveBodyLength < expectedBodyLength {
                if isComplete {
                    connection.cancel()
                    return
                }
                self.readHTTPRequestRecursive(connection, accumulated: buffer)
                return
            }

            // Extract the body as raw bytes (NOT re-encoded via String) so
            // HMAC signatures and binary-ish payloads verify against the
            // actual wire bytes.
            let bodyData: Data? = expectedBodyLength > 0
                ? buffer.subdata(in: bodyStart..<(bodyStart + expectedBodyLength))
                : nil
            // The request string only needs headers for parsing — keep it
            // scoped to the header block so we don't spend CPU round-tripping
            // a large body through String.
            let requestString = headerString

            let ip = Self.remoteIP(from: connection)

            // Hop to MainActor for all the parsing/dispatch work since
            // LocalServer is MainActor-isolated.
            Task { @MainActor in
                let request = self.parseHTTPRequest(requestString, bodyData: bodyData)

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

    /// Parse Content-Length out of a raw HTTP header block. Returns 0 if
    /// absent, malformed, or negative. Returns -1 if the declared length
    /// exceeds `maxHTTPRequestSize` so the caller can cancel the connection
    /// instead of silently clamping.
    ///
    /// BUG FIX (audit 15, MEDIUM): the previous `min(n, maxHTTPRequestSize)`
    /// silently clamped an oversized Content-Length. That's a request-smuggling
    /// adjacency: a client declaring `Content-Length: 10000000` with a 2 MB
    /// body followed by a second pipelined request would have the second
    /// request's bytes decoded as the first request's body tail because only
    /// 2 MB of body were consumed. Returning -1 here lets the caller cancel
    /// the connection outright, matching RFC 7230 §3.3.3 which says an
    /// oversized Content-Length is a hard protocol error.
    nonisolated private static func parseContentLength(_ headerBlock: String) -> Int {
        for line in headerBlock.components(separatedBy: "\r\n") {
            guard let colon = line.range(of: ":") else { continue }
            let key = line[line.startIndex..<colon.lowerBound].lowercased()
            if key == "content-length" {
                let value = line[colon.upperBound...].trimmingCharacters(in: .whitespaces)
                if let n = Int(value), n >= 0 {
                    if n > maxHTTPRequestSize { return -1 }
                    return n
                }
                return 0
            }
        }
        return 0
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

    /// Parse an HTTP request. `raw` is the header block only (parsed as UTF-8
     /// text); `bodyData` is the raw wire bytes of the request body (NOT passed
     /// through String, so HMAC signatures on webhook payloads verify against
     /// the actual bytes and binary/null-byte payloads survive intact).
    private func parseHTTPRequest(_ raw: String, bodyData: Data?) -> HTTPRequest {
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
        // BUG FIX: previously matched on `": "` (colon + space) which
        // skipped headers without OWS (`Content-Length:123`). RFC 7230
        // permits zero OWS between the colon and value, so a non-conforming-
        // but-legal client (or a webhook delivering a signature header that
        // omits the space) would silently lose the header — which on the
        // Slack/Meta verification path means signature checks fail closed
        // and the legitimate webhook is rejected. Split on the first `:`
        // instead and trim leading whitespace per RFC 7230 §3.2.4.
        var headers: [String: String] = [:]
        for i in 1..<lines.count {
            let line = lines[i]
            if line.isEmpty { break }
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let key = String(line[line.startIndex..<colonIdx]).lowercased()
            let rawValue = String(line[line.index(after: colonIdx)...])
            let value = rawValue.trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        return HTTPRequest(method: method, path: path, headers: headers, body: bodyData, queryParams: queryParams)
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

        // Webhook endpoints (no pairing-token auth). External platforms
        // (Meta/WhatsApp, Slack, Telegram, Discord) authenticate with their
        // own signature headers, not Biscuits pairing tokens. Each adapter
        // MUST verify the platform-specific signature inside its handler —
        // that is the only trust boundary for inbound webhook traffic.
        if request.path.hasPrefix("/webhook/") {
            let platform = String(request.path.dropFirst("/webhook/".count))
            if request.method == "POST" {
                return await handleWebhook(platform: platform, request: request)
            } else if request.method == "GET" {
                return await handleWebhookVerification(platform: platform, request: request)
            }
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
        // MEDIUM fix (M2, 2026-05-18 core-services audit): drop the cert
        // fingerprint from the default `/api/status` payload. Every paired
        // peer was previously handed the TLS fingerprint they use to pin
        // the self-signed cert — a compromised paired device (or a leaked
        // pairing token from one phone) handed the attacker exactly the
        // identity primitive needed to spoof THIS server to a different
        // phone on a different network. The fingerprint is only useful at
        // first-pair (the QR code carries it inline) and on explicit user
        // request; ad-hoc reads have no legitimate use.
        let status: [String: Any] = [
            "name": chatVM?.assistantName ?? "Biscuits",
            "isProcessing": chatVM?.isProcessing ?? false,
            "paired": true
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
            // CRITICAL fix (C3, 2026-05-18 core-services audit): verify the
            // WhatsApp X-Hub-Signature-256 HMAC at the SERVER layer BEFORE
            // dispatching to the adapter. The adapter performs its own HMAC
            // check too, but Slack adopts a two-tier model where both server
            // and adapter verify; without symmetric server-side verification
            // here, any future regression that silently bypasses the
            // adapter's check (missing secret fallback, refactor flipping
            // verification to non-mandatory mode, etc.) would let any LAN
            // peer inject arbitrary chat messages through `/webhook/whatsapp`.
            // The server-side check fails closed when `whatsAppAppSecret`
            // is unconfigured.
            guard verifyWhatsAppSignature(request: request) else {
                return .json("{\"error\":\"invalid whatsapp signature\"}".data(using: .utf8), status: 401)
            }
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
        case "wecom":
            // Route to WeChat Work adapter. Unlike Meta/Slack, the
            // signature lives in the URL query string (`msg_signature`,
            // `timestamp`, `nonce`) — not headers. The adapter's
            // handleWebhook does AES-CBC decrypt + SHA1 verify itself.
            if let adapter = gateway.adapters["wecom"] as? WeChatWorkAdapter {
                let success = await adapter.handleWebhook(body: body, query: request.queryParams)
                if success {
                    // WeCom expects an empty 200 (or "success") body.
                    return HTTPResponse(status: 200, statusText: "OK",
                                        headers: ["Content-Type": "text/plain"],
                                        body: Data("success".utf8))
                } else {
                    return .json("{\"error\":\"webhook processing failed\"}".data(using: .utf8), status: 400)
                }
            }
            return .json("{\"error\":\"wecom adapter not active\"}".data(using: .utf8), status: 503)
        case "slack":
            // BUG FIX (2026-05-18 audit, MEDIUM hardening): previously fell
            // through to the `default` arm, which 200-acked any unauthenticated
            // POST to `/webhook/slack` without HMAC verification. No body
            // dispatch was wired so the immediate impact was zero, but any
            // future caller adding a slack body-dispatch arm would have
            // inherited the missing gate. Verify the Slack signing-secret
            // HMAC over the raw body BEFORE any further work, and reject
            // unsigned/forged requests with 401.
            guard verifySlackSignature(request: request) else {
                return .json("{\"error\":\"invalid slack signature\"}".data(using: .utf8), status: 401)
            }
            // Slack adapter today runs in Socket Mode (no HTTP webhook
            // delivery). Signature verified — ack receipt. When/if a future
            // adapter arm wires HTTP event delivery, dispatch the verified
            // body to it here.
            return .json("{\"status\":\"ok\"}".data(using: .utf8))
        default:
            // BUG FIX (2026-05-18 audit, MEDIUM hardening): previously
            // 200-acked any platform name as `{"status":"ok"}`. That's a
            // silent rubber stamp for arbitrary unauthenticated POSTs and
            // hides typos in webhook URL configs. Surface unknown platforms
            // as 404 so the operator sees the misconfig and so an attacker
            // can't shop platform names looking for a soft target.
            return .json("{\"error\":\"unknown platform\"}".data(using: .utf8), status: 404)
        }
    }

    /// Stored secrets for webhook verification. Set via gateway configuration.
    var whatsAppVerifyToken: String?
    var slackSigningSecret: String?
    /// WhatsApp app secret for HMAC verification of incoming webhook POSTs
    /// (X-Hub-Signature-256). Distinct from `whatsAppVerifyToken` which is
    /// only used for the GET-challenge dance during webhook subscription.
    /// Configure via the gateway bootstrap (cross-folder dependency, see
    /// `Fixed-CoreServices.md` follow-up notes).
    var whatsAppAppSecret: String?

    /// Verify a Slack request signature per the Slack Signing Secrets spec.
    /// Returns true if the `X-Slack-Signature` header matches the HMAC-SHA256
    /// of `v0:{timestamp}:{body}` using the app's signing secret.
    private func verifySlackSignature(request: HTTPRequest) -> Bool {
        guard let secret = slackSigningSecret, !secret.isEmpty,
              let timestamp = request.headers["x-slack-request-timestamp"],
              let body = request.body,
              let signature = request.headers["x-slack-signature"] else {
            return false
        }
        // Reject requests older than 5 minutes to prevent replay attacks.
        if let ts = TimeInterval(timestamp), abs(Date().timeIntervalSince1970 - ts) > 300 {
            return false
        }
        // BUG FIX (audit 15, HIGH): compute HMAC over the raw request bytes,
        // not a String-round-tripped copy. The previous `String(data: body,
        // encoding: .utf8)` silently returned nil on any non-UTF-8 byte,
        // short-circuiting verification to `false` for legitimate payloads
        // that happened to include such a byte — and when it did decode, a
        // normaliser pass through Swift's String could alter the byte sequence
        // versus what Slack signed. Fix #80 applied the same correction to
        // the body parse path; this closes the verification-time drift.
        // The base-string prefix `"v0:{timestamp}:"` is pure ASCII by spec,
        // so `Data(...utf8)` round-trips it losslessly.
        var signed = Data("v0:\(timestamp):".utf8)
        signed.append(body)
        let key = SymmetricKey(data: Data(secret.utf8))
        guard signature.hasPrefix("v0=") else { return false }
        let sigHex = String(signature.dropFirst(3))
        guard let sigBytes = hexToData(sigHex) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(sigBytes, authenticating: signed, using: key)
    }

    /// Verify a Meta/WhatsApp Cloud webhook signature.
    /// Returns true iff the `X-Hub-Signature-256` header value is
    /// `sha256=<hex>` where the HMAC-SHA256 of the raw body matches under
    /// the configured app secret. Fails closed on missing secret so an
    /// operator who hasn't configured the secret can't accept arbitrary
    /// POSTs by mistake. CRITICAL fix (C3, 2026-05-18 core-services audit):
    /// mirrors `verifySlackSignature` so server-layer verification is
    /// symmetric across both providers — see `handleWebhook("whatsapp")`.
    private func verifyWhatsAppSignature(request: HTTPRequest) -> Bool {
        guard let secret = whatsAppAppSecret, !secret.isEmpty,
              let body = request.body,
              let signature = request.headers["x-hub-signature-256"] else {
            return false
        }
        guard signature.hasPrefix("sha256=") else { return false }
        let sigHex = String(signature.dropFirst(7))
        guard let sigBytes = hexToData(sigHex) else { return false }
        let key = SymmetricKey(data: Data(secret.utf8))
        return HMAC<SHA256>.isValidAuthenticationCode(sigBytes, authenticating: body, using: key)
    }

    private func handleWebhookVerification(platform: String, request: HTTPRequest) async -> HTTPResponse {
        // Handle webhook verification challenges (WhatsApp, Slack)
        switch platform {
        case "whatsapp":
            // SECURITY: Validate hub.verify_token against stored secret
            // before reflecting the challenge, per Meta's webhook spec.
            if let challenge = request.queryParams["hub.challenge"],
               let verifyToken = request.queryParams["hub.verify_token"] {
                // Constant-time compare on the verify_token — matches the
                // posture we hold for pairing tokens and the daemon-socket
                // token. Even though an attacker without Meta's cooperation
                // can't trigger a subscription callback, the token sits in
                // the webhook-subscription flow as a shared secret and
                // should not leak byte-by-byte through string-equality
                // timing.
                guard let storedToken = whatsAppVerifyToken, !storedToken.isEmpty,
                      Self.constantTimeEquals(verifyToken, storedToken) else {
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
        case "wecom":
            // SECURITY: WeCom URL verification is signed end-to-end —
            // signature verification AND AES-CBC decrypt happen inside the
            // adapter. The handshake reflects the DECRYPTED echostr (NOT
            // the raw query parameter). Failing closed leaks no information
            // about whether the corp_id, token, or AES key was wrong.
            if let adapter = chatPlatformGateway?.adapters["wecom"] as? WeChatWorkAdapter,
               let echo = adapter.handleWebhookVerification(query: request.queryParams) {
                return HTTPResponse(status: 200, statusText: "OK",
                                    headers: ["Content-Type": "text/plain"],
                                    body: Data(echo.utf8))
            }
            return .unauthorized()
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
                // BUG FIX (C4-6, deep bug hunt): Data.removeFirst(N) shifts
                // startIndex but does NOT renumber indices to 0.
                // decodeWebSocketFrame accesses data[0], data[1], etc. using
                // absolute indices — after removeFirst those sit outside the
                // valid range [startIndex, endIndex) and trap. Fix: construct
                // a new Data (indices start at 0) from the remainder.
                buffer = Data(buffer.dropFirst(consumed))
                wsConnections[connID]?.cancel()
                cleanupWSConnection(connID)
                return
            case .control(let consumed):
                buffer = Data(buffer.dropFirst(consumed))
                continue
            case .message(let payload, let consumed):
                buffer = Data(buffer.dropFirst(consumed))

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
        let fin = (byte0 & 0x80) != 0
        let isMasked = (byte1 & 0x80) != 0

        // RFC 6455 §5.1: A server MUST close the connection on receipt of
        // any frame that is not masked by the client. Accepting unmasked
        // client frames would let a non-compliant (or malicious) peer bypass
        // caching-intermediary protections that rely on the mask.
        if !isMasked {
            BiscuitsLog.assistant.warning("WebSocket frame rejected: client sent an unmasked frame")
            return .close(consumed: data.count)
        }

        // Reject continuation/fragmented frames. The sync protocol messages
        // always fit in a single frame well under the 1 MiB cap; rather
        // than implementing a fragment assembler (and a second cumulative
        // size limit), close on FIN=0 or on opcode 0x0 (continuation).
        let opcodeEarly = byte0 & 0x0F
        if !fin || opcodeEarly == 0x0 {
            BiscuitsLog.assistant.warning("WebSocket frame rejected: fragmented frames are not supported")
            return .close(consumed: data.count)
        }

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

        // BUG FIX (C4-7, deep bug hunt): reject all non-pairing actions from
        // unauthenticated WebSocket peers. Without this gate, any LAN peer
        // that completes the WS handshake (no token required) can inject
        // arbitrary text into the agent via .sendMessage, enumerate
        // conversations via .requestConversationList, cancel in-flight
        // processing via .cancelRequest, or switch conversations via
        // .selectConversation — completely defeating the pairing/token model.
        if wsAuthTokens[connID] == nil {
            switch action {
            case .pairingRequest:
                break // allowed without auth
            default:
                // Silently drop — do not surface error details to an
                // unauthenticated peer.
                return
            }
        }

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
                // CRITICAL fix (C1 follow-on, 2026-05-18 core-services audit):
                // register the freshly-issued token in `wsAuthTokens` so
                // post-pair broadcasts reach this peer through the filter
                // added to `broadcast(_:)`. Previously, the token was only
                // registered when a peer reconnected with `?token=...` in
                // the upgrade query — meaning a WS-pair-then-stay-connected
                // client could pair successfully but never receive a
                // broadcast until it reconnected. With the broadcast filter
                // in place, the gap moved from "leaks to unauthenticated"
                // to "doesn't deliver to authenticated"; this closes it.
                wsAuthTokens[connID] = device.pairingToken
                wsConnectedAt[connID] = Date()
                if wsMessageCounts[connID] == nil {
                    wsMessageCounts[connID] = 0
                }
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
    ///
    /// SECURITY (CRITICAL fix, 2026-05-18 core-services audit): only fan out
    /// to peers that have presented a valid pairing token. `wsConnections`
    /// admits a socket as soon as the WebSocket handshake completes
    /// (`upgradeToWebSocket`) — pairing-token presentation comes AFTER, and
    /// pre-pairing peers must NEVER receive conversation lists, status
    /// envelopes, or any other server-pushed payload. Without this filter
    /// any LAN attacker who can reach the server's port could complete a
    /// WS handshake, withhold the pairing token, and silently receive the
    /// user's chat history whenever another paired peer triggered a
    /// broadcast.
    func broadcast(_ data: Data) {
        for (id, _) in wsConnections where wsAuthTokens[id] != nil {
            sendWSData(data, to: id)
        }
    }

    private func sendWSData(_ data: Data, to connID: UUID) {
        guard let connection = wsConnections[connID] else { return }
        // HIGH fix (2026-05-18 core-services audit): cap outgoing payloads
        // at the same `maxWebSocketFrameSize` as the inbound limit. Without
        // a cap, a long-running user with a multi-MB conversation list
        // payload broadcast to N paired peers produces a several-MB-per-
        // broadcast bandwidth amplification — an attacker who paired once
        // could replay the WS handshake during a heavy broadcast window and
        // DoS the server. Truncating here keeps the worst case symmetric.
        if UInt64(data.count) > Self.maxWebSocketFrameSize {
            BiscuitsLog.assistant.warning(
                "WebSocket outgoing payload truncated: \(data.count) bytes exceeds \(Self.maxWebSocketFrameSize) byte limit"
            )
            // Best-effort: send a small notification frame telling the peer
            // the payload was too large to deliver. The peer can request a
            // paginated detail fetch over HTTP if it needs the full content.
            let notice = "{\"type\":\"payloadTooLarge\",\"bytes\":\(data.count),\"limit\":\(Self.maxWebSocketFrameSize)}"
            let frame = encodeWebSocketFrame(Data(notice.utf8))
            connection.send(content: frame, completion: .contentProcessed { _ in })
            return
        }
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

    /// Length-safe, constant-time byte compare. Delegates to the shared
    /// `CryptoUtilities.constantTimeEquals` — see that file for rationale.
    /// Kept as a thin wrapper so existing `Self.constantTimeEquals` call
    /// sites don't have to change.
    nonisolated static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        CryptoUtilities.constantTimeEquals(a, b)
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

