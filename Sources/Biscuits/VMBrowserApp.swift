import Foundation

/// Browser app — real web browsing with structured content extraction.
/// Makes actual HTTP requests, maintains cookies across pages, extracts readable text with links.
@MainActor
final class VMBrowserApp: VMApp, ObservableObject {
    let descriptor = VMAppRegistry.descriptor(for: "browser") ?? VMAppDescriptor(
        id: "browser", name: "Browser", systemImage: "globe",
        colorHex: "#60A5FA", category: .productivity,
        isBuiltIn: true, isInstalled: true
    )
    let vmState: VMState

    @Published var currentURL: String = ""
    @Published var currentTitle: String = "New Tab"
    @Published var currentContent: String = ""
    @Published var history: [BrowserHistoryEntry] = []
    @Published var isLoading = false

    struct BrowserHistoryEntry: Identifiable, Codable, Equatable {
        let id: UUID; let url: String; let title: String; let timestamp: Date
        init(id: UUID = UUID(), url: String, title: String, timestamp: Date = Date()) {
            self.id = id; self.url = url; self.title = title; self.timestamp = timestamp
        }
    }

    var webSearch: WebSearchTool?

    /// Dedicated ephemeral cookie storage for the browser subsystem. Using an
    /// ephemeral configuration instead of `HTTPCookieStorage.shared` prevents
    /// cookies set by sites the agent browses from leaking to unrelated HTTP
    /// subsystems (custom tool bridge, web search, OAuth manager) that share
    /// the process-wide cookie jar.
    private lazy var browserSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    /// Parsed data from the last fetched page.
    private var lastPageData = ParsedPage()

    /// Per-history-entry cache of page data so `browser_back` can restore
    /// content instead of leaving stale data from the navigated-away page.
    private var pageDataCache: [UUID: ParsedPage] = [:]

    init(vmState: VMState) { self.vmState = vmState }

