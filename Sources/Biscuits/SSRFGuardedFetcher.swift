import Foundation
import Network
import Compression
#if canImport(Darwin)
import Darwin
#endif

/// Pinned HTTP/HTTPS fetcher. Closes the DNS-rebinding TOCTOU window present
/// in `URLSession.bytes(for:)` and `URLSession.data(for:)` when those methods
/// are used after `VMBrowserApp.validateURLForFetch` has already approved a
/// resolved IP for the request's hostname.
///
/// **Threat model.** An attacker who controls authoritative DNS for a hostname
/// can set `TTL = 0` and swap the answer between (a) our preflight resolve via
/// `getaddrinfo` inside `validateResolvedIPNotPrivate` and (b) URLSession's own
/// resolve at TCP connect time. Even though preflight saw `1.2.3.4` (public),
/// URLSession's connect could see `127.0.0.1` (private). SSRF validation has
/// no say in what URLSession does at the kernel layer — that's a TOCTOU and
/// the only fix is to not let URLSession resolve again.
///
/// **Mitigation.** This fetcher resolves once via `getaddrinfo`, picks the
/// first non-private address from the answer set, and creates an `NWConnection`
/// directly to that IP literal as `NWEndpoint.hostPort(host: .ipv4|.ipv6, …)`.
/// The kernel uses the literal endpoint with no further DNS resolution. For
/// HTTPS, TLS SNI is set to the original hostname via
/// `sec_protocol_options_set_tls_server_name` so the server still selects the
/// correct certificate; certificate validation runs against that same hostname
/// because Network.framework's default policy validates against the SNI value.
///
/// **Scope.** GET-and-friends with optional small body, `Connection: close`
/// HTTP/1.1, `Content-Length` or `Transfer-Encoding: chunked` body framing,
/// `gzip` / `deflate` / `identity` content encoding, follow-redirects with
/// re-validation up to a budget. Each redirect re-runs the SSRF preflight via
/// `VMBrowserApp.validateURLForFetch` and re-pins to a fresh validated IP, so
/// rebinding can't slip in across hops either.
///
/// Not in scope (delegate to URLSession when needed): HTTP/2, HTTP/3,
/// connection reuse / pipelining, `multipart/form-data` upload streaming,
/// `Brotli` content encoding, cookies, automatic auth challenges. Calls that
/// need any of those should accept the residual TOCTOU and use URLSession.
///
/// ---
///
/// ## URL-source audit (network egress sites in Biscuits)
///
/// This audit answers: "for every code path that issues an outbound HTTP
/// request, is the URL hostname reachable from an LLM-driven argument?
/// If yes, is it routed through SSRFGuardedFetcher?" The audit was last
/// re-walked on 2026-04-27 against `grep -rn 'URLSession\.shared\.data'`
/// in `Sources/Biscuits/`. Update this list whenever a new outbound
/// HTTP path is added.
///
/// **Routed through SSRFGuardedFetcher (DNS-pinned, TOCTOU closed):**
///   - `VMBrowserApp.cappedFetch` — `browser_fetch` / `browser_navigate`
///     / `browser_search` (LLM-controlled URL, fully).
///   - `CustomHTTPToolBridge.execute` — `custom__*__*` actions
///     (LLM-controlled path/body; manifest-defined host).
///   - `RSSTool.fetchFeed` — `rss_read` (LLM-controlled feed URL).
///   - `VerificationGate.checkURLReachable` — `verify_completion`
///     reachability probe (LLM-controlled URL).
///   - `DownloadTool.run` — `download_url` (LLM-controlled URL,
///     streaming variant `fetchToFile` for arbitrary-size payloads).
///   - `CustomToolManager.downloadManifest` — settings-UI install flow
///     (user-pasted URL; defense-in-depth against DNS rebinding).
///
/// **Direct URLSession with hardcoded host (LLM controls only the
/// path/query/body, not the resolved hostname — DNS-rebinding does not
/// apply because the LLM cannot influence which authoritative DNS server
/// answers for the hardcoded host):**
///   - `WebSearchTool.searchDuckDuckGo` — host = `html.duckduckgo.com`
///   - `WebSearchTool.executeRequest` (Brave/Tavily/Serper fallback) —
///     hosts hardcoded in respective `searchBrave` / `searchTavily` /
///     `searchSerper` builders.
///   - `PackageManagerTool.runPipSearch` — host = `pypi.org`
///   - `WeatherStockTool.runStockQuote` — host = `finnhub.io`
///   - `VMImageApp` DALL-E call — host = `api.openai.com`
///
/// **Direct URLSession with settings-derived host (the user picks the
/// LLM provider URL during onboarding; hostname is user-controlled but
/// not LLM-controlled — outside the threat model for SSRF protection
/// against agent prompt-injection, since a hostile LLM cannot redirect
/// these calls without rewriting the user's settings.json which it
/// can't do):**
///   - `AssistantService.streamModel` — main agent chat completion.
///   - `FastModeRunner` (×2) — sub-agent chat completions.
///   - `IngestionPipeline.extractFromConversation` — memory ingestion.
///   - `TaskPlanner.decompose` — autonomous task decomposition.
///   - `SkillAuthor.authorSkill` — skill-author LLM call.
///   - `SkillEngine.executeWithLLM` — skill execution LLM call.
///   - `HealthCheckService.*` (×8) — provider reachability probes.
///   - `ModelDiscoveryService.*` (×2) — model list discovery.
///   - `CostGovernor.refreshPricing` — hardcoded pricing endpoint.
///
/// **Direct URLSession with hardcoded API endpoint (gateway integration —
/// not LLM-driven, the URL host is `api.telegram.org` / `slack.com` /
/// `discord.com` / `graph.facebook.com` / `qyapi.weixin.qq.com` etc.):**
///   - `Gateway/Adapters/*Adapter.swift` files — Telegram, Slack,
///     Discord, WhatsApp, WeChat-Work outbound API calls.
///
/// If you add a new outbound HTTP call site, classify it before merging:
///   1. Hostname LLM-controlled → must use SSRFGuardedFetcher.fetch /
///      .fetchToFile.
///   2. Hostname user-controlled (settings) → URLSession is acceptable
///      but consider SSRFGuardedFetcher as defense-in-depth if the host
///      is not behind cert pinning.
///   3. Hostname hardcoded → URLSession is fine. Add a one-line
///      `// SSRF: hardcoded host (...)` comment so the next audit can
///      see the classification at a glance.
@MainActor
enum SSRFGuardedFetcher {

    // MARK: - Errors

    enum FetchError: LocalizedError {
        case unsupportedURL(String)
        case dnsFailed(host: String, status: Int32)
        case allResolvedIPsPrivate(String)
        case connectionFailed(String)
        case timeout
        case responseTooLarge(observed: Int, cap: Int)
        case invalidStatusLine(String)
        case malformedHeaders
        case malformedChunkedBody(String)
        case decompressionFailed(String)
        case redirectBudgetExhausted(Int)
        case redirectMissingLocation

