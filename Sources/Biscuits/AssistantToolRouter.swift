import Foundation

enum ToolDefinitionFormat { case openAI, anthropic }

/// Any VM app that provides tools implements this.
/// MainActor-isolated because the vast majority of conformers are MainActor
/// classes (UI-bound app providers). Marking the protocol itself MainActor
/// avoids per-class @MainActor conformance annotations.
@MainActor
protocol VMAppToolProvider {
    var appID: String { get }
    var providedToolNames: [String] { get }
    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]]
    func execute(_ call: ToolCall) async -> ToolResultPayload
    func describeToolCall(_ call: ToolCall) -> String
    func isReadOnly(_ toolName: String) -> Bool
}

@MainActor
final class AssistantToolRouter: ObservableObject {
    @Published private(set) var providers: [String: any VMAppToolProvider] = [:]
    private let settingsStore: BiscuitsSettingsStore
    var permissionMatrix: PermissionMatrix?

    /// Optional weak ref to the global VM state. When set and `shadowMode` is
    /// on, every `execute(_:)` call returns a synthetic "[SHADOW] would have…"
    /// response without dispatching to the real provider, and records the
    /// intended call into `vmState`'s shadow buffer for later "Replay for real".
    weak var vmState: VMState?
    /// Optional self-repair layer. When set, every tool call's raw JSON arguments
    /// are validated against the registered tool's schema (via `parseToolArguments`)
    /// and repaired by a follow-up LLM call if invalid. Without this set the router
    /// falls back to lenient `JSONSerialization` parsing — same as legacy behavior.
    var repairService: StructuredOutputRepair?

    /// Content-addressed cache for read-only tool results. Cache hits are
    /// returned directly from `execute(_:)` without dispatching to the
    /// underlying provider, and recorded as `cached: true` in `eventStore`.
    let resultCache: ToolResultCache = ToolResultCache()

    /// Cached full tool definitions per format. Invalidated when tools are registered/unregistered,
    /// MCP connections change, or custom tools are edited.
    private var definitionCache: [String: [[String: Any]]] = [:]

    /// Optional event store reference, set by ChatViewModel after construction.
    /// Used to write a single `.toolCall` event with `cached: true` metadata
    /// whenever the cache short-circuits a dispatch.
    var eventStore: AgentEventStore?

    /// Default cache policies applied to tools whose provider does not opt in
    /// via `AgentToolProvider.cachePolicy(for:)`. This lets us cache the
    /// expensive built-in read tools (web_search, files_read, calendar_list,
    /// email_list) without modifying every existing VM app provider.
    static let defaultCachePolicies: [String: ToolCachePolicy] = [
        "files_read": .perTurn,
        "files_list": .perTurn,
        "browser_read_page": .perTurn,
        "web_search": .ttl(seconds: 1800),
        "calendar_list": .ttl(seconds: 60),
        "email_list": .ttl(seconds: 30)
    ]

    /// Tool names that mutate the Linux filesystem. After any of these run
    /// successfully, the router invalidates matching `files_read`/`files_list`
    /// entries so the next read sees the new content instead of stale bytes.
    private static let fileWriteTools: Set<String> = [
        "files_write", "files_append", "files_delete", "files_move", "files_mkdir"
    ]

    init(settingsStore: BiscuitsSettingsStore) { self.settingsStore = settingsStore }

    /// Per-provider definition cache so `relevantToolDefinitions` doesn't
    /// rebuild every provider's definitions on each call. Keyed by
    /// `"providerID:format"`.
    private var perProviderDefCache: [String: [[String: Any]]] = [:]

    /// Clear the cached tool definitions. Called when tools are registered/unregistered,
    /// MCP connections change, or custom tools are edited.
    func invalidateDefinitionCache() {
        definitionCache.removeAll()
        perProviderDefCache.removeAll()
    }

    /// Get tool definitions for a specific provider, using the per-provider cache.
    private func cachedDefinitions(for provider: any VMAppToolProvider, format: ToolDefinitionFormat) -> [[String: Any]] {
        let key = "\(provider.appID):\(format == .openAI ? "oai" : "ant")"
        if let cached = perProviderDefCache[key] { return cached }
        let defs = provider.toolDefinitions(format: format)
        perProviderDefCache[key] = defs
        return defs
    }

    func register(_ provider: any VMAppToolProvider) {
        providers[provider.appID] = provider
        invalidateDefinitionCache()
    }
    func unregister(appID: String) {
        providers.removeValue(forKey: appID)
        invalidateDefinitionCache()
    }

