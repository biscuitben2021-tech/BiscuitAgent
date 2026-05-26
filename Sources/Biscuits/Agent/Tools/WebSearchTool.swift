import Foundation

// MARK: - Web Search Tool
// Reference implementation of a core tool using the standard AgentToolProvider interface.
// Performs web searches via a configurable API backend (Brave Search, Tavily, or Serper).

/// Supported search API providers.
enum SearchProvider: String, Codable {
    case duckduckgo // DuckDuckGo HTML scraping — free, no API key
    case brave      // Brave Search API
    case tavily     // Tavily Search API
    case serper     // Serper Google Search API
}

/// Configuration for the web search tool.
struct WebSearchConfig {
    let provider: SearchProvider
    let apiKey: String
    let maxResultsDefault: Int

    static let placeholder = WebSearchConfig(provider: .duckduckgo, apiKey: "", maxResultsDefault: 5)
}

/// A single search result.
struct SearchResult: Codable, Equatable {
    let title: String
    let url: String
    let snippet: String
    let publishedDate: String?
}

// MARK: - Web Search Tool

final class WebSearchTool: AgentToolProvider {
    let appID = "agent_web_search"
    let providedToolNames = ["web_search"]
    let toolVersion = "1.0.0"

    private var config: WebSearchConfig
    private let gateway: APIGateway?

    init(config: WebSearchConfig = .placeholder, gateway: APIGateway? = nil) {
        self.config = config
        self.gateway = gateway
    }

    /// Update the search configuration (e.g., when user adds API key).
    func updateConfig(_ config: WebSearchConfig) {
        self.config = config
    }