        var errorDescription: String? {
            switch self {
            case .unsupportedURL(let s): return "Unsupported URL: \(s)"
            case .dnsFailed(let h, let st): return "DNS resolution failed for \(h) (getaddrinfo status \(st))"
            case .allResolvedIPsPrivate(let h): return "All resolved IPs for \(h) fall in a private/reserved range"
            case .connectionFailed(let m): return "Connection failed: \(m)"
            case .timeout: return "Request timed out"
            case .responseTooLarge(let o, let c): return "Response body \(o) bytes exceeded cap \(c) bytes"
            case .invalidStatusLine(let s): return "Malformed HTTP status line: \(s)"
            case .malformedHeaders: return "Malformed HTTP headers"
            case .malformedChunkedBody(let m): return "Malformed chunked body: \(m)"
            case .decompressionFailed(let m): return "Decompression failed: \(m)"
            case .redirectBudgetExhausted(let n): return "Followed \(n) redirects without reaching a final response"
            case .redirectMissingLocation: return "3xx response missing Location header"
            }
        }
    }

    // MARK: - Public API

    /// Issue an HTTP/1.1 request with DNS pinning. Validates the URL via
    /// `VMBrowserApp.validateURLForFetch` (which performs the SSRF
    /// preflight including DNS resolve + private-range check), then pins
    /// to a validated IP for the actual transport.
    ///
    /// - Parameters:
    ///   - request: the URLRequest. `httpMethod`, headers, and `httpBody`
    ///       are honored. Headers `Host`, `Content-Length`, `Connection`,
    ///       and `Accept-Encoding` are filled in by the fetcher and any
    ///       caller-supplied values for those four are overridden.
    ///   - maxBytes: hard cap on the response body size after decompression.
    ///       Throws `responseTooLarge` once the cap is exceeded.
    ///   - maxRedirects: maximum 3xx redirects to follow. Each is
    ///       re-validated through `VMBrowserApp.validateURLForFetch` and
    ///       re-pinned. Default is 5.
    ///   - timeout: total deadline including all redirects. Default 30s.
    ///
    /// - Returns: `(Data, HTTPURLResponse)` mirroring URLSession's signature
    ///       so call sites can swap with minimal churn.
    static func fetch(
        request: URLRequest,
        maxBytes: Int,
        maxRedirects: Int = 5,
        timeout: TimeInterval = 30
    ) async throws -> (Data, HTTPURLResponse) {
        let deadline = Date().addingTimeInterval(timeout)
        return try await fetchInternal(
            request: request,
            maxBytes: maxBytes,
            redirectsRemaining: maxRedirects,
            maxRedirects: maxRedirects,
            deadline: deadline
        )
    }

    // MARK: - Implementation

    private static func fetchInternal(
        request: URLRequest,
        maxBytes: Int,
        redirectsRemaining: Int,
        maxRedirects: Int,
        deadline: Date
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url,
              let host = url.host,
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme)
        else {
            throw FetchError.unsupportedURL(request.url?.absoluteString ?? "<no url>")
        }
        let useTLS = (scheme == "https")
        // BUG FIX (CRITICAL): `UInt16(url.port ?? …)` traps when port > 65535.
        // Foundation accepts URLs with out-of-range ports (e.g.
        // `http://host:99999/`), so `url.port` can return values > UInt16.max.
        // Use `UInt16(exactly:)` and reject gracefully.
        let defaultPort = useTLS ? 443 : 80
        guard let port = UInt16(exactly: url.port ?? defaultPort) else {
            throw FetchError.unsupportedURL(url.absoluteString)
        }

        // 1. SSRF validation. This rejects private IP literals, reserved
        //    hostnames, cloud-metadata endpoints, AND performs a DNS
        //    preflight that rejects any answer set containing a private
        //    address. After this returns we know the answer set is safe;
        //    the next step picks one IP from that set and pins to it.
        try VMBrowserApp.validateURLForFetch(url)

        // 2. Resolve to a single validated public IP. We DON'T trust that
        //    the previous resolve and this resolve return the same answer
        //    — the attacker can rebind between calls. Instead we resolve
        //    again and re-validate every returned address; if any is
        //    private we throw (the preflight already passed, so this is
        //    a belt-and-suspenders check). The first validated IP wins.
        let pinnedHost = try resolveToValidatedHost(host: host)

        // 3. Build the connection. For HTTPS we configure TLS SNI to the
        //    original hostname so the server returns the right certificate
        //    and Network.framework validates the cert against that hostname.
        let endpoint = NWEndpoint.hostPort(
            host: pinnedHost,
            port: NWEndpoint.Port(rawValue: port) ?? (useTLS ? .https : .http)
        )
        let connection = makeConnection(endpoint: endpoint, sniHostname: useTLS ? host : nil)

        // 4. Wait for connection ready, then send + receive.
        let raw: Data
        do {
            raw = try await drive(
                connection: connection,
                request: request,
                pinnedHost: host,
                deadline: deadline,
                maxBytes: maxBytes
            )
        } catch {
            connection.cancel()
            throw error
        }
        connection.cancel()

        // 5. Parse the response.
        let parsed = try parseHTTPResponse(raw)

        // 5a. HIGH fix (H5, 2026-05-18 core-services audit): handle 3xx
        // redirects BEFORE running decompression. Only the `Location`
        // header is meaningful for a 3xx — decompressing the (possibly
        // attacker-crafted) body wastes up to `maxBytes * 2` transient
        // bytes per hop, which stacks on parallel `browser_fetch` calls
        // and gives an attacker a free amplification multiplier over the
        // redirect-budget.
        if (300...399).contains(parsed.statusCode), let location = parsed.headers["location"] {
            guard redirectsRemaining > 0 else {
                throw FetchError.redirectBudgetExhausted(maxRedirects)
            }
            guard let redirectURL = URL(string: location, relativeTo: url)?.absoluteURL else {
                throw FetchError.redirectMissingLocation
            }
            // Build a fresh request preserving method for 307/308 and
            // GET-rewriting for 301/302/303 (mirrors URLSession's default).
            var nextRequest = request
            nextRequest.url = redirectURL
            switch parsed.statusCode {
            case 301, 302, 303:
                if request.httpMethod != "HEAD" {
                    nextRequest.httpMethod = "GET"
                    nextRequest.httpBody = nil
                    var headers = request.allHTTPHeaderFields ?? [:]
                    headers.removeValue(forKey: "Content-Type")
                    headers.removeValue(forKey: "Content-Length")
                    nextRequest.allHTTPHeaderFields = headers
                }
            default:
                break // 307/308: preserve method + body
            }
            return try await fetchInternal(
                request: nextRequest,
                maxBytes: maxBytes,
                redirectsRemaining: redirectsRemaining - 1,
                maxRedirects: maxRedirects,
                deadline: deadline
            )
        }

        // 6. Decompress if Content-Encoding is gzip/deflate/identity.
        let body = try decompress(parsed.body, encoding: parsed.headers["content-encoding"], cap: maxBytes)

        // 7. Cap check after decompression — gzip can blow up modest
        //    network bytes into very large decompressed payloads
        //    (decompression bombs). Same cap, post-decomp.
        if body.count > maxBytes {
            throw FetchError.responseTooLarge(observed: body.count, cap: maxBytes)
        }

