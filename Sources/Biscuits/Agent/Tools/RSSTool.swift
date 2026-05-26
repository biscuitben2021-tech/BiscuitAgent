// RSSTool.swift — RSS/Atom reader + subscription store (Tier 3 of
// tooladd4-22-4:16plan.md).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Three MCP tools + an on-disk subscription store:
//   rss_read       — fetch a feed URL, parse RSS/Atom, return latest entries
//   rss_subscribe  — persist a {name, url} pair for future `rss_unread` calls
//   rss_unread     — return cached entries since the last `rss_read` watermark
//
// Security:
//   - Every URL is routed through `VMBrowserApp.validateURLForFetch` which
//     already does SSRF rejection, IPv4/6 private-range blocks, and cloud
//     metadata-endpoint denies.
//   - Feed bodies are capped at 1 MB. Atom/RSS parsing uses the built-in
//     XMLParser with external-entity resolution disabled (default).
//   - Subscriptions live at `<workspace>/.biscuits/rss_subscriptions.json`
//     — workspace-contained, atomic-write with umask narrowing so the file
//     is created 0600 directly.

import Foundation

@MainActor
final class RSSTool: AgentToolProvider {
    let appID = "agent_rss"
    let providedToolNames = ["rss_read", "rss_subscribe", "rss_unread"]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?

    /// Cap per feed body.
    static let maxFeedBytes = 1 * 1024 * 1024
    /// Cap per call on returned entries.
    static let maxEntriesPerCall = 50
    /// Request timeout.
    static let fetchTimeoutSeconds: TimeInterval = 15