    // MARK: - Tool Definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let schema = MCPToolHelper.schema(
            properties: [
                "query": MCPToolHelper.stringProp("The search query. Use short, specific queries for best results."),
                "max_results": MCPToolHelper.intProp("Maximum number of results to return (1-10). Default: 5."),
                "search_type": [
                    "type": "string",
                    "description": "Type of search: 'web' for general, 'news' for recent news, 'academic' for scholarly articles.",
                    "enum": ["web", "news", "academic"]
                ],
            ],
            required: ["query"]
        )

        return [
            MCPToolHelper.tool(
                name: "web_search",
                description: "Search the web for current information beyond the model's training cutoff. Returns titles, URLs, and snippets via DuckDuckGo (works out of the box; no API key needed). Use ONLY for: search-engine queries to find articles, current events, or documentation URLs you don't already know. Do NOT use for: shell commands (use `terminal_run`), checking installed tool versions like `chromium --version` (use `terminal_run`), or opening a specific known URL (use `browser_fetch`). The `query` parameter is your search query and is REQUIRED — pass a short, specific search phrase, not a shell command.",
                schema: schema,
                format: format
            )
        ]
    }

    // MARK: - Execution

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()

        guard let query = input.parameters["query"]?.stringValue, !query.isEmpty else {
            return .failure(
                .permanent("Missing required parameter: 'query'"),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        // API key required for paid providers, but DuckDuckGo works without one
        if config.provider != .duckduckgo && config.apiKey.isEmpty {
            // Fall back to DuckDuckGo instead of failing
            let ddgResults = try? await searchDuckDuckGo(query: query, maxResults: config.maxResultsDefault)
            if let results = ddgResults, !results.isEmpty {
                return .success(
                    .text(formatResults(results, query: query)),
                    metadata: .measured(start: start, toolVersion: toolVersion)
                )
            }
            return .failure(
                .permanent("Web search failed. No API key configured and DuckDuckGo fallback returned no results."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        let maxResults = input.parameters["max_results"]?.intValue ?? config.maxResultsDefault
        let searchType = input.parameters["search_type"]?.stringValue ?? "web"

        do {
            // BUG FIX: clamp lower bound too — Collection.prefix(_:) traps on
            // negative values, so a negative max_results from the LLM crashes.
            let results = try await performSearch(query: query, maxResults: max(1, min(maxResults, 10)), searchType: searchType)

            if results.isEmpty {
                return .success(
                    .text("No results found for '\(query)'."),
                    metadata: .measured(start: start, toolVersion: toolVersion)
                )
            }

            // Format results as readable text
            let formatted = formatResults(results, query: query)
            return .success(
                .text(formatted),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        } catch {
            let agentError: AgentToolError
            if let gatewayError = error as? APIGatewayError {
                agentError = .rateLimited(gatewayError.localizedDescription)
            } else {
                agentError = .transient("Search failed: \(error.localizedDescription)")
            }
            return .failure(agentError, metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let query = call.arguments["query"]?.stringValue ?? "unknown"
        return "Searching the web for: \(query)"
    }

    func isReadOnly(_ toolName: String) -> Bool { true }

    // MARK: - Search API Calls

    private func performSearch(query: String, maxResults: Int, searchType: String) async throws -> [SearchResult] {
        switch config.provider {
        case .duckduckgo:
            return try await searchDuckDuckGo(query: query, maxResults: maxResults)
        case .brave:
            return try await searchBrave(query: query, count: maxResults, freshness: searchType == "news" ? "pd" : nil)
        case .tavily:
            return try await searchTavily(query: query, maxResults: maxResults, searchType: searchType)
        case .serper:
            return try await searchSerper(query: query, num: maxResults, type: searchType)
        }
    }

    // MARK: DuckDuckGo (free, no API key)

    private func searchDuckDuckGo(query: String, maxResults: Int) async throws -> [SearchResult] {
        let url = URL(string: "https://html.duckduckgo.com/html/")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        // BUG FIX: .urlQueryAllowed allows `&`, `=`, `+` which are separators
        // in application/x-www-form-urlencoded bodies. Use a restrictive set
        // so these characters are percent-encoded.
        var formSafe = CharacterSet.alphanumerics
        formSafe.insert(charactersIn: "-._~")
        let encoded = query.addingPercentEncoding(withAllowedCharacters: formSafe) ?? query
        request.httpBody = "q=\(encoded)".data(using: .utf8)
        request.timeoutInterval = 15

        // SSRF: hardcoded host (html.duckduckgo.com); LLM controls only the
        // `q` query param. See audit table in SSRFGuardedFetcher.swift.
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) else {
            throw AssistantServiceError.apiError("DuckDuckGo returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }

        let html = String(data: data, encoding: .utf8) ?? ""
        return Self.parseDuckDuckGoResults(html: html, maxResults: maxResults)
    }

    /// Parse DuckDuckGo HTML search results page.
    static func parseDuckDuckGoResults(html: String, maxResults: Int) -> [SearchResult] {
        var results: [SearchResult] = []

        // DuckDuckGo HTML results have this structure:
        // <a rel="nofollow" class="result__a" href="URL">Title</a>
        // <a class="result__snippet" href="...">Snippet text</a>

        // Split by result blocks
        let blocks = html.components(separatedBy: "class=\"result results_links")
        for block in blocks.dropFirst() {
            // Extract title + URL from result__a
            guard let linkMatch = block.range(of: "class=\"result__a\"[^>]*href=\"([^\"]*)\"[^>]*>([\\s\\S]*?)</a>",
                                               options: .regularExpression) else { continue }
            let linkStr = String(block[linkMatch])

            // Get href
            var resultURL = ""
            if let hrefMatch = linkStr.range(of: "(?<=href=\")[^\"]*", options: .regularExpression) {
                resultURL = String(linkStr[hrefMatch])
            }

            // Resolve DuckDuckGo redirect URLs. Validate the extracted target
            // is http(s) — otherwise a malicious result could smuggle a
            // javascript:, data:, or file: URL through as an agent-visible
            // "source" link.
            if resultURL.contains("uddg="), let comps = URLComponents(string: resultURL),
               let uddg = comps.queryItems?.first(where: { $0.name == "uddg" })?.value {
                let lowered = uddg.lowercased()
                if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") {
                    resultURL = uddg
                } else {
                    // Skip this result entirely — unsafe scheme.
                    continue
                }
            }

            // Get title (strip HTML tags)
            var title = ""
            if let titleStart = linkStr.range(of: ">")?.upperBound,
               let titleEnd = linkStr.range(of: "</a>")?.lowerBound {
                title = String(linkStr[titleStart..<titleEnd])
                    .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            // Extract snippet from result__snippet
            var snippet = ""
            if let snippetMatch = block.range(of: "class=\"result__snippet\"[^>]*>([\\s\\S]*?)</a>",
                                               options: .regularExpression) {
                snippet = String(block[snippetMatch])
                // Remove the outer tag
                if let start = snippet.range(of: ">")?.upperBound,
                   let end = snippet.range(of: "</a>")?.lowerBound {
                    snippet = String(snippet[start..<end])
                }
                snippet = snippet
                    .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            // Decode HTML entities in title and snippet
            title = decodeBasicEntities(title)
            snippet = decodeBasicEntities(snippet)

            guard !resultURL.isEmpty, !title.isEmpty else { continue }

            results.append(SearchResult(title: title, url: resultURL, snippet: snippet, publishedDate: nil))
            if results.count >= maxResults { break }
        }

        return results
    }

    /// Decode common HTML entities for search results.
    ///
    /// Handles the fixed named entities plus numeric entities of the form
    /// `&#NNN;` (decimal) and `&#xHH;` (hex). Pages (especially non-English
    /// result snippets) frequently encode apostrophes, quotes, dashes, and
    /// accented letters as numeric entities, and leaving them raw produces
    /// garbled snippets in the agent transcript.
    private static func decodeBasicEntities(_ text: String) -> String {
        var s = text
        // Numeric entities first so we don't accidentally re-decode an `&amp;#34;`
        // chain incorrectly. We still handle ampersand last to preserve literals.
        s = decodeNumericEntities(s)
        s = s.replacingOccurrences(of: "&lt;", with: "<")
        s = s.replacingOccurrences(of: "&gt;", with: ">")
        s = s.replacingOccurrences(of: "&quot;", with: "\"")
        s = s.replacingOccurrences(of: "&apos;", with: "'")
        s = s.replacingOccurrences(of: "&nbsp;", with: " ")
        s = s.replacingOccurrences(of: "&amp;", with: "&")
        return s
    }

    /// Replace `&#NNN;` and `&#xHH;` numeric entities with their UTF-8 characters.
    /// Invalid or out-of-range codepoints are left untouched rather than thrown,
    /// so a malformed entity doesn't poison the rest of the snippet.
    private static func decodeNumericEntities(_ text: String) -> String {
        guard text.contains("&#") else { return text }
        // &#   (decimal) | &#x (hex). Cap digits to avoid catastrophic input.
        let pattern = "&#(x[0-9a-fA-F]{1,6}|[0-9]{1,7});"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                result.append(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
            }
            let inner = ns.substring(with: m.range(at: 1))
            let scalarValue: UInt32?
            if inner.hasPrefix("x") || inner.hasPrefix("X") {
                scalarValue = UInt32(inner.dropFirst(), radix: 16)
            } else {
                scalarValue = UInt32(inner, radix: 10)
            }
            if let v = scalarValue, let scalar = Unicode.Scalar(v) {
                result.append(Character(scalar))
            } else {
                // Leave malformed entity as-is.
                result.append(ns.substring(with: m.range))
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            result.append(ns.substring(with: NSRange(location: cursor, length: ns.length - cursor)))
        }
        return result
    }

    // MARK: Brave Search

    private func searchBrave(query: String, count: Int, freshness: String?) async throws -> [SearchResult] {
        var urlComponents = URLComponents(string: "https://api.search.brave.com/res/v1/web/search")!
        urlComponents.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "count", value: "\(count)"),
        ]
        if let freshness {
            urlComponents.queryItems?.append(URLQueryItem(name: "freshness", value: freshness))
        }

        var request = URLRequest(url: urlComponents.url ?? URL(string: "https://api.search.brave.com/res/v1/web/search")!)
        request.timeoutInterval = 15
        request.setValue(config.apiKey, forHTTPHeaderField: "X-Subscription-Token")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, _) = try await executeRequest(request, service: "brave_search")
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let webResults = (json?["web"] as? [String: Any])?["results"] as? [[String: Any]] ?? []

        return webResults.prefix(count).map { r in
            SearchResult(
                title: r["title"] as? String ?? "",
                url: r["url"] as? String ?? "",
                snippet: r["description"] as? String ?? "",
                publishedDate: r["age"] as? String
            )
        }
    }

    // MARK: Tavily Search

    private func searchTavily(query: String, maxResults: Int, searchType: String) async throws -> [SearchResult] {
        var request = URLRequest(url: URL(string: "https://api.tavily.com/search")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "api_key": config.apiKey,
            "query": query,
            "max_results": maxResults,
            "search_depth": searchType == "academic" ? "advanced" : "basic",
            "include_answer": false,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, _) = try await executeRequest(request, service: "tavily")
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let results = json?["results"] as? [[String: Any]] ?? []

        return results.prefix(maxResults).map { r in
            SearchResult(
                title: r["title"] as? String ?? "",
                url: r["url"] as? String ?? "",
                snippet: r["content"] as? String ?? "",
                publishedDate: r["published_date"] as? String
            )
        }
    }

    // MARK: Serper Search

    private func searchSerper(query: String, num: Int, type: String) async throws -> [SearchResult] {
        let isNews = type == "news"
        let endpoint = isNews ? "https://google.serper.dev/news" : "https://google.serper.dev/search"
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue(config.apiKey, forHTTPHeaderField: "X-API-KEY")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "q": query,
            "num": num,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, _) = try await executeRequest(request, service: "serper")
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let organic = (json?[isNews ? "news" : "organic"] as? [[String: Any]]) ?? []

        return organic.prefix(num).map { r in
            SearchResult(
                title: r["title"] as? String ?? "",
                url: r["link"] as? String ?? "",
                snippet: (r["snippet"] as? String) ?? (r["description"] as? String) ?? "",
                publishedDate: r["date"] as? String
            )
        }
    }

    // MARK: - Helpers

    private func executeRequest(_ request: URLRequest, service: String) async throws -> (Data, HTTPURLResponse) {
        if let gateway {
            // BUG FIX: POST requests (Tavily, Serper) must not be cached as
            // idempotent — the gateway cache key is URL-only, so all POST
            // requests to the same endpoint return the first cached result
            // regardless of the query in the body.
            let isIdempotent = request.httpMethod == "GET"
            return try await gateway.execute(service: service, request: request, idempotent: isIdempotent)
        }
        // Fallback to direct execution if no gateway
        // SSRF: hardcoded host (Brave / Tavily / Serper). LLM controls query
        // params + body, not the resolved hostname. See audit table in
        // SSRFGuardedFetcher.swift.
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AssistantServiceError.networkError("Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AssistantServiceError.apiError("Search API returned \(http.statusCode)")
        }
        return (data, http)
    }

    private func formatResults(_ results: [SearchResult], query: String) -> String {
        var output = "Search results for '\(query)':\n\n"
        for (i, result) in results.enumerated() {
            output += "\(i + 1). \(result.title)\n"
            output += "   URL: \(result.url)\n"
            output += "   \(result.snippet)\n"
            if let date = result.publishedDate {
                output += "   Published: \(date)\n"
            }
            output += "\n"
        }
        return output
    }
}