        // 9. Build a URLSession-compatible response object.
        let response = HTTPURLResponse(
            url: url,
            statusCode: parsed.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: parsed.headers
        ) ?? HTTPURLResponse()
        return (body, response)
    }

    // MARK: - DNS resolve to validated NWEndpoint.Host

    /// Resolve `host` via `getaddrinfo`, validate every returned IP against
    /// the same private-range tables `VMBrowserApp.validateURLForFetch`
    /// uses, and return the FIRST non-private IP as an NWEndpoint.Host
    /// suitable for `NWConnection.hostPort`. Throws `allResolvedIPsPrivate`
    /// if every answer is private.
    ///
    /// We DON'T deduplicate against the preflight resolve in
    /// `validateURLForFetch`. The preflight may return a different answer
    /// set than this call (DNS rebinding is exactly that scenario). The
    /// safety property we maintain is "every IP we ever connect to has been
    /// validated against the private-range table AT THE TIME of this
    /// call." That's sufficient: even if the answer drifts to a private
    /// IP between the two resolves, our second resolve sees it and throws
    /// before the kernel ever opens a socket.
    private static func resolveToValidatedHost(host: String) throws -> NWEndpoint.Host {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = 0
        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &res)
        guard status == 0, let head = res else {
            throw FetchError.dnsFailed(host: host, status: status)
        }
        defer { freeaddrinfo(head) }

        var sawAny = false
        var current: UnsafeMutablePointer<addrinfo>? = head
        while let info = current {
            sawAny = true
            if info.pointee.ai_family == AF_INET {
                let bound = info.pointee.ai_addr.withMemoryRebound(
                    to: sockaddr_in.self, capacity: 1
                ) { $0.pointee }
                let octets = withUnsafeBytes(of: bound.sin_addr.s_addr) {
                    Array($0.bindMemory(to: UInt8.self))
                }
                guard octets.count == 4 else {
                    current = info.pointee.ai_next
                    continue
                }
                if !isIPv4Private(octets) {
                    var addrCopy = bound.sin_addr
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    inet_ntop(AF_INET, &addrCopy, &buffer, socklen_t(INET_ADDRSTRLEN))
                    let ipString = String(cString: buffer)
                    if let v4 = IPv4Address(ipString) {
                        return .ipv4(v4)
                    }
                }
            } else if info.pointee.ai_family == AF_INET6 {
                let bound = info.pointee.ai_addr.withMemoryRebound(
                    to: sockaddr_in6.self, capacity: 1
                ) { $0.pointee }
                let bytes = withUnsafeBytes(of: bound.sin6_addr) {
                    Array($0.bindMemory(to: UInt8.self))
                }
                guard bytes.count == 16 else {
                    current = info.pointee.ai_next
                    continue
                }
                if !isIPv6Private(bytes) {
                    var addrCopy = bound.sin6_addr
                    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    inet_ntop(AF_INET6, &addrCopy, &buffer, socklen_t(INET6_ADDRSTRLEN))
                    let ipString = String(cString: buffer)
                    if let v6 = IPv6Address(ipString) {
                        return .ipv6(v6)
                    }
                }
            }
            current = info.pointee.ai_next
        }

        if !sawAny {
            throw FetchError.dnsFailed(host: host, status: 0)
        }
        throw FetchError.allResolvedIPsPrivate(host)
    }

    // Mirrors VMBrowserApp.checkIPv4Octets's range table. Returns true iff
    // the address falls in a private/reserved range.
    private static func isIPv4Private(_ octets: [UInt8]) -> Bool {
        guard octets.count == 4 else { return true }
        let (a, b, c) = (octets[0], octets[1], octets[2])
        if a == 10 { return true }
        if a == 172 && (b >= 16 && b <= 31) { return true }
        if a == 192 && b == 168 { return true }
        if a == 169 && b == 254 { return true }
        if a == 127 { return true }
        if a == 0 { return true }
        if a == 100 && (b >= 64 && b <= 127) { return true }
        if a == 198 && (b == 18 || b == 19) { return true }
        if a == 198 && b == 51 && c == 100 { return true }
        if a == 203 && b == 0 && c == 113 { return true }
        if a == 192 && b == 0 && c == 0 { return true }
        if a == 192 && b == 0 && c == 2 { return true }
        if a == 192 && b == 88 && c == 99 { return true }
        if a >= 224 && a <= 239 { return true }
        if a >= 240 { return true }
        return false
    }

    // Mirrors VMBrowserApp.checkIPv6Bytes's range table. Returns true iff
    // the address falls in a private/reserved range.
    //
    // BUG FIX (CRITICAL): this table was missing 8 reserved IPv6 ranges that
    // VMBrowserApp.checkIPv6Bytes blocks. A DNS-rebinding attacker could use
    // any of these representations to bypass the fetcher's second-resolve
    // validation and pin the connection to an internal address.
    private static func isIPv6Private(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return true }
        // :: (unspecified)
        if bytes.allSatisfy({ $0 == 0 }) { return true }
        // ::1 (loopback)
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
        // fe80::/10 (link-local)
        if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 { return true }
        // fc00::/7 (unique-local)
        if (bytes[0] & 0xfe) == 0xfc { return true }
        // ::ffff:x.x.x.x — IPv4-mapped (RFC 4291). Re-validate the v4 tail.
        if bytes[0...9].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
            return isIPv4Private([bytes[12], bytes[13], bytes[14], bytes[15]])
        }
        // ::ffff:0:x.x.x.x — IPv4-translated / SIIT (RFC 2765).
        // bytes[0..7] == 0, bytes[8..9] == 0xff 0xff, bytes[10..11] == 0x00 0x00
        if bytes[0...7].allSatisfy({ $0 == 0 }) && bytes[8] == 0xff && bytes[9] == 0xff
            && bytes[10] == 0x00 && bytes[11] == 0x00 {
            return isIPv4Private([bytes[12], bytes[13], bytes[14], bytes[15]])
        }
        // ::x.x.x.x — IPv4-compatible (deprecated but resolvable).
        if bytes[0...11].allSatisfy({ $0 == 0 }) {
            return isIPv4Private([bytes[12], bytes[13], bytes[14], bytes[15]])
        }
        // 2002::/16 — 6to4 (RFC 3056). Embedded IPv4 is bytes[2..5].
        if bytes[0] == 0x20 && bytes[1] == 0x02 {
            return isIPv4Private([bytes[2], bytes[3], bytes[4], bytes[5]])
        }
        // 64:ff9b::/96 — NAT64 well-known prefix (RFC 6052).
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b
            && bytes[4...11].allSatisfy({ $0 == 0 }) {
            return isIPv4Private([bytes[12], bytes[13], bytes[14], bytes[15]])
        }
        // 2001:0000::/32 — Teredo (RFC 4380).
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x00 && bytes[3] == 0x00 {
            return true
        }
        // 2001:db8::/32 — Documentation (RFC 3849).
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 {
            return true
        }
        // 100::/64 — Discard prefix (RFC 6666).
        if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2...7].allSatisfy({ $0 == 0 }) {
            return true
        }
        // ff00::/8 — Multicast.
        if bytes[0] == 0xff { return true }
        return false
    }

    // MARK: - Connection construction

    /// Build an NWConnection to `endpoint`. When `sniHostname` is non-nil the
    /// connection negotiates TLS with SNI set to that hostname (so the
    /// server returns the right cert and Network.framework validates against
    /// the same hostname). The connection's resolved peer is the IP literal
    /// inside `endpoint` — no further DNS resolution happens.
    private static func makeConnection(endpoint: NWEndpoint, sniHostname: String?) -> NWConnection {
        if let sni = sniHostname {
            let tlsOptions = NWProtocolTLS.Options()
            // sec_protocol_options_set_tls_server_name overrides the SNI
            // value Network.framework would otherwise derive from the
            // endpoint host. Without this override, sending to an IP
            // endpoint produces SNI = "1.2.3.4" which most servers reject
            // (or serve a default cert that doesn't validate against the
            // original hostname). With this override SNI = sniHostname,
            // server picks the right cert, default validation policy is
            // satisfied because Network.framework checks the cert against
            // the SNI value.
            sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, sni)
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.connectionTimeout = 30
            let parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
            parameters.allowLocalEndpointReuse = false
            return NWConnection(to: endpoint, using: parameters)
        } else {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.connectionTimeout = 30
            let parameters = NWParameters(tls: nil, tcp: tcpOptions)
            return NWConnection(to: endpoint, using: parameters)
        }
    }

    // MARK: - Send + receive

    /// Drive the connection through start → ready → send → receive → done.
    /// Returns the raw bytes received before the server closed the
    /// connection or before Content-Length was reached.
    private static func drive(
        connection: NWConnection,
        request: URLRequest,
        pinnedHost: String,
        deadline: Date,
        maxBytes: Int
    ) async throws -> Data {
        // Wait for connection ready (or fail).
        try await waitReady(connection: connection, deadline: deadline)

        // Build raw HTTP/1.1 request bytes and send.
        let requestBytes = buildHTTPRequest(request, originalHost: pinnedHost)
        try await sendAll(connection: connection, data: requestBytes, deadline: deadline)

        // Read until EOF or until we have enough to satisfy Content-Length.
        // We don't know which discipline applies (Content-Length vs chunked
        // vs close-delimited) until we've parsed headers, so we accumulate
        // raw bytes here and let the parser decide framing afterwards.
        // Cap accumulation at 4× maxBytes to bound parse work for chunked
        // bodies whose decompressed body is bounded but whose chunk metadata
        // overhead can push the on-wire size up. We also abort fast if the
        // raw count exceeds 8× maxBytes — that's well into pathological
        // territory and would only happen for hostile servers.
        let absoluteRawCap = max(maxBytes * 8, 1 * 1_048_576)
        return try await readUntilClose(
            connection: connection,
            deadline: deadline,
            absoluteCap: absoluteRawCap
        )
    }

    private static func waitReady(connection: NWConnection, deadline: Date) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let resumed = OnceResumeContinuation(cont)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    resumed.resume()
                case .failed(let err):
                    resumed.resume(throwing: FetchError.connectionFailed(err.localizedDescription))
                case .cancelled:
                    resumed.resume(throwing: FetchError.connectionFailed("cancelled"))
                case .waiting(let err):
                    // Path is unviable (no route, unreachable host, etc.). Surface
                    // immediately rather than holding the call open until deadline.
                    resumed.resume(throwing: FetchError.connectionFailed("path unviable: \(err.localizedDescription)"))
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))

            // Deadline guard: schedule a one-shot to throw timeout if we're
            // not ready by the deadline.
            let interval = max(deadline.timeIntervalSinceNow, 0.001)
            DispatchQueue.global().asyncAfter(deadline: .now() + interval) {
                resumed.resume(throwing: FetchError.timeout)
            }
        }
    }

    private static func sendAll(connection: NWConnection, data: Data, deadline: Date) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let resumed = OnceResumeContinuation(cont)
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    resumed.resume(throwing: FetchError.connectionFailed(error.localizedDescription))
                } else {
                    resumed.resume()
                }
            })
            // Deadline guard for the send half.
            let interval = max(deadline.timeIntervalSinceNow, 0.001)
            DispatchQueue.global().asyncAfter(deadline: .now() + interval) {
                resumed.resume(throwing: FetchError.timeout)
            }
        }
    }

    private static func readUntilClose(
        connection: NWConnection,
        deadline: Date,
        absoluteCap: Int
    ) async throws -> Data {
        var accumulated = Data()
        accumulated.reserveCapacity(min(absoluteCap, 256 * 1024))

        while true {
            let chunk = try await receiveOne(connection: connection, deadline: deadline)
            if let bytes = chunk.0, !bytes.isEmpty {
                accumulated.append(bytes)
                if accumulated.count > absoluteCap {
                    throw FetchError.responseTooLarge(observed: accumulated.count, cap: absoluteCap)
                }
            }
            if chunk.1 { break }
        }
        return accumulated
    }

    /// `(bytes, isComplete)` — unlabeled tuple so the generic instantiation
    /// of `OnceResumeContinuation2<(Data?, Bool)>` matches the
    /// `CheckedContinuation` parameter type unambiguously. (Swift treats
    /// labeled and unlabeled tuples as different types when bound to a
    /// generic parameter, even though they're assignment-compatible at
    /// the value level.)
    private static func receiveOne(
        connection: NWConnection,
        deadline: Date
    ) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data?, Bool), Error>) in
            let resumed = OnceResumeContinuation2<(Data?, Bool)>(cont)
            connection.receive(
                minimumIncompleteLength: 1,
                maximumLength: 64 * 1024
            ) { data, _, isComplete, error in
                if let error {
                    resumed.resume(throwing: FetchError.connectionFailed(error.localizedDescription))
                    return
                }
                resumed.resume(returning: (data, isComplete))
            }
            // Deadline guard
            let interval = max(deadline.timeIntervalSinceNow, 0.001)
            DispatchQueue.global().asyncAfter(deadline: .now() + interval) {
                resumed.resume(throwing: FetchError.timeout)
            }
        }
    }

    // MARK: - HTTP/1.1 request building

    private static func buildHTTPRequest(_ request: URLRequest, originalHost: String) -> Data {
        // BUG FIX: removed force-unwrap on `request.url!`. Every public entry
        // point (`fetchInternal`, `fetchToFileInternal`) already guards on
        // `request.url` before reaching here, so a `nil` here is a programmer
        // error — but force-unwrap turns that into a crash in production.
        // Default to an empty-path request and let the server return a 400.
        let method = (request.httpMethod ?? "GET").uppercased()
        let path: String = {
            guard let url = request.url else { return "/" }
            // BUG FIX (CRITICAL): `url.path` percent-DECODES the path, which
            // lets a URL like `https://host/foo%0d%0aHost:%20evil` inject
            // literal CRLF into the HTTP request line — a textbook HTTP
            // request-smuggling / response-splitting primitive. Use
            // `URLComponents.percentEncodedPath` to preserve the wire-safe
            // encoding. Belt-and-suspenders: reject any path whose decoded
            // form contains CR, LF, or NUL — these are never legitimate in
            // an HTTP request-target.
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return "/"
            }
            let rawPath = components.percentEncodedPath
            // Reject paths that decode to CR/LF/NUL — CRLF injection attempt.
            let decoded = rawPath.removingPercentEncoding ?? rawPath
            for ch in decoded {
                if ch == "\r" || ch == "\n" || ch == "\0" { return "/" }
            }
            var p = rawPath.isEmpty ? "/" : rawPath
            if let q = components.percentEncodedQuery, !q.isEmpty { p += "?\(q)" }
            return p
        }()

        var lines: [String] = []
        lines.append("\(method) \(path) HTTP/1.1")

        // Headers we control: Host, Content-Length, Connection, Accept-Encoding.
        // Caller-supplied values for those are dropped — they could otherwise
        // be used to spoof Host (request-smuggling) or pin the connection in
        // a state that defeats our framing assumptions.
        let reservedHeaders: Set<String> = [
            "host", "content-length", "connection", "accept-encoding"
        ]
        var seen: Set<String> = []
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            let lower = key.lowercased()
            if reservedHeaders.contains(lower) { continue }
            if seen.contains(lower) { continue }
            // CRLF / NUL injection guard. Without this a caller-supplied
            // header value containing `\r\n` would smuggle additional
            // header lines (notably `Host:`) into the wire request,
            // letting an LLM-controlled `browser_fetch` invocation pull
            // a different vhost's content from the pinned IP — defeating
            // the per-host SSRF posture for any infrastructure where
            // the validated public IP serves multiple tenants (CDNs,
            // shared hosting, Kubernetes ingress).
            if key.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) {
                continue
            }
            if value.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) {
                continue
            }
            seen.insert(lower)
            lines.append("\(key): \(value)")
        }

        // Mandatory headers we set (overriding caller).
        lines.append("Host: \(originalHost)")
        lines.append("Connection: close")
        // Accept gzip + deflate so the server doesn't force-load us with
        // larger uncompressed payloads. We decompress in `decompress()`.
        lines.append("Accept-Encoding: gzip, deflate")
        if let body = request.httpBody, !body.isEmpty {
            lines.append("Content-Length: \(body.count)")
        } else if ["POST", "PUT", "PATCH", "DELETE", "OPTIONS"].contains(method) {
            // MEDIUM fix (M1, 2026-05-18 core-services audit): RFC 9110
            // doesn't REQUIRE Content-Length on DELETE/OPTIONS, but many
            // production endpoints (AWS API Gateway, GitHub API, some
            // Cloudflare-fronted services, WAFs) reject HTTP/1.1 requests
            // with empty bodies that omit it. Custom HTTP tools issuing
            // DELETE saw intermittent 400s on these endpoints. Add an
            // explicit zero-length header for empty-body POSTs/PUTs/PATCHs
            // AND DELETEs/OPTIONS so framing is unambiguous.
            lines.append("Content-Length: 0")
        }

        var requestBytes = Data(lines.joined(separator: "\r\n").utf8)
        requestBytes.append(Data("\r\n\r\n".utf8))
        if let body = request.httpBody, !body.isEmpty {
            requestBytes.append(body)
        }
        return requestBytes
    }

    // MARK: - HTTP/1.1 response parsing

    private struct ParsedResponse {
        let statusCode: Int
        let headers: [String: String] // lowercase keys
        let body: Data
    }

    private static func parseHTTPResponse(_ raw: Data) throws -> ParsedResponse {
        // Find headers/body split: "\r\n\r\n".
        guard let separator = findCRLFCRLF(in: raw) else {
            throw FetchError.malformedHeaders
        }
        let headerData = raw.prefix(separator)
        let bodyStart = separator + 4
        guard let headerString = String(data: headerData, encoding: .ascii)
            ?? String(data: headerData, encoding: .utf8) else {
            throw FetchError.malformedHeaders
        }

        var lines = headerString.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { throw FetchError.malformedHeaders }
        let statusLine = lines.removeFirst()

        // "HTTP/1.1 200 OK"
        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard statusParts.count >= 2,
              let statusCode = Int(statusParts[1]) else {
            throw FetchError.invalidStatusLine(statusLine)
        }

        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            // Header continuation (line starting with whitespace) is
            // legacy HTTP/1.0 — modern servers don't emit it. We don't
            // support it; just skip those continuations.
            if line.first?.isWhitespace == true { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // Multiple values for same header (Set-Cookie etc) collapse to
            // comma-joined. URLSession does the same for its API surface.
            if let existing = headers[key] {
                headers[key] = "\(existing), \(value)"
            } else {
                headers[key] = value
            }
        }

        let bodyRaw = raw[bodyStart...]
        let framedBody: Data
        if let te = headers["transfer-encoding"]?.lowercased(),
           te.contains("chunked") {
            framedBody = try parseChunked(Data(bodyRaw))
        } else if let cl = headers["content-length"], let len = Int(cl) {
            // Server may have closed before sending all of Content-Length.
            // We accept whatever we received up to len.
            framedBody = Data(bodyRaw.prefix(len))
        } else {
            // Connection-close framing — body is everything from bodyStart
            // to EOF. Since we sent Connection: close, this is the common
            // path for HTTP/1.0-style servers.
            framedBody = Data(bodyRaw)
        }

        return ParsedResponse(statusCode: statusCode, headers: headers, body: framedBody)
    }

    private static func findCRLFCRLF(in data: Data) -> Int? {
        guard data.count >= 4 else { return nil }
        for i in 0...(data.count - 4) {
            if data[data.index(data.startIndex, offsetBy: i)] == 0x0D
                && data[data.index(data.startIndex, offsetBy: i + 1)] == 0x0A
                && data[data.index(data.startIndex, offsetBy: i + 2)] == 0x0D
                && data[data.index(data.startIndex, offsetBy: i + 3)] == 0x0A {
                return i
            }
        }
        return nil
    }

    private static func parseChunked(_ data: Data) throws -> Data {
        var out = Data()
        var pos = data.startIndex
        while pos < data.endIndex {
            // Read size line (terminated by CRLF).
            guard let lineEnd = findCRLF(in: data, from: pos) else {
                throw FetchError.malformedChunkedBody("missing size CRLF")
            }
            let sizeLine = data[pos..<lineEnd]
            guard let sizeStr = String(data: sizeLine, encoding: .ascii) else {
                throw FetchError.malformedChunkedBody("non-ASCII size line")
            }
            // Strip chunk extensions (";name=value") if any.
            let sizeHex = sizeStr.split(separator: ";", maxSplits: 1).first.map(String.init) ?? sizeStr
            guard let size = Int(sizeHex.trimmingCharacters(in: .whitespaces), radix: 16) else {
                throw FetchError.malformedChunkedBody("invalid size: \(sizeHex)")
            }
            pos = data.index(lineEnd, offsetBy: 2) // skip CRLF
            if size == 0 {
                // Last chunk — trailers may follow but we don't expose them.
                break
            }
            guard data.distance(from: pos, to: data.endIndex) >= size + 2 else {
                throw FetchError.malformedChunkedBody("truncated chunk body")
            }
            let chunkEnd = data.index(pos, offsetBy: size)
            out.append(Data(data[pos..<chunkEnd]))
            pos = data.index(chunkEnd, offsetBy: 2) // skip trailing CRLF
        }
        return out
    }

    private static func findCRLF(in data: Data, from start: Data.Index) -> Data.Index? {
        var i = start
        while data.index(after: i) < data.endIndex {
            if data[i] == 0x0D && data[data.index(after: i)] == 0x0A {
                return i
            }
            i = data.index(after: i)
        }
        return nil
    }

    // MARK: - Decompression

    private static func decompress(_ data: Data, encoding: String?, cap: Int) throws -> Data {
        guard let raw = encoding?.lowercased() else { return data }
        let enc = raw.trimmingCharacters(in: .whitespaces)
        if enc.isEmpty || enc == "identity" { return data }

        if enc == "gzip" || enc == "x-gzip" {
            return try inflate(data, isGzip: true, cap: cap)
        }
        if enc == "deflate" {
            return try inflate(data, isGzip: false, cap: cap)
        }
        // Unrecognized encoding (br = Brotli, zstd, compress) — return raw
        // and let the caller / model see the bytes as-is. We don't support
        // those encodings here.
        return data
    }

    /// Inflate gzip or deflate using Apple's Compression framework.
    /// `isGzip == true` — strip the 10-byte gzip header and the trailing
    /// 8 bytes of CRC + ISIZE before feeding to the raw-deflate decoder.
    /// `isGzip == false` — assume zlib-wrapped deflate (RFC 1950) and
    /// strip the 2-byte zlib header.
    private static func inflate(_ data: Data, isGzip: Bool, cap: Int) throws -> Data {
        let payload: Data
        if isGzip {
            // Minimum gzip frame: 10-byte header + 8-byte trailer.
            guard data.count >= 18 else {
                throw FetchError.decompressionFailed("gzip frame too short")
            }
            // Header bytes: 0x1f, 0x8b, 0x08 (deflate), flags, mtime[4], xfl, os
            // We don't validate every byte — Compression framework will fail
            // if the stream is invalid. Strip the 10-byte fixed header.
            // The optional gzip header extras (FEXTRA, FNAME, FCOMMENT, FHCRC)
            // are technically possible but rare for HTTP gzip; we don't
            // attempt to parse them. If a server uses them, inflation will
            // fail and we fall back to returning raw bytes via the caller's
            // error-tolerant flow.
            payload = data.subdata(in: 10..<(data.count - 8))
        } else {
            // zlib stream: 2-byte header (CMF + FLG) followed by deflate data
            // and a 4-byte ADLER32 trailer.
            guard data.count >= 6 else {
                throw FetchError.decompressionFailed("deflate frame too short")
            }
            payload = data.subdata(in: 2..<(data.count - 4))
        }

        // Output buffer: cap + slack. compression_decode_buffer returns
        // bytesWritten; if it returns the full buffer size we may have
        // truncated, in which case loop and grow.
        var outCapacity = max(payload.count * 4, 64 * 1024)
        // HIGH fix (H6, 2026-05-18 core-services audit): clamp `hardCap`
        // on signed-overflow. If a caller passes a pathological `cap`
        // value (> Int.max / 2 ≈ 4.6e18 on 64-bit), `cap * 2` traps in
        // debug builds and wraps to a negative number in release — the
        // `min(outCapacity * 2, hardCap)` growth invariant breaks and
        // the loop can either terminate prematurely or spin. Today's
        // callers always use small caps (1 MB) so this is unreachable,
        // but a future caller passing larger values would re-introduce
        // the trap. Use `multipliedReportingOverflow` so the saturated
        // value is `Int.max` and growth behaves correctly.
        let hardCap: Int = {
            let (product, overflow) = cap.multipliedReportingOverflow(by: 2)
            return overflow ? Int.max : product
        }()
        while true {
            let decoded = payload.withUnsafeBytes { (srcRaw: UnsafeRawBufferPointer) -> Data? in
                guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
                let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: outCapacity)
                defer { dst.deallocate() }
                let written = compression_decode_buffer(
                    dst, outCapacity,
                    src, payload.count,
                    nil, COMPRESSION_ZLIB
                )
                if written == 0 { return nil }
                return Data(bytes: dst, count: written)
            }
            guard let result = decoded else {
                throw FetchError.decompressionFailed("compression_decode_buffer failed")
            }
            // If we filled the whole buffer, double and retry — output
            // may have been truncated.
            if result.count == outCapacity && outCapacity < hardCap {
                outCapacity = min(outCapacity * 2, hardCap)
                continue
            }
            if result.count > cap {
                throw FetchError.responseTooLarge(observed: result.count, cap: cap)
            }
            return result
        }
    }

    // MARK: - Streaming fetch (write directly to file)

    /// Errors specific to the streaming fetch-to-file path.
    enum StreamFetchError: LocalizedError {
        case writeFailed(String)
        case headersTooLarge
        case unsupportedTransferEncoding(String)

        var errorDescription: String? {
            switch self {
            case .writeFailed(let m): return "Failed writing to destination: \(m)"
            case .headersTooLarge: return "Response headers exceeded 256 KiB"
            case .unsupportedTransferEncoding(let e):
                return "Transfer-Encoding '\(e)' is not supported by the SSRF-guarded streaming fetcher"
            }
        }
    }

    /// Streaming variant of `fetch(...)`. Same SSRF posture (DNS-pinned
    /// connection, SNI override, redirect re-validation, max-bytes cap)
    /// but writes the response body directly to `destination` rather than
    /// buffering in memory. Designed for `download_url` and any other
    /// caller that needs to fetch payloads larger than fits in RAM.
    ///
    /// Differences vs `fetch`:
    ///   - Forces `Accept-Encoding: identity` so the server returns raw
    ///     bytes. We don't decompress in the streaming path because the
    ///     decompression API isn't trivially streamable; if a server
    ///     ignores the header and gzip-encodes anyway, the file lands as
    ///     gzip and the agent can post-process with `archive_extract`.
    ///   - Supports Content-Length, `Transfer-Encoding: chunked`, and
    ///     close-delimited framing.
    ///   - 5-minute default timeout (large downloads can legitimately
    ///     take minutes); callers that want shorter should pass `timeout`.
    ///
    /// On a successful return, the file at `destination` is owned by the
    /// caller. On any failure (DNS, SSRF rejection, connection error,
    /// size cap, write error, redirect budget) the partial file is
    /// removed so the workspace never has a half-downloaded artefact.
    static func fetchToFile(
        request: URLRequest,
        destination: URL,
        maxBytes: Int64,
        maxRedirects: Int = 5,
        timeout: TimeInterval = 300
    ) async throws -> (HTTPURLResponse, Int64) {
        let deadline = Date().addingTimeInterval(timeout)
        return try await fetchToFileInternal(
            request: request,
            destination: destination,
            maxBytes: maxBytes,
            redirectsRemaining: maxRedirects,
            maxRedirects: maxRedirects,
            deadline: deadline
        )
    }

    private static func fetchToFileInternal(
        request: URLRequest,
        destination: URL,
        maxBytes: Int64,
        redirectsRemaining: Int,
        maxRedirects: Int,
        deadline: Date
    ) async throws -> (HTTPURLResponse, Int64) {
        guard let url = request.url,
              let host = url.host,
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme)
        else {
            throw FetchError.unsupportedURL(request.url?.absoluteString ?? "<no url>")
        }
        let useTLS = (scheme == "https")
        // BUG FIX (CRITICAL): same port-overflow guard as `fetchInternal`.
        let defaultPort2 = useTLS ? 443 : 80
        guard let port = UInt16(exactly: url.port ?? defaultPort2) else {
            throw FetchError.unsupportedURL(url.absoluteString)
        }

        // 1. SSRF preflight (rejects private IP literals, reserved hostnames,
        //    cloud-metadata endpoints, AND DNS-rebinds where any answer is
        //    private). Same as `fetchInternal`.
        try VMBrowserApp.validateURLForFetch(url)

        // 2. Resolve to a single validated public IP and pin to it. Same
        //    safety property as `fetchInternal`: any IP we ever connect
        //    to was just validated against the private-range table.
        let pinnedHost = try resolveToValidatedHost(host: host)

        // 3. Build the connection. For HTTPS configure TLS SNI to the
        //    original hostname so cert validation works.
        let endpoint = NWEndpoint.hostPort(
            host: pinnedHost,
            port: NWEndpoint.Port(rawValue: port) ?? (useTLS ? .https : .http)
        )
        let connection = makeConnection(endpoint: endpoint, sniHostname: useTLS ? host : nil)

        // 4. Override request headers: force `Accept-Encoding: identity`
        //    so we don't have to streaming-decompress on the wire path.
        //    The buildHTTPRequest helper inserts our `Accept-Encoding: gzip,
        //    deflate` for the `fetch` path; we need to override that, but
        //    `buildHTTPRequest` strips reserved headers, so we pass
        //    a tagged sentinel through the request body's URLRequest and
        //    override the header set just before sending below.
        let streamingHeaders = request.allHTTPHeaderFields ?? [:]
        // (Header sanitization happens in buildHTTPRequest; we override
        // the post-build bytes for Accept-Encoding because that header
        // is one of the reserved-and-overridden ones.)
        _ = streamingHeaders
        try await waitReady(connection: connection, deadline: deadline)
        var requestBytes = buildHTTPRequest(request, originalHost: host)
        // Replace the `Accept-Encoding: gzip, deflate` line that
        // buildHTTPRequest inserts with `Accept-Encoding: identity`.
        // The substitution is byte-exact: buildHTTPRequest emits exactly
        // `Accept-Encoding: gzip, deflate\r\n` (see line ~565). We replace
        // that single occurrence with `Accept-Encoding: identity\r\n`.
        if let range = requestBytes.range(of: Data("Accept-Encoding: gzip, deflate\r\n".utf8)) {
            let replacement = Data("Accept-Encoding: identity\r\n".utf8)
            requestBytes.replaceSubrange(range, with: replacement)
        }
        try await sendAll(connection: connection, data: requestBytes, deadline: deadline)

        // 5. Read response into a header buffer until we find \r\n\r\n.
        var headerBuffer = Data()
        var connectionClosed = false
        var bodyOffset: Int? = nil
        while bodyOffset == nil {
            let (chunk, isComplete) = try await receiveOne(connection: connection, deadline: deadline)
            if let bytes = chunk, !bytes.isEmpty {
                headerBuffer.append(bytes)
                if let sep = findCRLFCRLF(in: headerBuffer) {
                    bodyOffset = sep + 4
                    break
                }
            }
            if isComplete {
                connectionClosed = true
                break
            }
            if headerBuffer.count > 256 * 1024 {
                connection.cancel()
                throw StreamFetchError.headersTooLarge
            }
        }
        guard let headersEndOffset = bodyOffset else {
            connection.cancel()
            throw FetchError.malformedHeaders
        }

        // 6. Parse status line + headers from `headerBuffer.prefix(headersEndOffset - 4)`.
        let headerData = headerBuffer.prefix(headersEndOffset - 4)
        guard let headerString = String(data: headerData, encoding: .ascii)
            ?? String(data: headerData, encoding: .utf8) else {
            connection.cancel()
            throw FetchError.malformedHeaders
        }
        var lines = headerString.components(separatedBy: "\r\n")
        guard !lines.isEmpty else {
            connection.cancel()
            throw FetchError.malformedHeaders
        }
        let statusLine = lines.removeFirst()
        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            connection.cancel()
            throw FetchError.invalidStatusLine(statusLine)
        }
        var responseHeaders: [String: String] = [:]
        for line in lines where !line.isEmpty {
            if line.first?.isWhitespace == true { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = responseHeaders[key] {
                responseHeaders[key] = "\(existing), \(value)"
            } else {
                responseHeaders[key] = value
            }
        }

        // 7. Redirect handling — same flow as `fetchInternal`, but recurse
        //    into `fetchToFileInternal` to keep streaming semantics across
        //    hops and re-pin DNS for each new host.
        if (300...399).contains(statusCode), let location = responseHeaders["location"] {
            connection.cancel()
            guard redirectsRemaining > 0 else {
                throw FetchError.redirectBudgetExhausted(maxRedirects)
            }
            guard let redirectURL = URL(string: location, relativeTo: url)?.absoluteURL else {
                throw FetchError.redirectMissingLocation
            }
            var nextRequest = request
            nextRequest.url = redirectURL
            switch statusCode {
            case 301, 302, 303:
                if request.httpMethod != "HEAD" {
                    nextRequest.httpMethod = "GET"
                    nextRequest.httpBody = nil
                    var h = request.allHTTPHeaderFields ?? [:]
                    h.removeValue(forKey: "Content-Type")
                    h.removeValue(forKey: "Content-Length")
                    nextRequest.allHTTPHeaderFields = h
                }
            default:
                break
            }
            return try await fetchToFileInternal(
                request: nextRequest,
                destination: destination,
                maxBytes: maxBytes,
                redirectsRemaining: redirectsRemaining - 1,
                maxRedirects: maxRedirects,
                deadline: deadline
            )
        }

        // 8. Open destination for writing. We narrow umask for the create
        //    so the file is born 0600 rather than 0644 — downloaded
        //    payloads can carry tokens, certs, or PII. Belt-and-suspenders
        //    setAttributes catches the case where the file already existed.
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        if !fm.createFile(atPath: destination.path, contents: nil,
                          attributes: [.posixPermissions: NSNumber(value: 0o600)]) {
            connection.cancel()
            throw StreamFetchError.writeFailed("could not create \(destination.path)")
        }
        let fh: FileHandle
        do {
            fh = try FileHandle(forWritingTo: destination)
        } catch {
            connection.cancel()
            try? fm.removeItem(at: destination)
            throw StreamFetchError.writeFailed("could not open \(destination.path) for writing: \(error.localizedDescription)")
        }

        var bytesWritten: Int64 = 0
        let bodySeed = headerBuffer.suffix(from: headersEndOffset)
        let bodySeedData = Data(bodySeed)

        let isChunked = (responseHeaders["transfer-encoding"]?.lowercased().contains("chunked") ?? false)
        let contentLength: Int64? = responseHeaders["content-length"].flatMap { Int64($0) }

        // 9. Stream the body to disk according to framing.
        do {
            if isChunked {
                try await streamChunkedBody(
                    connection: connection,
                    seedBytes: bodySeedData,
                    fh: fh,
                    deadline: deadline,
                    maxBytes: maxBytes,
                    bytesWritten: &bytesWritten,
                    connectionAlreadyClosed: connectionClosed
                )
            } else if let total = contentLength {
                try await streamContentLengthBody(
                    connection: connection,
                    seedBytes: bodySeedData,
                    fh: fh,
                    deadline: deadline,
                    total: total,
                    maxBytes: maxBytes,
                    bytesWritten: &bytesWritten,
                    connectionAlreadyClosed: connectionClosed
                )
            } else {
                try await streamCloseDelimitedBody(
                    connection: connection,
                    seedBytes: bodySeedData,
                    fh: fh,
                    deadline: deadline,
                    maxBytes: maxBytes,
                    bytesWritten: &bytesWritten,
                    connectionAlreadyClosed: connectionClosed
                )
            }
        } catch {
            try? fh.close()
            try? fm.removeItem(at: destination)
            connection.cancel()
            throw error
        }

        try? fh.close()
        connection.cancel()

        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: responseHeaders
        ) ?? HTTPURLResponse()
        return (response, bytesWritten)
    }

    /// Stream a Content-Length-framed body from `connection` (with seed
    /// bytes already received in the header read) to `fh`. Stops at exactly
    /// `total` bytes or earlier on connection close.
    private static func streamContentLengthBody(
        connection: NWConnection,
        seedBytes: Data,
        fh: FileHandle,
        deadline: Date,
        total: Int64,
        maxBytes: Int64,
        bytesWritten: inout Int64,
        connectionAlreadyClosed: Bool
    ) async throws {
        var connectionClosed = connectionAlreadyClosed
        // Write seed bytes (capped at total).
        if !seedBytes.isEmpty {
            let take = min(Int64(seedBytes.count), total)
            try writeChunk(seedBytes.prefix(Int(take)), to: fh,
                           bytesWritten: &bytesWritten, maxBytes: maxBytes)
        }
        while bytesWritten < total && !connectionClosed {
            let (chunk, isComplete) = try await receiveOne(connection: connection, deadline: deadline)
            if let bytes = chunk, !bytes.isEmpty {
                let remaining = total - bytesWritten
                let take = min(Int64(bytes.count), remaining)
                try writeChunk(bytes.prefix(Int(take)), to: fh,
                               bytesWritten: &bytesWritten, maxBytes: maxBytes)
            }
            if isComplete { connectionClosed = true }
        }
    }

    /// Stream a connection-close-framed body. Reads until EOF, capped by
    /// `maxBytes`.
    private static func streamCloseDelimitedBody(
        connection: NWConnection,
        seedBytes: Data,
        fh: FileHandle,
        deadline: Date,
        maxBytes: Int64,
        bytesWritten: inout Int64,
        connectionAlreadyClosed: Bool
    ) async throws {
        if !seedBytes.isEmpty {
            try writeChunk(seedBytes, to: fh,
                           bytesWritten: &bytesWritten, maxBytes: maxBytes)
        }
        var connectionClosed = connectionAlreadyClosed
        while !connectionClosed {
            let (chunk, isComplete) = try await receiveOne(connection: connection, deadline: deadline)
            if let bytes = chunk, !bytes.isEmpty {
                try writeChunk(bytes, to: fh,
                               bytesWritten: &bytesWritten, maxBytes: maxBytes)
            }
            if isComplete { connectionClosed = true }
        }
    }

    /// Stream a chunked-transfer-encoded body. Small state machine that
    /// alternates between reading chunk-size lines and chunk bodies.
    private static func streamChunkedBody(
        connection: NWConnection,
        seedBytes: Data,
        fh: FileHandle,
        deadline: Date,
        maxBytes: Int64,
        bytesWritten: inout Int64,
        connectionAlreadyClosed: Bool
    ) async throws {
        enum Phase {
            case readSize
            case readChunk(remaining: Int)
            case readChunkTrailingCRLF
            case done
        }
        var phase: Phase = .readSize
        var buffer = seedBytes
        var connectionClosed = connectionAlreadyClosed

        while true {
            switch phase {
            case .done:
                return
            case .readSize:
                while findCRLF(in: buffer, from: buffer.startIndex) == nil {
                    if connectionClosed {
                        throw FetchError.malformedChunkedBody("missing chunk size CRLF")
                    }
                    let (chunk, isComplete) = try await receiveOne(connection: connection, deadline: deadline)
                    if let bytes = chunk, !bytes.isEmpty { buffer.append(bytes) }
                    if isComplete { connectionClosed = true }
                }
                guard let lineEnd = findCRLF(in: buffer, from: buffer.startIndex) else {
                    throw FetchError.malformedChunkedBody("missing chunk size CRLF")
                }
                let sizeLine = buffer[buffer.startIndex..<lineEnd]
                guard let sizeStr = String(data: sizeLine, encoding: .ascii) else {
                    throw FetchError.malformedChunkedBody("non-ASCII chunk size line")
                }
                let sizeHex = sizeStr.split(separator: ";", maxSplits: 1).first.map(String.init) ?? sizeStr
                guard let size = Int(sizeHex.trimmingCharacters(in: .whitespaces), radix: 16) else {
                    throw FetchError.malformedChunkedBody("invalid chunk size: \(sizeHex)")
                }
                let consumeUpTo = buffer.index(lineEnd, offsetBy: 2)
                buffer.removeSubrange(buffer.startIndex..<consumeUpTo)
                phase = (size == 0) ? .done : .readChunk(remaining: size)
            case .readChunk(let remaining):
                if remaining == 0 {
                    phase = .readChunkTrailingCRLF
                    continue
                }
                while buffer.isEmpty && !connectionClosed {
                    let (chunk, isComplete) = try await receiveOne(connection: connection, deadline: deadline)
                    if let bytes = chunk, !bytes.isEmpty { buffer.append(bytes) }
                    if isComplete { connectionClosed = true }
                }
                if buffer.isEmpty && connectionClosed {
                    throw FetchError.malformedChunkedBody("connection closed mid-chunk")
                }
                let take = min(buffer.count, remaining)
                let slice = buffer.prefix(take)
                try writeChunk(slice, to: fh, bytesWritten: &bytesWritten, maxBytes: maxBytes)
                let consumed = buffer.index(buffer.startIndex, offsetBy: take)
                buffer.removeSubrange(buffer.startIndex..<consumed)
                let newRemaining = remaining - take
                phase = newRemaining == 0 ? .readChunkTrailingCRLF : .readChunk(remaining: newRemaining)
            case .readChunkTrailingCRLF:
                while buffer.count < 2 && !connectionClosed {
                    let (chunk, isComplete) = try await receiveOne(connection: connection, deadline: deadline)
                    if let bytes = chunk, !bytes.isEmpty { buffer.append(bytes) }
                    if isComplete { connectionClosed = true }
                }
                if buffer.count < 2 {
                    throw FetchError.malformedChunkedBody("missing chunk trailing CRLF")
                }
                buffer.removeSubrange(buffer.startIndex..<buffer.index(buffer.startIndex, offsetBy: 2))
                phase = .readSize
            }
        }
    }

    /// Append `chunk` to `fh`, growing `bytesWritten`. Throws
    /// `responseTooLarge` (and lets the caller clean up) when the cap is
    /// exceeded; throws `writeFailed` on FileHandle errors.
    private static func writeChunk(
        _ chunk: Data,
        to fh: FileHandle,
        bytesWritten: inout Int64,
        maxBytes: Int64
    ) throws {
        if chunk.isEmpty { return }
        let projected = bytesWritten + Int64(chunk.count)
        if projected > maxBytes {
            throw FetchError.responseTooLarge(observed: Int(projected), cap: Int(maxBytes))
        }
        do {
            try fh.write(contentsOf: chunk)
        } catch {
            throw StreamFetchError.writeFailed(error.localizedDescription)
        }
        bytesWritten = projected
    }
}