    func readableState() -> String {
        "Browser at: \(currentURL.isEmpty ? "(no page)" : currentURL)\nTitle: \(currentTitle)\nContent preview: \(String(currentContent.prefix(500)))"
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] {
        ["browser_navigate", "browser_search", "browser_read_page", "browser_extract_links",
         "browser_fetch", "browser_history", "browser_back"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "browser_navigate",
                description: "Navigate to a URL and load the page. Uses a real browser user-agent and maintains cookies across requests. Returns a summary with page title, word count, and link count. Use browser_read_page to read the full content.",
                schema: h.schema(properties: [
                    "url": h.stringProp("Full URL to open (http or https)")
                ], required: ["url"]), format: format),

            h.tool(name: "browser_search",
                description: "Search the web. Returns top results with titles, URLs, and snippets. Works out of the box — no API key needed.",
                schema: h.schema(properties: [
                    "query": h.stringProp("Search query")
                ], required: ["query"]), format: format),

            h.tool(name: "browser_read_page",
                description: "Read the current page content as clean, structured text. Headings are preserved with # markers. Returns the main readable content stripped of navigation, ads, and scripts.",
                schema: h.schema(properties: [
                    "max_length": h.intProp("Max characters to return (default: 12000)"),
                    "section": h.stringProp("Optional: 'metadata' for page meta info, 'headings' for outline only, 'full' for everything (default)")
                ]), format: format),

            h.tool(name: "browser_extract_links",
                description: "Extract all links from the current page. Returns link text and URLs. Useful for finding pages to navigate to next.",
                schema: h.schema(properties: [
                    "filter": h.stringProp("Optional text filter — only return links containing this text in the link text or URL"),
                    "max_links": h.intProp("Maximum number of links to return (default: 50)")
                ]), format: format),

            h.tool(name: "browser_fetch",
                description: "Fetch a URL with custom options. Use this when browser_navigate fails due to blocking, or when you need to send custom headers. Returns the raw text content.",
                schema: h.schema(properties: [
                    "url": h.stringProp("URL to fetch"),
                    "headers": h.stringProp("Optional JSON object of custom headers, e.g. '{\"Accept\": \"text/html\"}'"),
                    "method": h.stringProp("HTTP method: GET (default), POST, PUT"),
                    "body": h.stringProp("Request body for POST/PUT requests")
                ], required: ["url"]), format: format),

            h.tool(name: "browser_history",
                description: "List recent browser history with URLs and titles",
                schema: h.schema(properties: [:]), format: format),

            h.tool(name: "browser_back",
                description: "Go back to the previous page in history",
                schema: h.schema(properties: [:]), format: format),
        ]
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        switch call.name {
        case "browser_navigate": return await executeNavigate(call)
        case "browser_search": return await executeSearch(call)
        case "browser_read_page": return await executeReadPage(call)
        case "browser_extract_links": return await executeExtractLinks(call)
        case "browser_fetch": return await executeFetch(call)
        case "browser_history": return executeHistory(call)
        case "browser_back": return executeBack(call)
        default:
            return ToolResultPayload(toolCallID: call.id, content: "Unknown browser tool", isError: true)
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "browser_navigate": return "Open \(call.arguments["url"]?.stringValue ?? "URL")"
        case "browser_search": return "Search: \(call.arguments["query"]?.stringValue ?? "")"
        case "browser_read_page": return "Read page content"
        case "browser_extract_links": return "Extract links from page"
        case "browser_fetch": return "Fetch \(call.arguments["url"]?.stringValue ?? "URL")"
        default: return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool { true }

    // MARK: - Tool Implementations

    private func executeNavigate(_ call: ToolCall) async -> ToolResultPayload {
        guard let urlString = call.arguments["url"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Error: Missing url", isError: true)
        }
        guard let url = URL(string: urlString) else {
            return ToolResultPayload(toolCallID: call.id, content: "Error: Invalid URL", isError: true)
        }
        do {
            try Self.validateURLForFetch(url)
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Error: \(error.localizedDescription)", isError: true)
        }

        vmState.updateAgentStatus(.searching, task: "Loading \(url.host ?? urlString)", appID: "browser")
        vmState.openWindow(appID: "browser", title: urlString)
        currentURL = urlString; isLoading = true

        do {
            var request = URLRequest(url: url)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
            request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")

            let (data, response) = try await browserSession.data(for: request)
            isLoading = false

            let finalURL = (response as? HTTPURLResponse)?.url ?? url
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

            guard (200..<400).contains(statusCode) else {
                let body = String(data: data, encoding: .utf8) ?? ""
                return ToolResultPayload(toolCallID: call.id,
                    content: "HTTP \(statusCode) error loading \(urlString).\n\(String(body.prefix(500)))", isError: true)
            }

            let html = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
                ?? ""

            lastPageData = Self.parseHTML(html, baseURL: finalURL)
            currentTitle = lastPageData.title
            currentContent = lastPageData.readableText
            currentURL = finalURL.absoluteString
            let entry = BrowserHistoryEntry(url: currentURL, title: currentTitle)
            history.append(entry)
            pageDataCache[entry.id] = lastPageData

            let wordCount = currentContent.split(separator: " ").count
            let linkCount = lastPageData.links.count
            var summary = "Loaded: \(currentTitle)\nURL: \(currentURL)\n"
            summary += "Content: ~\(wordCount) words, \(linkCount) links found\n"
            if let desc = lastPageData.metaDescription {
                summary += "Description: \(desc)\n"
            }
            summary += "\nUse browser_read_page to read the content, or browser_extract_links to see links."
            return ToolResultPayload(toolCallID: call.id, content: summary)
        } catch {
            isLoading = false; currentContent = ""
            return ToolResultPayload(toolCallID: call.id,
                content: "Failed to load \(urlString): \(error.localizedDescription)\n\nTip: Try browser_fetch with custom headers, or use linux_net_curl from the VM.", isError: true)
        }
    }

    private func executeSearch(_ call: ToolCall) async -> ToolResultPayload {
        guard let q = call.arguments["query"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Error: Missing query", isError: true)
        }
        vmState.updateAgentStatus(.searching, task: "Searching: \(q)", appID: "browser")
        vmState.openWindow(appID: "browser", title: "Search: \(q)")
        currentTitle = "Search: \(q)"
        currentURL = "search:\(q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? q)"

        // Try the configured search provider first
        if let searcher = webSearch {
            let input = AgentToolInput(toolName: "web_search", parameters: ["query": .string(q)], context: .empty)
            let output = await searcher.executeStandard(input)
            if output.success {
                let resultText = output.data.asText
                currentContent = resultText
                return ToolResultPayload(toolCallID: call.id, content: resultText)
            }
            // If configured provider failed (e.g. no API key), fall through to DuckDuckGo
        }

        // DuckDuckGo fallback — always works, no API key needed
        do {
            let results = try await searchDuckDuckGo(query: q, maxResults: 8)
            if results.isEmpty {
                currentContent = "No results found for '\(q)'."
                return ToolResultPayload(toolCallID: call.id, content: currentContent)
            }
            var output = "Search results for '\(q)':\n\n"
            for (i, r) in results.enumerated() {
                output += "\(i + 1). \(r.title)\n   URL: \(r.url)\n   \(r.snippet)\n\n"
            }
            output += "Use browser_navigate to visit any of these URLs for full content."
            currentContent = output
            return ToolResultPayload(toolCallID: call.id, content: output)
        } catch {
            let msg = "Search failed: \(error.localizedDescription)\n\nTip: Try browser_navigate to go directly to a URL."
            currentContent = msg
            return ToolResultPayload(toolCallID: call.id, content: msg, isError: true)
        }
    }

    /// DuckDuckGo HTML search — free, no API key required.
    private func searchDuckDuckGo(query: String, maxResults: Int) async throws -> [SearchResult] {
        let url = URL(string: "https://html.duckduckgo.com/html/")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        request.httpBody = "q=\(encoded)".data(using: .utf8)
        request.timeoutInterval = 15

        let (data, _) = try await browserSession.data(for: request)
        let html = String(data: data, encoding: .utf8) ?? ""
        return WebSearchTool.parseDuckDuckGoResults(html: html, maxResults: maxResults)
    }

    private func executeReadPage(_ call: ToolCall) async -> ToolResultPayload {
        guard !currentContent.isEmpty else {
            return ToolResultPayload(toolCallID: call.id,
                content: "No page loaded. Use browser_navigate or browser_search first.")
        }

        let maxLength = call.arguments["max_length"]?.intValue ?? 12000
        let section = call.arguments["section"]?.stringValue ?? "full"

        switch section {
        case "metadata":
            var meta = "# \(lastPageData.title)\n"
            meta += "URL: \(currentURL)\n"
            if let desc = lastPageData.metaDescription { meta += "Description: \(desc)\n" }
            if let author = lastPageData.metaAuthor { meta += "Author: \(author)\n" }
            if let date = lastPageData.metaDate { meta += "Date: \(date)\n" }
            meta += "Links: \(lastPageData.links.count)\n"
            meta += "Word count: ~\(currentContent.split(separator: " ").count)\n"
            return ToolResultPayload(toolCallID: call.id, content: meta)

        case "headings":
            let headings = lastPageData.headings.map { $0 }.joined(separator: "\n")
            return ToolResultPayload(toolCallID: call.id,
                content: headings.isEmpty ? "No headings found on this page." : "# Page Outline\n\n\(headings)")

        default: // "full"
            let content = String(currentContent.prefix(maxLength))
            let truncated = currentContent.count > maxLength
            var result = "# \(lastPageData.title)\n\n\(content)"
            if truncated {
                result += "\n\n[Content truncated at \(maxLength) chars. Use max_length parameter for more.]"
            }
            return ToolResultPayload(toolCallID: call.id, content: result)
        }
    }

    private func executeExtractLinks(_ call: ToolCall) async -> ToolResultPayload {
        guard !lastPageData.links.isEmpty else {
            return ToolResultPayload(toolCallID: call.id,
                content: currentURL.isEmpty ? "No page loaded. Use browser_navigate first." : "No links found on the current page.")
        }

        let maxLinks = call.arguments["max_links"]?.intValue ?? 50
        let filter = call.arguments["filter"]?.stringValue?.lowercased()

        var links = lastPageData.links
        if let filter, !filter.isEmpty {
            links = links.filter {
                $0.text.lowercased().contains(filter) || $0.url.lowercased().contains(filter)
            }
        }

        let limited = Array(links.prefix(maxLinks))
        if limited.isEmpty {
            return ToolResultPayload(toolCallID: call.id,
                content: "No links found matching '\(filter ?? "")'.")
        }

        var output = "Found \(links.count) links"
        if links.count > maxLinks { output += " (showing first \(maxLinks))" }
        output += ":\n\n"
        for (i, link) in limited.enumerated() {
            let text = link.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                output += "\(i + 1). \(link.url)\n"
            } else {
                output += "\(i + 1). [\(text)](\(link.url))\n"
            }
        }
        return ToolResultPayload(toolCallID: call.id, content: output)
    }