    init(workspace: WorkspaceHandle? = nil) {
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "rss_read",
                   description: "Fetch an RSS 2.0 or Atom 1.0 feed URL and return the latest entries (title, date, summary, link). Feed body capped at 1 MB, 50 entries max.",
                   schema: h.schema(properties: [
                       "url": h.stringProp("Feed URL (http/https).")
                   ], required: ["url"]), format: format),
            h.tool(name: "rss_subscribe",
                   description: "Save an RSS/Atom feed URL to the subscription list under a name. Future `rss_unread` calls scan saved subscriptions.",
                   schema: h.schema(properties: [
                       "url": h.stringProp("Feed URL (http/https)."),
                       "name": h.stringProp("Human-readable subscription name (unique).")
                   ], required: ["url", "name"]), format: format),
            h.tool(name: "rss_unread",
                   description: "Return entries newer than the subscription's last-read watermark. When `name` is nil, scans all subscriptions.",
                   schema: h.schema(properties: [
                       "name": h.stringProp("Subscription name (optional — scans all when omitted).")
                   ], required: []), format: format),
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName != "rss_subscribe"
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "rss_read":      return "RSS fetch: \(call.arguments["url"]?.stringValue ?? "?")"
        case "rss_subscribe": return "RSS subscribe: \(call.arguments["name"]?.stringValue ?? "?")"
        case "rss_unread":    return "RSS unread: \(call.arguments["name"]?.stringValue ?? "(all)")"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }
        switch input.toolName {
        case "rss_read":       return await executeRead(input, metadata: metadata)
        case "rss_subscribe":  return executeSubscribe(input, metadata: metadata)
        case "rss_unread":     return await executeUnread(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown RSS tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - rss_read

    private func executeRead(_ input: AgentToolInput,
                             metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let raw = input.parameters["url"]?.stringValue,
              let url = URL(string: raw) else {
            return .failure(.permanent("Missing or invalid 'url'"), metadata: metadata())
        }
        do {
            try VMBrowserApp.validateURLForFetch(url)
        } catch {
            return .failure(.permanent("URL rejected (SSRF guard): \(error.localizedDescription)"),
                            metadata: metadata())
        }
        let entries: [RSSEntry]
        do {
            entries = try await fetchAndParse(url: url)
        } catch let err as NSError {
            return .failure(.transient("RSS fetch failed: \(err.localizedDescription)"),
                            metadata: metadata())
        }
        // Update watermark if this URL matches a known subscription.
        if let matchingName = subscriptionName(for: url),
           let latest = entries.compactMap({ $0.date }).max() {
            updateWatermark(name: matchingName, latest: latest)
        }
        return .success(.text(renderEntries(entries, max: Self.maxEntriesPerCall)),
                        metadata: metadata())
    }

    // MARK: - rss_subscribe

    private func executeSubscribe(_ input: AgentToolInput,
                                  metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let raw = input.parameters["url"]?.stringValue,
              let url = URL(string: raw),
              let name = input.parameters["name"]?.stringValue?.trimmedBiscuitsValue,
              !name.isEmpty else {
            return .failure(.permanent("Missing/invalid 'url' or 'name'"), metadata: metadata())
        }
        do {
            try VMBrowserApp.validateURLForFetch(url)
        } catch {
            return .failure(.permanent("URL rejected (SSRF guard): \(error.localizedDescription)"),
                            metadata: metadata())
        }
        guard name.count <= 96,
              name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) ||
                                               "_- .".unicodeScalars.contains($0) }) else {
            return .failure(.permanent("Name must be ≤96 chars, alphanumerics + '_- .' only."),
                            metadata: metadata())
        }
        do {
            var store = try loadStore()
            // Replace existing by name; dedupe by URL too.
            store.subscriptions.removeAll { $0.name == name || $0.url == url.absoluteString }
            store.subscriptions.append(RSSSubscription(
                name: name, url: url.absoluteString, lastReadAt: nil
            ))
            try writeStore(store)
            return .success(.text("Subscribed '\(name)' → \(url.absoluteString)."),
                            metadata: metadata())
        } catch {
            return .failure(.transient("Failed to persist subscription: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    // MARK: - rss_unread

    private func executeUnread(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        let store: RSSStore
        do {
            store = try loadStore()
        } catch {
            return .failure(.transient("Failed to load subscriptions: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        let filterName = input.parameters["name"]?.stringValue
        let subs: [RSSSubscription]
        if let f = filterName {
            subs = store.subscriptions.filter { $0.name == f }
            if subs.isEmpty {
                return .failure(.notFound("No subscription named '\(f)'"), metadata: metadata())
            }
        } else {
            subs = store.subscriptions
        }
        if subs.isEmpty {
            return .success(.text("No subscriptions configured. Use rss_subscribe first."),
                            metadata: metadata())
        }
        var report: [String] = []
        for sub in subs {
            guard let url = URL(string: sub.url) else { continue }
            do {
                try VMBrowserApp.validateURLForFetch(url)
                let entries = try await fetchAndParse(url: url)
                let watermark = sub.lastReadAt ?? .distantPast
                let fresh = entries.filter { ($0.date ?? .distantPast) > watermark }
                if fresh.isEmpty { continue }
                report.append("### \(sub.name) — \(fresh.count) unread")
                report.append(renderEntries(fresh, max: 10))
                // Bump the watermark to the newest entry we just surfaced.
                if let newest = fresh.compactMap({ $0.date }).max() {
                    updateWatermark(name: sub.name, latest: newest)
                }
            } catch {
                report.append("### \(sub.name) — FAILED: \(error.localizedDescription)")
            }
        }
        if report.isEmpty {
            return .success(.text("No unread entries."), metadata: metadata())
        }
        return .success(.text(report.joined(separator: "\n\n")), metadata: metadata())
    }

    // MARK: - Fetch + parse

    private func fetchAndParse(url: URL) async throws -> [RSSEntry] {
        var req = URLRequest(url: url)
        req.setValue("Biscuits/1.0 RSS Reader", forHTTPHeaderField: "User-Agent")
        // Route through `SSRFGuardedFetcher` so the feed URL — which is
        // LLM-controlled (rss_subscribe / rss_read take a `url` argument) —
        // is fetched against a single validated, pinned IP literal.
        // `URLSession.data(for:)` resolves DNS again at TCP-connect time,
        // which leaves a TOCTOU window an attacker who controls authoritative
        // DNS for the feed host can exploit to swing the answer from a public
        // IP at preflight to a private IP at connect. The fetcher pins to
        // the answer it validated, eliminating that window. `maxBytes` and
        // `timeout` carry the same caps the previous URLSession path enforced.
        let (rawData, response) = try await SSRFGuardedFetcher.fetch(
            request: req,
            maxBytes: Self.maxFeedBytes,
            timeout: Self.fetchTimeoutSeconds
        )
        if response.statusCode >= 400 {
            throw NSError(domain: "RSSTool", code: response.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(response.statusCode)"])
        }
        let parser = XMLParser(data: rawData)
        parser.shouldResolveExternalEntities = false
        let delegate = FeedParserDelegate()
        parser.delegate = delegate
        guard parser.parse() else {
            throw NSError(domain: "RSSTool", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: parser.parserError?.localizedDescription ?? "XML parse failed"])
        }
        return delegate.entries
    }

    private func renderEntries(_ entries: [RSSEntry], max: Int) -> String {
        if entries.isEmpty { return "(no entries)" }
        let iso = ISO8601DateFormatter()
        var lines: [String] = []
        for e in entries.prefix(max) {
            var line = "- "
            if let d = e.date { line += "[\(iso.string(from: d))] " }
            line += e.title.isEmpty ? "(untitled)" : e.title
            if let link = e.link, !link.isEmpty { line += "  <\(link)>" }
            if !e.summary.isEmpty {
                let trimmed = e.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let cap = 240
                let short = trimmed.count > cap
                    ? String(trimmed.prefix(cap)) + "…"
                    : trimmed
                line += "\n  \(short)"
            }
            lines.append(line)
        }
        if entries.count > max {
            lines.append("(truncated — \(entries.count - max) more)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Subscription store

    private struct RSSStore: Codable {
        var subscriptions: [RSSSubscription] = []
    }

    private struct RSSSubscription: Codable {
        var name: String
        var url: String
        var lastReadAt: Date?
    }

    /// `<workspace>/.biscuits/rss_subscriptions.json` — created on first use.
    private func storeURL() throws -> URL {
        guard let ws = workspace else {
            throw NSError(domain: "RSSTool", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Workspace not adopted."])
        }
        let dotBiscuits = ws.rootURL.appendingPathComponent(".biscuits", isDirectory: true)
        try FileManager.default.createDirectory(at: dotBiscuits, withIntermediateDirectories: true)
        return dotBiscuits.appendingPathComponent("rss_subscriptions.json", isDirectory: false)
    }

    private func loadStore() throws -> RSSStore {
        let url = try storeURL()
        if !FileManager.default.fileExists(atPath: url.path) { return RSSStore() }
        let data = try Data(contentsOf: url)
        return try BiscuitsStorage.makeDecoder().decode(RSSStore.self, from: data)
    }

    private func writeStore(_ store: RSSStore) throws {
        let url = try storeURL()
        let data = try BiscuitsStorage.makeEncoder().encode(store)
        // Narrow umask so the temp file + final file are created 0600 from
        // the outset. Same posture as fix #91 / #103 / #104.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Return the subscription name matching a URL, if any. Used by
    /// `rss_read` to auto-bump the watermark after a read.
    private func subscriptionName(for url: URL) -> String? {
        guard let store = try? loadStore() else { return nil }
        return store.subscriptions.first(where: { $0.url == url.absoluteString })?.name
    }

    private func updateWatermark(name: String, latest: Date) {
        guard var store = try? loadStore() else { return }
        if let idx = store.subscriptions.firstIndex(where: { $0.name == name }) {
            store.subscriptions[idx].lastReadAt = latest
            try? writeStore(store)
        }
    }
}

// MARK: - Feed entry model

struct RSSEntry {
    var title: String = ""
    var link: String?
    var summary: String = ""
    var date: Date?
}

// MARK: - XML parser delegate

/// Supports both RSS 2.0 (<item>) and Atom 1.0 (<entry>). We accumulate
/// text inside element scopes and snapshot fields at close tags.
private final class FeedParserDelegate: NSObject, XMLParserDelegate {
    private var currentElement: String = ""
    private var currentText: String = ""
    private var currentEntry: RSSEntry?
    private(set) var entries: [RSSEntry] = []

    // Atom's <link> lives on the element attributes (href="...").
    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName.lowercased()
        currentText = ""
        if currentElement == "item" || currentElement == "entry" {
            currentEntry = RSSEntry()
        }
        // Atom link shapes: <link href="…"/>, sometimes with rel="alternate".
        if currentElement == "link",
           var entry = currentEntry,
           let href = attributeDict["href"], !href.isEmpty, entry.link == nil {
            entry.link = href
            currentEntry = entry
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let s = String(data: CDATABlock, encoding: .utf8) {
            currentText += s
        }
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        let el = elementName.lowercased()
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if var entry = currentEntry {
            switch el {
            case "title":
                if entry.title.isEmpty { entry.title = text }
            case "link":
                // RSS 2.0: <link>URL</link>
                if entry.link == nil && !text.isEmpty { entry.link = text }
            case "description", "summary":
                if entry.summary.isEmpty { entry.summary = text }
            case "content":
                // Atom content — prefer summary if we already have one.
                if entry.summary.isEmpty { entry.summary = text }
            case "pubdate", "published", "updated", "date":
                if entry.date == nil { entry.date = Self.parseDate(text) }
            case "item", "entry":
                entries.append(entry)
                currentEntry = nil
            default:
                break
            }
            if el != "item" && el != "entry" {
                currentEntry = entry
            }
        }
        currentText = ""
    }

    static func parseDate(_ s: String) -> Date? {
        // Try RFC 822 (RSS 2.0), ISO 8601 (Atom), and a relaxed variant.
        let rfc822 = DateFormatter()
        rfc822.locale = Locale(identifier: "en_US_POSIX")
        rfc822.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        if let d = rfc822.date(from: s) { return d }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        return nil
    }
}