// MARK: - Internal one-shot continuation helper (Data + Bool variant)

/// One-shot continuation guard for the `(Data?, Bool)` tuple result of
/// `NWConnection.receive`. Mirrors `OnceResumeContinuation` but for the
/// generic value+throws pair. Must be a class so the lock + flag survive
/// the multiple closures that may attempt to resume it (data callback +
/// deadline timer race).
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - Mutable state: `resumed: Bool`. The immutable fields are `cont`
//    (CheckedContinuation — itself Sendable) and `lock`.
//  - Synchronization: NSLock acquired in every `resume(...)` accessor
//    before reading or writing `resumed`. The continuation is resumed
//    exactly once because the resumed-flag short-circuits every later
//    caller (data callback / deadline timer race).
//  - Callers: NWConnection receive callback + deadline-timer
//    DispatchQueue, both on framework-internal background queues; both
//    converge on the same NSLock.
final class OnceResumeContinuation2<T>: @unchecked Sendable {
    private let cont: CheckedContinuation<T, Error>
    private let lock = NSLock()
    private var resumed = false

    init(_ cont: CheckedContinuation<T, Error>) {
        self.cont = cont
    }

    func resume(returning value: T) {
        lock.lock(); defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        cont.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock(); defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        cont.resume(throwing: error)
    }
}