    private func executeFetch(_ call: ToolCall) async -> ToolResultPayload {
        guard let urlString = call.arguments["url"]?.stringValue,
              let url = URL(string: urlString) else {
            return ToolResultPayload(toolCallID: call.id, content: "Error: Missing or invalid url", isError: true)
        }
        do {
            try Self.validateURLForFetch(url)
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Error: \(error.localizedDescription)", isError: true)
        }

        var request = URLRequest(url: url)

        // HIGH-04: Allowlist HTTP methods to prevent TRACE/CONNECT abuse.
        let allowedMethods: Set<String> = ["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"]
        let requestedMethod = (call.arguments["method"]?.stringValue ?? "GET").uppercased()
        guard allowedMethods.contains(requestedMethod) else {
            return ToolResultPayload(toolCallID: call.id,
                content: "Error: HTTP method '\(requestedMethod)' is not allowed. Use one of: \(allowedMethods.sorted().joined(separator: ", "))", isError: true)
        }
        request.httpMethod = requestedMethod
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        // MEDIUM-14: Block security-sensitive headers that could enable
        // credential theft or request smuggling.
        let blockedHeaders: Set<String> = [
            "host", "cookie", "authorization", "proxy-authorization",
            "content-length", "transfer-encoding", "connection",
            "set-cookie", "cookie2", "set-cookie2"
        ]

        // Apply custom headers (filtering out blocked ones)
        if let headersJSON = call.arguments["headers"]?.stringValue,
           let headersData = headersJSON.data(using: .utf8),
           let headers = try? JSONSerialization.jsonObject(with: headersData) as? [String: String] {
            for (key, value) in headers {
                if blockedHeaders.contains(key.lowercased()) {
                    BiscuitsLog.vm.warning("browser_fetch: blocked sensitive header '\(key)'")
                    continue
                }
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        // Apply body
        if let body = call.arguments["body"]?.stringValue {
            request.httpBody = body.data(using: .utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }

        vmState.updateAgentStatus(.searching, task: "Fetching \(url.host ?? urlString)", appID: "browser")

        do {
            let (data, response) = try await browserSession.data(for: request)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""

            // For HTML responses, parse and extract readable text
            if contentType.contains("text/html") || contentType.contains("xhtml") {
                let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
                let parsed = Self.parseHTML(html, baseURL: url)
                lastPageData = parsed
                currentURL = urlString
                currentTitle = parsed.title
                currentContent = parsed.readableText
                let wordCount = currentContent.split(separator: " ").count
                return ToolResultPayload(toolCallID: call.id,
                    content: "HTTP \(statusCode) — \(parsed.title)\n~\(wordCount) words, \(parsed.links.count) links\n\nUse browser_read_page to read content.")
            }

            // For other content types, return raw text
            let text = String(data: data, encoding: .utf8) ?? "[Binary content: \(data.count) bytes, type: \(contentType)]"
            return ToolResultPayload(toolCallID: call.id,
                content: "HTTP \(statusCode)\nContent-Type: \(contentType)\n\n\(String(text.prefix(15000)))")
        } catch {
            return ToolResultPayload(toolCallID: call.id,
                content: "Fetch failed: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeHistory(_ call: ToolCall) -> ToolResultPayload {
        let list = history.suffix(20).map { "\($0.title) — \($0.url)" }.joined(separator: "\n")
        return ToolResultPayload(toolCallID: call.id, content: list.isEmpty ? "No history." : list)
    }

    private func executeBack(_ call: ToolCall) -> ToolResultPayload {
        guard history.count >= 2 else {
            return ToolResultPayload(toolCallID: call.id, content: "No previous page.")
        }
        let removed = history.removeLast()
        pageDataCache.removeValue(forKey: removed.id)
        guard let prev = history.last else {
            return ToolResultPayload(toolCallID: call.id, content: "No previous page.")
        }
        currentURL = prev.url; currentTitle = prev.title
        // Restore cached page data so browser_read_page returns the correct content.
        if let cachedData = pageDataCache[prev.id] {
            lastPageData = cachedData
            currentContent = cachedData.readableText
        } else {
            // No cached data available — clear content to avoid showing stale data.
            currentContent = ""
            lastPageData = ParsedPage()
        }
        return ToolResultPayload(toolCallID: call.id, content: "Back to: \(prev.title)\nUse browser_read_page to read the content.")
    }

    // MARK: - Real Browser User-Agent

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    // MARK: - SSRF Protection

    enum BrowserURLError: LocalizedError {
        case schemeNotAllowed(String)
        case hostBlocked(String)
        case privateIPBlocked(String)

        var errorDescription: String? {
            switch self {
            case .schemeNotAllowed(let s): return "URL scheme '\(s)' is not allowed — only http and https are supported"
            case .hostBlocked(let h): return "Access to '\(h)' is blocked for security"
            case .privateIPBlocked(let ip): return "Access to private/internal IP '\(ip)' is blocked for security"
            }
        }
    }

    static func validateURLForFetch(_ url: URL) throws {
        // 1. Scheme must be http or https
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            throw BrowserURLError.schemeNotAllowed(url.scheme ?? "none")
        }

        // 2. Must have a host
        guard let host = url.host?.lowercased() else {
            throw BrowserURLError.hostBlocked("(no host)")
        }

        // 3. Block localhost variants (including IPv6 forms)
        let localhostNames: Set<String> = [
            "localhost", "127.0.0.1", "0.0.0.0",
            "[::1]", "::1", "[::ffff:127.0.0.1]", "::ffff:127.0.0.1",
            "[0:0:0:0:0:0:0:1]", "0:0:0:0:0:0:0:1",
            "[::ffff:0:127.0.0.1]",
        ]
        if localhostNames.contains(host) {
            throw BrowserURLError.hostBlocked(host)
        }

        // 3b. Block any host that looks like an IPv6 address with loopback
        // or private range (fe80::, fc00::, fd00::, ::1, etc.)
        let strippedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if strippedHost.contains(":") {
            // This is an IPv6 address
            try validateIPv6NotPrivate(strippedHost)
        }

        // 4. Check for private/reserved IPv4 ranges — handles standard
        // dotted-decimal, decimal notation, and octal notation.
        try validateIPv4NotPrivate(host)

        // 5. Block known cloud metadata hostnames and endpoints.
        // Covers AWS (IMDSv1/v2), GCP (metadata server), Azure (IMDS), and
        // DigitalOcean/Alibaba/Oracle metadata services. Also blocks the
        // metadata IP in its various forms (dotted-decimal is caught by
        // step 4's link-local check; the hostnames are caught here).
        let metadataHosts: Set<String> = [
            // AWS / GCP / Azure / DigitalOcean shared metadata IP
            // (also caught by the 169.254/16 link-local range in step 4,
            // listed here for defense-in-depth)
            "169.254.169.254",
            // GCP metadata hostnames
            "metadata.google.internal", "metadata.google", "metadata",
            // Azure Instance Metadata Service hostname
            "metadata.azure.internal",
            // Kubernetes internal services (service account token endpoint)
            "kubernetes.default.svc",
            "kubernetes.default.svc.cluster.local",
            // Docker bridge gateway (common in container-escape scenarios)
            "host.docker.internal",
            "gateway.docker.internal",
        ]
        if metadataHosts.contains(host) {
            throw BrowserURLError.hostBlocked(host)
        }

        // 5b. Block metadata access via URL path patterns regardless of host.
        // GCP v1beta1/v1 and Azure metadata API paths use well-known prefixes.
        let path = url.path.lowercased()
        let metadataPaths = [
            "/computemetadata/", "/metadata/instance",
            "/latest/meta-data", "/latest/user-data", "/latest/api/token",
            "/openstack/", "/opc/v1/", "/opc/v2/"
        ]
        if metadataPaths.contains(where: { path.hasPrefix($0) }) {
            throw BrowserURLError.hostBlocked("\(host)\(url.path)")
        }

        // 6. DNS rebinding defense: resolve the hostname and check the
        // resolved IP address against private ranges. This catches cases
        // where a DNS record initially points to a public IP but a later
        // resolution points to 127.0.0.1.
        try validateResolvedIPNotPrivate(host)
    }

    /// Check if an IPv4 address (in any notation) is private/reserved.
    /// Handles: dotted-decimal, decimal (e.g., 2130706433 = 127.0.0.1),
    /// and octal (e.g., 0177.0.0.1 = 127.0.0.1).
    private static func validateIPv4NotPrivate(_ host: String) throws {
        // Standard dotted-decimal check
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        if octets.count == 4 {
            try checkIPv4Octets(octets, host: host)
            return
        }

        // Decimal IP notation: a single integer representing the full 32-bit address
        // e.g., 2130706433 = 127.0.0.1
        if let decimalIP = UInt32(host) {
            let a = UInt8((decimalIP >> 24) & 0xFF)
            let b = UInt8((decimalIP >> 16) & 0xFF)
            try checkIPv4Octets([a, b, UInt8((decimalIP >> 8) & 0xFF), UInt8(decimalIP & 0xFF)], host: host)
            return
        }

        // Octal notation: each octet prefixed with 0 (e.g., 0177.0.0.1)
        let parts = host.split(separator: ".")
        if parts.count == 4 {
            let octalOctets = parts.compactMap { part -> UInt8? in
                let s = String(part)
                if s.hasPrefix("0") && s.count > 1 && !s.hasPrefix("0x") {
                    // Octal
                    return UInt8(s, radix: 8)
                } else if s.hasPrefix("0x") || s.hasPrefix("0X") {
                    // Hex
                    return UInt8(String(s.dropFirst(2)), radix: 16)
                }
                return UInt8(s)
            }
            if octalOctets.count == 4 {
                try checkIPv4Octets(octalOctets, host: host)
            }
        }
    }

    /// Shared IPv4 range check for parsed octets. Blocks all private, reserved,
    /// loopback, link-local, multicast, and documentation ranges per IANA
    /// Special-Purpose Address Registry (RFC 6890).
    private static func checkIPv4Octets(_ octets: [UInt8], host: String) throws {
        guard octets.count == 4 else { return }
        let (a, b, c) = (octets[0], octets[1], octets[2])
        // 10.0.0.0/8 — Private (RFC 1918)
        if a == 10 { throw BrowserURLError.privateIPBlocked(host) }
        // 172.16.0.0/12 — Private (RFC 1918)
        if a == 172 && (b >= 16 && b <= 31) { throw BrowserURLError.privateIPBlocked(host) }
        // 192.168.0.0/16 — Private (RFC 1918)
        if a == 192 && b == 168 { throw BrowserURLError.privateIPBlocked(host) }
        // 169.254.0.0/16 — Link-local / APIPA / cloud metadata (RFC 3927)
        if a == 169 && b == 254 { throw BrowserURLError.privateIPBlocked(host) }
        // 127.0.0.0/8 — Loopback (RFC 1122)
        if a == 127 { throw BrowserURLError.privateIPBlocked(host) }
        // 0.0.0.0/8 — "This network" (RFC 1122)
        if a == 0 { throw BrowserURLError.privateIPBlocked(host) }
        // 100.64.0.0/10 — Shared Address Space / CGN (RFC 6598)
        if a == 100 && (b >= 64 && b <= 127) { throw BrowserURLError.privateIPBlocked(host) }
        // 198.18.0.0/15 — Benchmarking (RFC 2544)
        if a == 198 && (b == 18 || b == 19) { throw BrowserURLError.privateIPBlocked(host) }
        // 198.51.100.0/24 — Documentation TEST-NET-2 (RFC 5737)
        if a == 198 && b == 51 && c == 100 { throw BrowserURLError.privateIPBlocked(host) }
        // 203.0.113.0/24 — Documentation TEST-NET-3 (RFC 5737)
        if a == 203 && b == 0 && c == 113 { throw BrowserURLError.privateIPBlocked(host) }
        // 192.0.0.0/24 — IETF Protocol Assignments (RFC 6890)
        if a == 192 && b == 0 && c == 0 { throw BrowserURLError.privateIPBlocked(host) }
        // 192.0.2.0/24 — Documentation TEST-NET-1 (RFC 5737)
        if a == 192 && b == 0 && c == 2 { throw BrowserURLError.privateIPBlocked(host) }
        // 192.88.99.0/24 — Deprecated 6to4 relay anycast (RFC 7526)
        if a == 192 && b == 88 && c == 99 { throw BrowserURLError.privateIPBlocked(host) }
        // 224.0.0.0/4 — Multicast (RFC 5771)
        if a >= 224 && a <= 239 { throw BrowserURLError.privateIPBlocked(host) }
        // 240.0.0.0/4 — Reserved for future use (RFC 1112)
        if a >= 240 { throw BrowserURLError.privateIPBlocked(host) }
    }

    /// Check if an IPv6 address is private/reserved. Covers: loopback, link-local,
    /// unique-local, IPv4-mapped, IPv4-compatible, Teredo, 6to4, documentation,
    /// multicast, and the unspecified address.
    private static func validateIPv6NotPrivate(_ addr: String) throws {
        let lower = addr.lowercased()

        // :: — unspecified address (equivalent to 0.0.0.0)
        if lower == "::" || lower == "0:0:0:0:0:0:0:0" || lower == "0000:0000:0000:0000:0000:0000:0000:0000" {
            throw BrowserURLError.privateIPBlocked(addr)
        }

        // ::1 — loopback
        if lower == "::1" || lower == "0:0:0:0:0:0:0:1" || lower == "0000:0000:0000:0000:0000:0000:0000:0001" {
            throw BrowserURLError.privateIPBlocked(addr)
        }

        // fe80::/10 — link-local
        if lower.hasPrefix("fe80:") || lower.hasPrefix("fe90:") ||
           lower.hasPrefix("fea0:") || lower.hasPrefix("feb0:") {
            throw BrowserURLError.privateIPBlocked(addr)
        }

        // fc00::/7 — unique-local (includes fd00::/8)
        if lower.hasPrefix("fc") || lower.hasPrefix("fd") {
            throw BrowserURLError.privateIPBlocked(addr)
        }

        // ::ffff:x.x.x.x — IPv4-mapped IPv6 addresses (RFC 4291 Section 2.5.5.2)
        // Format: "::ffff:a.b.c.d" where a.b.c.d is the IPv4 address
        if lower.hasPrefix("::ffff:") {
            let ipv4Part = String(lower.dropFirst(7))
            let octets = ipv4Part.split(separator: ".").compactMap { UInt8($0) }
            if octets.count == 4 {
                try checkIPv4Octets(octets, host: addr)
            }
        }

        // ::ffff:0:x.x.x.x — IPv4-translated addresses (RFC 2765)
        // Also known as "SIIT" translated format.
        if lower.hasPrefix("::ffff:0:") {
            let ipv4Part = String(lower.dropFirst(9))
            let octets = ipv4Part.split(separator: ".").compactMap { UInt8($0) }
            if octets.count == 4 {
                try checkIPv4Octets(octets, host: addr)
            }
        }

        // ::x.x.x.x — IPv4-compatible (deprecated but still parseable)
        // Format: "::a.b.c.d" where a.b.c.d is the IPv4 address
        if lower.hasPrefix("::") && !lower.hasPrefix("::ffff") {
            let tail = String(lower.dropFirst(2))
            let octets = tail.split(separator: ".").compactMap { UInt8($0) }
            if octets.count == 4 {
                try checkIPv4Octets(octets, host: addr)
            }
        }

        // 2001:db8::/32 — Documentation range (RFC 3849)
        if lower.hasPrefix("2001:db8:") || lower.hasPrefix("2001:0db8:") {
            throw BrowserURLError.privateIPBlocked(addr)
        }

        // 2001:0000::/32 — Teredo tunneling (RFC 4380)
        // The server and client IPv4 addresses are embedded in the Teredo address
        // and could be private. Block the entire Teredo range.
        if lower.hasPrefix("2001:0:") || lower.hasPrefix("2001:0000:") ||
           (lower.hasPrefix("2001:") && !lower.hasPrefix("2001:db8:") && !lower.hasPrefix("2001:0db8:") &&
            lower.dropFirst(5).first == "0") {
            // More precise: 2001:0000::/32 — check the second hextet is 0000
            let hextets = lower.split(separator: ":")
            if hextets.count >= 2 {
                let first = hextets[0]
                let second = hextets[1]
                if first == "2001" && (second == "0" || second == "0000" || second == "00" || second == "000") {
                    throw BrowserURLError.privateIPBlocked(addr)
                }
            }
        }

        // 2002::/16 — 6to4 (RFC 3056). The embedded IPv4 address lives in
        // bytes 3-6 (the second and third hextets). Extract and validate it.
        if lower.hasPrefix("2002:") {
            let hextets = lower.split(separator: ":").map(String.init)
            if hextets.count >= 3 {
                // hextets[1] and hextets[2] encode the 4 IPv4 octets as two 16-bit values.
                // e.g. 2002:c0a8:0001:: encodes 192.168.0.1
                if let h1 = UInt16(hextets[1], radix: 16), let h2 = UInt16(hextets[2], radix: 16) {
                    let ipv4Octets: [UInt8] = [
                        UInt8((h1 >> 8) & 0xFF),
                        UInt8(h1 & 0xFF),
                        UInt8((h2 >> 8) & 0xFF),
                        UInt8(h2 & 0xFF)
                    ]
                    try checkIPv4Octets(ipv4Octets, host: addr)
                }
            }
        }

        // ff00::/8 — Multicast
        if lower.hasPrefix("ff") {
            throw BrowserURLError.privateIPBlocked(addr)
        }

        // 100::/64 — Discard prefix (RFC 6666)
        if lower.hasPrefix("100:") || lower.hasPrefix("0100:") {
            let hextets = lower.split(separator: ":")
            if hextets.count >= 1 {
                let first = hextets[0]
                if first == "100" || first == "0100" {
                    throw BrowserURLError.privateIPBlocked(addr)
                }
            }
        }

        // 64:ff9b::/96 — NAT64 well-known prefix (RFC 6052)
        // The embedded IPv4 address is in the last 32 bits.
        if lower.hasPrefix("64:ff9b:") {
            // The last 32 bits are the IPv4 address — extract and validate.
            // For safety, block the entire NAT64 range.
            throw BrowserURLError.privateIPBlocked(addr)
        }
    }

    /// Resolve a hostname via DNS and check that ALL resolved IPs (both IPv4
    /// and IPv6) are not private/reserved. This defends against DNS rebinding
    /// attacks where a hostname initially resolves to a public IP but later
    /// resolves to a private address.
    ///
    /// The check is synchronous (via `getaddrinfo`) and happens before
    /// URLSession makes its own resolution. ALL addresses returned by DNS
    /// are validated — if ANY resolve to a private range, the request is blocked.
    private static func validateResolvedIPNotPrivate(_ host: String) throws {
        // Skip if the host is already an IP literal — already validated above.
        if host.contains(":") { return } // IPv6 literal
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        if octets.count == 4 { return } // IPv4 literal
        // Also skip decimal-only hosts that are numeric IPs in alternative notation.
        if UInt32(host) != nil { return } // Decimal IP notation — already validated

        // Perform synchronous DNS resolution via getaddrinfo.
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC    // Both IPv4 and IPv6
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = 0             // No AI_CANONNAME — we don't need the CNAME chain
        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &res)
        guard status == 0, let addrInfo = res else {
            // DNS resolution failed — block the request. A legitimate hostname
            // that can't resolve shouldn't be fetched anyway. Blocking on failure
            // prevents TOCTOU issues where the name resolves to a private IP on
            // the second lookup (by URLSession) after failing here.
            throw BrowserURLError.hostBlocked(host)
        }
        defer { freeaddrinfo(addrInfo) }

        var current: UnsafeMutablePointer<addrinfo>? = addrInfo
        while let info = current {
            if info.pointee.ai_family == AF_INET {
                // ── IPv4 resolved address ────────────────────────────────
                let addr = info.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let ipBytes = withUnsafeBytes(of: addr.sin_addr.s_addr) { Array($0) }
                if ipBytes.count == 4 {
                    let resolvedOctets = ipBytes.map { UInt8($0) }
                    try checkIPv4Octets(resolvedOctets, host: host)
                }
            } else if info.pointee.ai_family == AF_INET6 {
                // ── IPv6 resolved address ────────────────────────────────
                let addr6 = info.pointee.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                let bytes = withUnsafeBytes(of: addr6.sin6_addr) { Array($0) }
                try checkIPv6Bytes(bytes, host: host)
            }
            current = info.pointee.ai_next
        }
    }

    /// Validate 16 raw bytes of an IPv6 address against all private/reserved ranges.
    /// Used by `validateResolvedIPNotPrivate` to check DNS-resolved addresses.
    private static func checkIPv6Bytes(_ bytes: [UInt8], host: String) throws {
        guard bytes.count == 16 else { return }

        // :: — unspecified address
        if bytes.allSatisfy({ $0 == 0 }) {
            throw BrowserURLError.privateIPBlocked(host)
        }

        // ::1 — loopback
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
            throw BrowserURLError.privateIPBlocked(host)
        }

        // fe80::/10 — link-local
        if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 {
            throw BrowserURLError.privateIPBlocked(host)
        }

        // fc00::/7 — unique-local (fc00::/8 + fd00::/8)
        if (bytes[0] & 0xfe) == 0xfc {
            throw BrowserURLError.privateIPBlocked(host)
        }

        // ::ffff:x.x.x.x — IPv4-mapped (RFC 4291 Section 2.5.5.2)
        // Bytes 0-9 are zero, bytes 10-11 are 0xff, bytes 12-15 are IPv4.
        if bytes[0...9].allSatisfy({ $0 == 0 })
           && bytes[10] == 0xff && bytes[11] == 0xff {
            let mapped = [bytes[12], bytes[13], bytes[14], bytes[15]]
            try checkIPv4Octets(mapped, host: host)
        }

        // ::ffff:0:x.x.x.x — IPv4-translated / SIIT (RFC 2765)
        // Bytes 0-7 are zero, bytes 8-9 are 0xff,0xff, bytes 10-11 are 0x00,0x00,
        // bytes 12-15 are IPv4.
        if bytes[0...7].allSatisfy({ $0 == 0 })
           && bytes[8] == 0xff && bytes[9] == 0xff
           && bytes[10] == 0x00 && bytes[11] == 0x00 {
            let mapped = [bytes[12], bytes[13], bytes[14], bytes[15]]
            try checkIPv4Octets(mapped, host: host)
        }

        // ::x.x.x.x — IPv4-compatible (deprecated, RFC 4291 Section 2.5.5.1)
        // Bytes 0-11 are zero, bytes 12-15 are IPv4.
        if bytes[0...11].allSatisfy({ $0 == 0 }) && !(bytes[12] == 0 && bytes[13] == 0 && bytes[14] == 0 && (bytes[15] == 0 || bytes[15] == 1)) {
            let embedded = [bytes[12], bytes[13], bytes[14], bytes[15]]
            try checkIPv4Octets(embedded, host: host)
        }

        // 2001:db8::/32 — Documentation (RFC 3849)
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 {
            throw BrowserURLError.privateIPBlocked(host)
        }

        // 2001:0000::/32 — Teredo tunneling (RFC 4380)
        // The embedded IPv4 addresses (server in bytes 4-7, client XOR'd in
        // bytes 12-15) could be private. Block the entire Teredo prefix.
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x00 && bytes[3] == 0x00 {
            throw BrowserURLError.privateIPBlocked(host)
        }

        // 2002::/16 — 6to4 (RFC 3056). The embedded IPv4 is in bytes 2-5.
        if bytes[0] == 0x20 && bytes[1] == 0x02 {
            let embedded = [bytes[2], bytes[3], bytes[4], bytes[5]]
            try checkIPv4Octets(embedded, host: host)
        }

        // 64:ff9b::/96 — NAT64 well-known prefix (RFC 6052)
        // Embedded IPv4 in bytes 12-15.
        if bytes[0] == 0x00 && bytes[1] == 0x64
           && bytes[2] == 0xff && bytes[3] == 0x9b
           && bytes[4...11].allSatisfy({ $0 == 0 }) {
            let embedded = [bytes[12], bytes[13], bytes[14], bytes[15]]
            try checkIPv4Octets(embedded, host: host)
        }

        // 100::/64 — Discard prefix (RFC 6666)
        if bytes[0] == 0x01 && bytes[1] == 0x00
           && bytes[2...7].allSatisfy({ $0 == 0 }) {
            throw BrowserURLError.privateIPBlocked(host)
        }

        // ff00::/8 — Multicast
        if bytes[0] == 0xff {
            throw BrowserURLError.privateIPBlocked(host)
        }
    }

    // MARK: - HTML Parser

    /// Parsed result from an HTML page.
    struct ParsedPage {
        var title: String = ""
        var readableText: String = ""
        var links: [PageLink] = []
        var headings: [String] = []
        var metaDescription: String?
        var metaAuthor: String?
        var metaDate: String?
    }

    struct PageLink: Equatable {
        let text: String
        let url: String
    }

    /// Parse HTML into structured, readable content.
    /// Extracts title, meta tags, headings, links, and converts to clean markdown-ish text.
    ///
    /// Performance: HTML is truncated to 512KB before processing to avoid
    /// O(n^2) behavior from sequential regex replacements on very large pages.
    static func parseHTML(_ html: String, baseURL: URL) -> ParsedPage {
        // Truncate oversized HTML to prevent O(n^2) regex processing.
        let maxHTMLSize = 512_000
        let html = html.count > maxHTMLSize ? String(html.prefix(maxHTMLSize)) : html

        var page = ParsedPage()

        // Extract <title>
        if let titleMatch = html.range(of: "(?<=<title[^>]*>)([\\s\\S]*?)(?=</title>)",
                                        options: [.regularExpression, .caseInsensitive]) {
            page.title = String(html[titleMatch])
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Extract meta tags
        let metaPattern = "<meta[^>]*>"
        let metaMatches = (try? Regex(metaPattern).ignoresCase()).map { html.matches(of: $0) } ?? []
        for match in metaMatches {
            let tag = String(html[match.range])
            let name = extractAttr(tag, "name") ?? extractAttr(tag, "property") ?? ""
            let content = extractAttr(tag, "content") ?? ""
            switch name.lowercased() {
            case "description", "og:description": if page.metaDescription == nil { page.metaDescription = content }
            case "author", "article:author": if page.metaAuthor == nil { page.metaAuthor = content }
            case "date", "article:published_time", "og:published_time": if page.metaDate == nil { page.metaDate = content }
            default: break
            }
        }

        // Extract all links with their text
        let linkPattern = "<a[^>]*href=[\"']([^\"']*)[\"'][^>]*>(.*?)</a>"
        let linkMatches = (try? Regex(linkPattern).ignoresCase().dotMatchesNewlines()).map { html.matches(of: $0) } ?? []
        for match in linkMatches {
            guard match.output.count >= 3 else { continue }
            let href = String(match.output[1].substring ?? "")
            let linkText = String(match.output[2].substring ?? "")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Resolve relative URLs
            let resolved: String
            if href.hasPrefix("http://") || href.hasPrefix("https://") {
                resolved = href
            } else if href.hasPrefix("//") {
                resolved = (baseURL.scheme ?? "https") + ":" + href
            } else if href.hasPrefix("/") {
                resolved = (baseURL.scheme ?? "https") + "://" + (baseURL.host ?? "") + href
            } else if href.hasPrefix("#") || href.hasPrefix("javascript:") || href.hasPrefix("mailto:") {
                continue
            } else {
                resolved = baseURL.deletingLastPathComponent().appendingPathComponent(href).absoluteString
            }

            if !resolved.isEmpty {
                page.links.append(PageLink(text: linkText, url: resolved))
            }
        }

        // Remove elements that aren't content
        var content = html
        // Remove script, style, nav, header, footer, aside, form, iframe, svg
        for tag in ["script", "style", "nav", "header", "footer", "aside", "form", "iframe", "svg", "noscript"] {
            content = content.replacingOccurrences(
                of: "<\(tag)[^>]*>[\\s\\S]*?</\(tag)>",
                with: "", options: [.regularExpression, .caseInsensitive])
        }
        // Remove comments
        content = content.replacingOccurrences(of: "<!--[\\s\\S]*?-->", with: "", options: .regularExpression)

        // Convert headings to markdown-style markers
        for level in 1...6 {
            let prefix = String(repeating: "#", count: level)
            content = content.replacingOccurrences(
                of: "<h\(level)[^>]*>([\\s\\S]*?)</h\(level)>",
                with: "\n\n\(prefix) $1\n\n",
                options: [.regularExpression, .caseInsensitive])
        }

        // Extract headings for the outline
        let headingPattern = "<h([1-6])[^>]*>(.*?)</h\\1>"
        let headingMatches = (try? Regex(headingPattern).ignoresCase().dotMatchesNewlines()).map { html.matches(of: $0) } ?? []
        for match in headingMatches {
            guard match.output.count >= 3 else { continue }
            let level = Int(String(match.output[1].substring ?? "1")) ?? 1
            let text = String(match.output[2].substring ?? "")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let indent = String(repeating: "  ", count: level - 1)
                page.headings.append("\(indent)\(String(repeating: "#", count: level)) \(text)")
            }
        }

        // Convert paragraphs and divs to line breaks
        content = content.replacingOccurrences(of: "</p>", with: "\n\n", options: .caseInsensitive)
        content = content.replacingOccurrences(of: "<p[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])
        content = content.replacingOccurrences(of: "<br[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])
        content = content.replacingOccurrences(of: "<li[^>]*>", with: "\n- ", options: [.regularExpression, .caseInsensitive])
        content = content.replacingOccurrences(of: "</li>", with: "\n", options: .caseInsensitive)
        content = content.replacingOccurrences(of: "</?(?:div|section|article|main|blockquote)[^>]*>",
                                                with: "\n", options: [.regularExpression, .caseInsensitive])
        content = content.replacingOccurrences(of: "</?(?:table|tr)[^>]*>",
                                                with: "\n", options: [.regularExpression, .caseInsensitive])
        content = content.replacingOccurrences(of: "</?(?:td|th)[^>]*>",
                                                with: " | ", options: [.regularExpression, .caseInsensitive])

        // Strip all remaining HTML tags
        content = content.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)

        // Decode HTML entities
        content = decodeHTMLEntities(content)

        // Clean up whitespace
        content = content.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        content = content.replacingOccurrences(of: " *\\n *", with: "\n", options: .regularExpression)
        content = content.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        content = content.trimmingCharacters(in: .whitespacesAndNewlines)

        page.readableText = content
        if page.title.isEmpty {
            // Fallback: use first heading or domain
            page.title = page.headings.first?.replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespaces)
                ?? baseURL.host ?? "Untitled"
        }

        return page
    }

    /// Extract an HTML attribute value from a tag string.
    private static func extractAttr(_ tag: String, _ attr: String) -> String? {
        let pattern = "\(attr)=[\"']([^\"']*)[\"']"
        guard let match = tag.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let value = tag[match]
        // Extract just the value between quotes
        guard let start = value.range(of: "[\"']", options: .regularExpression)?.upperBound,
              let end = value[start...].range(of: "[\"']", options: .regularExpression)?.lowerBound else { return nil }
        return String(value[start..<end])
    }

    /// Decode common HTML entities.
    private static func decodeHTMLEntities(_ text: String) -> String {
        var result = text
        let entities: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
            ("&nbsp;", " "), ("&mdash;", "—"), ("&ndash;", "–"),
            ("&laquo;", "«"), ("&raquo;", "»"), ("&bull;", "•"),
            ("&hellip;", "…"), ("&copy;", "©"), ("&reg;", "®"),
            ("&trade;", "™"), ("&rarr;", "→"), ("&larr;", "←"),
        ]
        for (entity, char) in entities {
            result = result.replacingOccurrences(of: entity, with: char)
        }
        // Decode numeric entities like &#8220;
        let numericPattern = "&#(\\d+);"
        if let regex = try? NSRegularExpression(pattern: numericPattern) {
            let nsRange = NSRange(result.startIndex..<result.endIndex, in: result)
            let matches = regex.matches(in: result, range: nsRange).reversed()
            for match in matches {
                if let codeRange = Range(match.range(at: 1), in: result),
                   let code = UInt32(result[codeRange]),
                   let scalar = Unicode.Scalar(code) {
                    let charRange = Range(match.range, in: result)!
                    result.replaceSubrange(charRange, with: String(Character(scalar)))
                }
            }
        }
        return result
    }
}