    /// Called by `AssistantService` at the start of every `send()`. Drops the
    /// previous turn's `.perTurn` entries so the model gets fresh reads when
    /// the user starts a new request.
    func beginTurn() async {
        await resultCache.beginTurn()
    }

    /// Look up the cache policy for a tool — provider-supplied policy first,
    /// falling back to the static defaults map. Returns `.none` for unknown
    /// tools (the safe default).
    func cachePolicy(for toolName: String) -> ToolCachePolicy {
        if let provider = provider(for: toolName) as? any AgentToolProvider {
            let p = provider.cachePolicy(for: toolName)
            if p != .none { return p }
        }
        return Self.defaultCachePolicies[toolName] ?? .none
    }

    func allToolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let cacheKey = format == .openAI ? "openAI" : "anthropic"
        if let cached = definitionCache[cacheKey] {
            return cached
        }
        let enabled = enabledProviderIDs()
        // Mirror `provider(for:)`: AgentToolProvider conformers (memory, persona,
        // sub-agent runner, etc.) bypass the per-app enable toggle since they're
        // always-on infrastructure tools, not user-installable apps.
        let defs = providers
            .filter { enabled.contains($0.key) || $0.value is AgentToolProvider }
            .flatMap { $0.value.toolDefinitions(format: format) }
        definitionCache[cacheKey] = defs
        return defs
    }

    /// A small "core" set of tools always sent in trivial mode. These cover the
    /// 80/20 of common requests so a small-talk turn can still escape to a real action
    /// if the model decides it needs to.
    private static let coreToolNames: Set<String> = [
        "web_search",
        "browser_navigate", "browser_read_page",
        "files_read", "files_list",
        "notes_create", "notes_view",
        "terminal_run",
        "email_list",
        "request_mcp_connection"
    ]

    /// Maps app IDs → keyword groups that signal "the user is talking about this app".
    /// Used to filter tools by intent so we don't send 2,000+ tokens of tool defs for
    /// every "thanks" reply. Order matters only for readability.
    private static let intentKeywords: [(appID: String, words: [String])] = [
        ("email", ["email", "mail", "inbox", "gmail", "outlook", "send to", "reply to"]),
        ("browser", ["browser", "website", "url", "http", "page", "link", "navigate"]),
        ("code", ["code", "function", "class", "method", "swift", "python", "javascript", "typescript", "compile", "import", "package", "module"]),
        ("files", ["file", "folder", "directory", "path", "save", "open"]),
        ("notes", ["note", "document", "draft", "write down", "memo"]),
        ("terminal", ["terminal", "shell", "bash", "command", "run", "execute"]),
        ("linux", ["install", "package", "apk", "apt", "service", "background"]),
        ("preview", ["image", "screenshot", "preview", "photo", "picture"]),
        ("calendar", ["calendar", "schedule", "appointment", "meeting", "event"]),
        ("database", ["database", "sqlite", "sql", "table", "query", "csv", "import csv", "rows", "schema", "select"]),
        ("spreadsheet", ["spreadsheet", "excel", "xlsx", "workbook", "cells", "columns", "chart data", "pivot"]),
        ("mcp_connections", ["mcp", "connect service", "integration"]),
        ("agent_fast_mode", ["fast mode", "parallel", "team", "fast_mode", "simultaneous", "concurrent"]),
        ("agent_network", ["network", "peer", "client", "collaborator", "telegram peer", "slack peer", "send to client", "report progress"])
    ]

    /// Returns a filtered set of tool definitions based on user intent. The filter is:
    /// 1. Always include the core set above.
    /// 2. Add all tools from any app whose keywords appear in the user message.
    /// 3. Add any tool that has been called in the last `recentToolCallNames` turns
    ///    (so a mid-task continuation never loses access to the tools it just used).
    /// 4. Always include tools from `AgentToolProvider` (memory, persona, soul, etc.)
    ///    because the agent meta-tools are tiny and frequently needed.
    /// Returns true when the user message contains at least one intent keyword
    /// that signals a tool might be needed. Used by callers to decide whether
    /// trivial queries should be sent with zero tools (pure conversational) or
    /// a filtered set.
    func messageHasToolIntent(_ userMessage: String) -> Bool {
        let lower = userMessage.lowercased()
        // Also check for action verbs that imply tool use even without a specific app keyword
        let actionVerbs = ["search", "find", "look up", "lookup", "show me", "get me",
                           "download", "upload", "create", "delete", "remove", "send",
                           "weather", "news", "stock", "price", "calculate"]
        if actionVerbs.contains(where: { lower.contains($0) }) { return true }
        for (_, words) in Self.intentKeywords {
            if words.contains(where: { lower.contains($0) }) { return true }
        }
        return false
    }

    func relevantToolDefinitions(
        for userMessage: String,
        format: ToolDefinitionFormat,
        recentToolCallNames: Set<String> = [],
        trivial: Bool = false
    ) -> [[String: Any]] {
        // For trivial queries with no tool intent (greetings, simple facts, math,
        // definitions), send zero tools. This drops token usage from ~3000 to ~50.
        if trivial && !messageHasToolIntent(userMessage) && recentToolCallNames.isEmpty {
            return []
        }

        let enabled = enabledProviderIDs()
        let lower = userMessage.lowercased()

        // Decide which app IDs are "in scope" for this turn.
        var appsInScope: Set<String> = []
        for (appID, words) in Self.intentKeywords {
            if words.contains(where: { lower.contains($0) }) {
                appsInScope.insert(appID)
            }
        }

        // Helper: a tool definition's first key is the tool name in both formats.
        func toolName(of def: [String: Any]) -> String? {
            if let name = def["name"] as? String { return name } // Anthropic
            if let fn = def["function"] as? [String: Any], let name = fn["name"] as? String { return name } // OpenAI
            return nil
        }

        var defs: [[String: Any]] = []
        for (appID, provider) in providers {
            // Agent meta-tools (memory, persona, etc.) are included for standard+
            // requests but skipped for trivial turns to avoid burning thousands of
            // tokens on plan/goal/verification/collab tools the model won't use.
            let isAgentTool = provider is AgentToolProvider
            if trivial && isAgentTool { continue }
            let inScope = appsInScope.contains(appID) || isAgentTool
            // Plugin/MCP tools live under the "plugins" app id — include if any plugin
            // tool was called recently (mid-task) or if the user mentioned MCP/plugins.
            let isPlugin = appID == "plugins" || appID == "plugin_bridge"

            // Skip apps the user has disabled entirely.
            guard enabled.contains(appID) || isAgentTool else { continue }

            // For trivial queries with tool intent, only include tools from
            // apps that matched intent keywords — skip the broad core set.
            let providerDefs = provider.toolDefinitions(format: format)
            for def in providerDefs {
                let name = toolName(of: def) ?? ""
                let isCore = trivial ? false : Self.coreToolNames.contains(name)
                let wasRecentlyUsed = recentToolCallNames.contains(name)
                if isCore || inScope || wasRecentlyUsed || (isPlugin && wasRecentlyUsed) {
                    defs.append(def)
                }
            }
        }

        return defs
    }

    /// Parse a raw JSON tool-arguments blob into `[String: ToolValue]`, validating
    /// it against the registered tool's JSON Schema and asking `repairService` to
    /// fix it if parsing or validation fails. Always returns a dict (empty on
    /// total failure) so callers don't crash on malformed model output.
    ///
    /// Wired into every provider parse path in `AssistantService`
    /// (parseAnthropic, parseOpenAI, parseGoogle, plus their streaming
    /// counterparts) so weak local models that emit partial or malformed JSON
    /// can be transparently corrected.
    func parseToolArguments(name: String, rawJSON: String) async -> [String: ToolValue] {
        let trimmed = rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }

        let schema = schemaForTool(name: name)
        if let repair = repairService {
            if let dict = await repair.repairJSON(
                rawJSON: trimmed,
                schema: schema,
                context: "tool \(name)"
            ) {
                return dict.mapValues { ToolValue.from(jsonObject: $0) }
            }
            // Fall through to best-effort lenient parse on total repair failure.
        }
        if let data = trimmed.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return dict.mapValues { ToolValue.from(jsonObject: $0) }
        }
        return [:]
    }

    /// Look up the JSON Schema for a registered tool by name. Walks every
    /// provider in Anthropic format because that format exposes `input_schema`
    /// directly. Returns nil if the tool is unknown or has no schema.
    func schemaForTool(name: String) -> [String: Any]? {
        for (_, provider) in providers {
            let defs = provider.toolDefinitions(format: .anthropic)
            for def in defs where (def["name"] as? String) == name {
                return def["input_schema"] as? [String: Any]
            }
        }
        return nil
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        // ── Shadow mode (Feature 15) ─────────────────────────────────────
        // When shadow mode is on, every tool call is intercepted, recorded
        // into the VM state's shadow buffer, and answered with a synthetic
        // "would have…" payload. The real provider is never invoked, so the
        // model can rehearse a destructive-looking task end-to-end without
        // touching the filesystem, network, or VM. The blocked-tool guard
        // is intentionally still honored — even shadow mode shouldn't let
        // a `share_credentials` style tool run.
        if let vm = vmState, vm.shadowMode {
            if let matrix = permissionMatrix, matrix.rules.contains(where: {
                $0.level == .blocked && Self.matchesPattern($0.toolPattern, name: call.name)
            }) {
                return ToolResultPayload(
                    toolCallID: call.id,
                    content: "[SHADOW] Tool '\(call.name)' is blocked by policy and would not run even outside shadow mode.",
                    isError: true
                )
            }
            let description = describeToolCall(call)
            vm.recordShadowCall(call, describedAs: description)
            let synthetic = synthesizeShadowResponse(call: call, description: description)
            // Note: we deliberately do NOT log a toolCall event here.
            // AssistantService.send() emits its own event for every tool call
            // and stamps `shadow: true` into its metadata when shadowMode is on,
            // which avoids a duplicate row in the activity panel.
            return ToolResultPayload(toolCallID: call.id, content: synthetic, isError: false)
        }

        // Check if the tool is blocked by the permission matrix
        if let matrix = permissionMatrix, matrix.isBlocked(for: call.name) {
            return ToolResultPayload(toolCallID: call.id, content: "Tool '\(call.name)' is blocked by permission policy.", isError: true)
        }

        guard let p = provider(for: call.name) else {
            return ToolResultPayload(toolCallID: call.id, content: "Unknown tool: \(call.name)", isError: true)
        }

        // ── Cache lookup ─────────────────────────────────────────────────
        // For cacheable tools, ask the cache first. A hit short-circuits
        // dispatch entirely and emits a single `cached: true` event so the
        // audit panel shows what was served from memory vs. re-fetched.
        let policy = cachePolicy(for: call.name)
        if policy != .none {
            if let cached = await resultCache.get(toolName: call.name, arguments: call.arguments) {
                eventStore?.log(AgentEvent(
                    type: .toolCall,
                    level: .userFacing,
                    toolName: call.name,
                    outputStatus: !cached.isError,
                    durationMs: 0,
                    metadata: ["cached": "true"]
                ))
                // Re-key the cached payload to this call's id so the assistant
                // service can match it back to the originating tool call.
                return ToolResultPayload(
                    toolCallID: call.id,
                    content: cached.content,
                    isError: cached.isError,
                    cached: true
                )
            }
        }

        let result = await p.execute(call)

        // ── Cache write + auto-invalidate ────────────────────────────────
        if policy != .none, !result.isError {
            await resultCache.put(
                toolName: call.name,
                arguments: call.arguments,
                payload: result,
                policy: policy
            )
        }
        // Any successful filesystem mutation invalidates downstream reads.
        if Self.fileWriteTools.contains(call.name), !result.isError {
            let path = call.arguments["path"]?.stringValue
                ?? call.arguments["to"]?.stringValue
                ?? ""
            if !path.isEmpty {
                await resultCache.invalidateFilesRead(matchingPath: path)
            }
            // `files_move` carries the source path under "from" — that read is
            // also stale.
            if call.name == "files_move", let from = call.arguments["from"]?.stringValue {
                await resultCache.invalidateFilesRead(matchingPath: from)
            }
        }

        return result
    }

    /// Like `execute(_:)` but skips the permission-matrix `isBlocked` check.
    /// Used by `CodeActRPCWatcher` to dispatch nested tool calls that
    /// originated inside an already-approved `python_act` block — re-checking
    /// the matrix per-call would prompt the user for every line of Python.
    /// Shadow mode, the result cache, and cache invalidation are still honored.
    func executeBypassingMatrix(_ call: ToolCall) async -> ToolResultPayload {
        // Shadow mode is honored — even bypassed tool calls inside python_act
        // should be intercepted when the user is dry-running. Mirrors the
        // logic at the top of `execute(_:)`.
        if let vm = vmState, vm.shadowMode {
            let description = describeToolCall(call)
            vm.recordShadowCall(call, describedAs: description)
            let synthetic = synthesizeShadowResponse(call: call, description: description)
            return ToolResultPayload(toolCallID: call.id, content: synthetic, isError: false)
        }

        guard let p = provider(for: call.name) else {
            return ToolResultPayload(toolCallID: call.id, content: "Unknown tool: \(call.name)", isError: true)
        }

        // Cache lookup — same shape as `execute(_:)`.
        let policy = cachePolicy(for: call.name)
        if policy != .none {
            if let cached = await resultCache.get(toolName: call.name, arguments: call.arguments) {
                eventStore?.log(AgentEvent(
                    type: .toolCall,
                    level: .userFacing,
                    toolName: call.name,
                    outputStatus: !cached.isError,
                    durationMs: 0,
                    metadata: ["cached": "true", "origin": "codeact"]
                ))
                return ToolResultPayload(
                    toolCallID: call.id,
                    content: cached.content,
                    isError: cached.isError,
                    cached: true
                )
            }
        }

        let result = await p.execute(call)

        if policy != .none, !result.isError {
            await resultCache.put(
                toolName: call.name,
                arguments: call.arguments,
                payload: result,
                policy: policy
            )
        }
        if Self.fileWriteTools.contains(call.name), !result.isError {
            let path = call.arguments["path"]?.stringValue
                ?? call.arguments["to"]?.stringValue
                ?? ""
            if !path.isEmpty {
                await resultCache.invalidateFilesRead(matchingPath: path)
            }
            if call.name == "files_move", let from = call.arguments["from"]?.stringValue {
                await resultCache.invalidateFilesRead(matchingPath: from)
            }
        }

        return result
    }

    func requiresApproval(_ call: ToolCall) -> Bool {
        // Use permission matrix if available (4-tier model)
        if let matrix = permissionMatrix {
            return matrix.requiresConfirmation(for: call.name)
        }
        // Fallback to legacy behavior
        guard settingsStore.settings.needsApprovalForActions else { return false }
        guard let p = provider(for: call.name) else { return true }
        return !p.isReadOnly(call.name)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        provider(for: call.name)?.describeToolCall(call) ?? call.name
    }

    func appID(for toolName: String) -> String? { provider(for: toolName)?.appID }

    func allToolNames() -> [String] {
        let enabled = enabledProviderIDs()
        return providers
            .filter { enabled.contains($0.key) || $0.value is AgentToolProvider }
            .flatMap { $0.value.providedToolNames }
    }

    private func provider(for toolName: String) -> (any VMAppToolProvider)? {
        let enabled = enabledProviderIDs()
        // First check enabled VM apps, then check agent tools (which are always enabled)
        return providers.values.first { provider in
            (enabled.contains(provider.appID) || provider is AgentToolProvider) &&
            provider.providedToolNames.contains(toolName)
        }
    }

    private func enabledProviderIDs() -> Set<String> {
        Set(settingsStore.settings.enabledAppIDs)
    }

    // MARK: - Shadow Mode helpers (Feature 15)

    /// Render a synthetic tool result that the model can parse as success.
    /// Includes the tool name, description, and a pretty-printed dump of the
    /// arguments so the agent has enough context to plan the next step as it
    /// would in a real run.
    private func synthesizeShadowResponse(call: ToolCall, description: String) -> String {
        var lines: [String] = []
        lines.append("[SHADOW] No real action was taken — shadow mode is on.")
        lines.append("Would have called: \(call.name)")
        if !description.isEmpty && description != call.name {
            lines.append("Intent: \(description)")
        }
        if !call.arguments.isEmpty {
            lines.append("Arguments:")
            let sorted = call.arguments.keys.sorted()
            for key in sorted {
                guard let value = call.arguments[key] else { continue }
                let preview = String(value.description.prefix(280))
                lines.append("  \(key): \(preview)")
            }
        }
        // Hint to the model so it doesn't fabricate further details about the
        // result. The model is told (via system prompt) that shadow mode is a
        // dry run; this line is a per-tool reminder.
        lines.append("Result: simulated success. Plan the next step as if this had succeeded.")
        return lines.joined(separator: "\n")
    }

    /// Tiny static glob matcher used by the shadow-mode blocked-tool guard so
    /// it doesn't have to call into the matrix's `permissionLevel(for:)`
    /// (which would itself collapse to `.auto` because shadow mode is on).
    fileprivate static func matchesPattern(_ pattern: String, name: String) -> Bool {
        if pattern == "*" { return true }
        if pattern == name { return true }
        if pattern.hasSuffix("*") {
            return name.hasPrefix(String(pattern.dropLast()))
        }
        if pattern.hasPrefix("*") {
            return name.hasSuffix(String(pattern.dropFirst()))
        }
        return false
    }
}
