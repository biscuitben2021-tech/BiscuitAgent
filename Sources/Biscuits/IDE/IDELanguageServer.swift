// IDELanguageServer.swift — Host-side LSP client. Single public entry point
// for every LSP round-trip: hover, definition, references, diagnostics,
// rename, code actions, and workspace/document lifecycle notifications.
// Location: Sources/Biscuits/v2/IDE/
//
// The actor sits above `IDELSPServerRegistry` (spawns/evicts servers) and
// `IDELSPServerProcess` (JSON-RPC send/receive). It:
//
//   1. Resolves every agent-supplied path through `WorkspaceHandle` so a
//      malicious `..` can never leave the workspace before hitting a
//      language server. See `IDELSPURIMapper.toURI`.
//   2. Translates LSP-native responses into the Biscuits-native types in
//      `IDELSPTypes.swift` so the editor UI and tool provider never see
//      raw dictionaries.
//   3. Fans out `publishDiagnostics` notifications into `diagnosticsCache`
//      so both the UI and the agent's `lsp_diagnostics` tool read from the
//      same snapshot.
//   4. Tracks which documents we've `didOpen`ed per server so the registry
//      can idle-evict correctly.
//
// Threading: `actor`, per the LSP plan's §0 concurrency rule.

import Foundation

actor IDELanguageServer {

    // MARK: - Dependencies

    /// Workspace handle: every path parameter is resolved through this
    /// before reaching a server. Mutated by `setWorkspace(_:)` when the
    /// user adopts a workspace mid-session — the server is idempotent on
    /// the same handle, so swapping handles is just a matter of clearing
    /// currently-open document bookkeeping.
    private var workspace: WorkspaceHandle?

    /// Registry: spawns and evicts language servers.
    private let registry: IDELSPServerRegistry

    /// Public cache of published diagnostics, keyed by URI. Exposed so
    /// SwiftUI views + tools can subscribe.
    let diagnosticsCache: IDEDiagnosticsCache

    /// Feature flag. When false, every public method returns a "disabled"
    /// sentinel (no-op notifications, empty query responses) and no server
    /// is ever spawned.
    private(set) var enabled: Bool

    // MARK: - Open-document bookkeeping

    /// For each URI we've `didOpen`ed, remember the language and the last
    /// version number we sent so `didChange` notifications carry a
    /// monotonically increasing `version` field.
    private struct OpenDoc {
        let language: String
        var version: Int
    }
    private var openDocuments: [String: OpenDoc] = [:]

    /// Workspace root for the current session. Captured on the first
    /// `didOpen` — the registry only spawns servers once a root is known.
    private var workspaceRoot: URL?

    // MARK: - Init

    init(workspace: WorkspaceHandle?, enabled: Bool = true) {
        self.workspace = workspace
        self.registry = IDELSPServerRegistry()
        self.diagnosticsCache = IDEDiagnosticsCache()
        self.enabled = enabled
    }

    /// Toggle the LSP subsystem on or off at runtime. Off clears the
    /// diagnostics cache and shuts down every running server so the UI
    /// drops squiggles cleanly.
    func setEnabled(_ value: Bool) async {
        guard enabled != value else { return }
        enabled = value
        if !value {
            await diagnosticsCache.clearAll()
            await registry.stopAll()
            openDocuments.removeAll()
        }
    }

    // MARK: - Workspace root

    /// Called by the IDE once the user opens a workspace. Stashes the root
    /// so the first `didOpen` can initialise the matching server with the
    /// right rootUri.
    func setWorkspaceRoot(_ url: URL) {
        workspaceRoot = url
    }

    /// Adopt a new workspace handle. If the root URL differs from the
    /// current one, every running server is shut down and the open-doc
    /// bookkeeping is cleared — those servers were initialised for a
    /// different root and can't be reused.
    func setWorkspace(_ handle: WorkspaceHandle?) async {
        let newRoot: URL?
        if let handle { newRoot = await MainActor.run { handle.rootURL } }
        else { newRoot = nil }

        // If the root hasn't changed, keep everything running.
        if workspaceRoot == newRoot {
            workspace = handle
            return
        }

        // Root changed — reset.
        workspace = handle
        workspaceRoot = newRoot
        openDocuments.removeAll()
        await diagnosticsCache.clearAll()
        await registry.stopAll()
    }

    // MARK: - Document lifecycle

    /// Notify the server that a file has been opened. Spawns the server
    /// on first call for the language.
    func didOpen(relativePath: String, text: String) async throws {
        guard enabled else { return }

        let uri = try await mapPath(relativePath)
        let language = LanguageID.from(path: relativePath)
        guard language != .unknown else { return }

        // rust-analyzer workspace quirk — needs Cargo.toml at root. Skip
        // early so we don't spawn a server that'll fail to index.
        if language == .rust, await !hasRustWorkspace() {
            BiscuitsLog.vm.debug("Skipping rust-analyzer: no Cargo.toml at workspace root")
            return
        }

        let server = try await spawnServerIfNeeded(for: language)
        guard let server else {
            // Binary not installed — silent skip is correct.
            return
        }

        let langID = language.rawValue
        let params: [String: Any] = [
            "textDocument": [
                "uri": uri,
                "languageId": langID,
                "version": 1,
                "text": text
            ]
        ]
        try await server.notify(method: "textDocument/didOpen", params: params)
        openDocuments[uri] = OpenDoc(language: langID, version: 1)
        await registry.didOpenDocument(language: langID)
    }

    /// Notify the server that a file's content changed. Increments the
    /// per-document version counter so out-of-order deliveries stay
    /// distinguishable on the server side.
    func didChange(relativePath: String, text: String) async throws {
        guard enabled else { return }

        let uri = try await mapPath(relativePath)
        guard var doc = openDocuments[uri] else {
            // Never opened this URI with this server. Harmless — just drop.
            return
        }
        doc.version += 1
        openDocuments[uri] = doc

        guard let server = await registry.server(for: doc.language) else { return }

        let params: [String: Any] = [
            "textDocument": ["uri": uri, "version": doc.version],
            "contentChanges": [["text": text]]
        ]
        try await server.notify(method: "textDocument/didChange", params: params)
    }

    /// Notify the server that a file has been closed.
    func didClose(relativePath: String) async throws {
        guard enabled else { return }

        let uri = try await mapPath(relativePath)
        guard let doc = openDocuments.removeValue(forKey: uri) else { return }

        if let server = await registry.server(for: doc.language) {
            let params: [String: Any] = ["textDocument": ["uri": uri]]
            try await server.notify(method: "textDocument/didClose", params: params)
        }
        await registry.didCloseDocument(language: doc.language)
        await diagnosticsCache.clear(uri: uri)
    }

    // MARK: - Queries

    /// `textDocument/hover` — returns the hover tooltip content for a
    /// position, or nil if the server has nothing to say.
    func hover(relativePath: String, line: Int, character: Int) async throws -> LSPHover? {
        guard enabled else { return nil }
        guard let server = try await activeServer(for: relativePath) else { return nil }
        let uri = try await mapPath(relativePath)
        let params: [String: Any] = [
            "textDocument": ["uri": uri],
            "position": LSPPosition(line: line, character: character).toJSON()
        ]
        let response = try await server.request(method: "textDocument/hover", params: params, timeout: 3.0)
        return parseHover(response.result)
    }

    /// `textDocument/definition` — returns the list of locations where the
    /// symbol at the given position is defined. Most calls return 0 or 1
    /// results; overloaded functions can return more.
    func definition(relativePath: String, line: Int, character: Int) async throws -> [LSPLocation] {
        guard enabled else { return [] }
        guard let server = try await activeServer(for: relativePath) else { return [] }
        let uri = try await mapPath(relativePath)
        let params: [String: Any] = [
            "textDocument": ["uri": uri],
            "position": LSPPosition(line: line, character: character).toJSON()
        ]
        let response = try await server.request(method: "textDocument/definition", params: params, timeout: 5.0)
        return parseLocations(response.result)
    }

    /// `textDocument/references` — all usage sites of the symbol at a
    /// position. `includeDeclaration` matches the LSP parameter of the
    /// same name.
    func references(
        relativePath: String,
        line: Int,
        character: Int,
        includeDeclaration: Bool
    ) async throws -> [LSPLocation] {
        guard enabled else { return [] }
        guard let server = try await activeServer(for: relativePath) else { return [] }
        let uri = try await mapPath(relativePath)
        let params: [String: Any] = [
            "textDocument": ["uri": uri],
            "position": LSPPosition(line: line, character: character).toJSON(),
            "context": ["includeDeclaration": includeDeclaration]
        ]
        let response = try await server.request(method: "textDocument/references", params: params, timeout: 10.0)
        return parseLocations(response.result)
    }

    /// `textDocument/documentSymbol` — list of symbols in a single file.
    func documentSymbols(relativePath: String) async throws -> [LSPSymbol] {
        guard enabled else { return [] }
        guard let server = try await activeServer(for: relativePath) else { return [] }
        let uri = try await mapPath(relativePath)
        let params: [String: Any] = ["textDocument": ["uri": uri]]
        let response = try await server.request(method: "textDocument/documentSymbol", params: params, timeout: 5.0)
        return parseSymbols(response.result, uri: uri)
    }

    /// `workspace/symbol` — fuzzy search for symbols across the workspace.
    /// `limit` caps how many results the UI asks for, but the server isn't
    /// required to honour it — we truncate on the receiving side.
    func workspaceSymbols(query: String, limit: Int) async throws -> [LSPSymbol] {
        guard enabled else { return [] }
        // BUG FIX (non-deterministic server selection): `openDocuments` is
        // a dictionary whose iteration order is undefined. In a polyglot
        // project (Python + TypeScript + Rust) the previous implementation
        // could hit a different server every call, leaving the agent with
        // inconsistent results. Sort the languages so the choice is at
        // least repeatable. A future iteration should broadcast to every
        // running server and merge; this is the minimum-viable fix.
        let languages = Set(openDocuments.values.map { $0.language }).sorted()
        guard let language = languages.first else { return [] }
        guard let server = await registry.server(for: language) else { return [] }

        let params: [String: Any] = ["query": query]
        let response = try await server.request(method: "workspace/symbol", params: params, timeout: 5.0)
        let all = parseSymbols(response.result, uri: "")
        return Array(all.prefix(limit))
    }

    /// Read the current diagnostics snapshot for a file. Served directly
    /// from the cache — the server publishes unprompted, so there's no
    /// round-trip cost.
    func diagnostics(for relativePath: String) async -> [LSPDiagnostic] {
        guard enabled else { return [] }
        do {
            let uri = try await mapPath(relativePath)
            return await diagnosticsCache.snapshot(for: uri)
        } catch {
            return []
        }
    }

    /// Subscribe to diagnostic updates for a workspace-relative path. Maps the
    /// path to a URI inside the actor (so the view doesn't need a workspace
    /// handle) and returns the cache's `AsyncStream` keyed on that URI.
    /// Returns nil when the path can't be mapped (no workspace, escape attempt).
    func diagnosticsStream(for relativePath: String) async -> AsyncStream<[LSPDiagnostic]>? {
        guard enabled else { return nil }
        do {
            let uri = try await mapPath(relativePath)
            return await diagnosticsCache.stream(for: uri)
        } catch {
            return nil
        }
    }

    // MARK: - Completion

    /// `textDocument/completion` — fetch completion suggestions at the given
    /// position. Returns an empty array if the server has no suggestions, the
    /// language is unsupported, or the LSP is disabled. Server responses can
    /// be a flat array (`CompletionItem[]`) or a `CompletionList` envelope —
    /// both shapes are handled.
    func completion(
        relativePath: String,
        line: Int,
        character: Int,
        limit: Int = 50
    ) async throws -> [LSPCompletionItem] {
        guard enabled else { return [] }
        guard let server = try await activeServer(for: relativePath) else { return [] }
        let uri = try await mapPath(relativePath)
        let params: [String: Any] = [
            "textDocument": ["uri": uri],
            "position": LSPPosition(line: line, character: character).toJSON(),
            "context": ["triggerKind": 1]
        ]
        let response = try await server.request(method: "textDocument/completion", params: params, timeout: 5.0)
        let items = parseCompletion(response.result)
        if items.count <= limit { return items }
        return Array(items.prefix(limit))
    }

    // MARK: - Rename / Code action (compute preview only)

    /// `textDocument/rename` — computes the preview edit without applying
    /// it. The caller (VMLSPApp's `lsp_rename` tool) surfaces the
    /// `WorkspaceEdit` as a confirm-tier prompt; the edit is applied only
    /// after user confirmation.
    func previewRename(
        relativePath: String,
        line: Int,
        character: Int,
        newName: String
    ) async throws -> LSPWorkspaceEdit {
        guard enabled else { return LSPWorkspaceEdit(changes: [:]) }
        guard let server = try await activeServer(for: relativePath) else {
            return LSPWorkspaceEdit(changes: [:])
        }
        let uri = try await mapPath(relativePath)
        let params: [String: Any] = [
            "textDocument": ["uri": uri],
            "position": LSPPosition(line: line, character: character).toJSON(),
            "newName": newName
        ]
        let response = try await server.request(method: "textDocument/rename", params: params, timeout: 10.0)
        return parseWorkspaceEdit(response.result)
    }

    /// `textDocument/codeAction` — fetches available code actions for a
    /// range. The agent's `lsp_code_action` tool passes the result through
    /// the same confirm-tier flow as rename.
    func codeActions(
        relativePath: String,
        range: LSPRange,
        kind: String?
    ) async throws -> [[String: Any]] {
        guard enabled else { return [] }
        guard let server = try await activeServer(for: relativePath) else { return [] }
        let uri = try await mapPath(relativePath)
        var context: [String: Any] = ["diagnostics": []]
        if let kind { context["only"] = [kind] }
        let params: [String: Any] = [
            "textDocument": ["uri": uri],
            "range": range.toJSON(),
            "context": context
        ]
        let response = try await server.request(method: "textDocument/codeAction", params: params, timeout: 5.0)
        if let arr = response.result as? [[String: Any]] { return arr }
        return []
    }

    // MARK: - Internal helpers

    /// Map a relative path to a URI, with the workspace safety check baked
    /// in. Bridges to the MainActor-only `IDELSPURIMapper.toURI`.
    private func mapPath(_ relativePath: String) async throws -> String {
        let workspace = self.workspace
        return try await MainActor.run {
            try IDELSPURIMapper.toURI(relativePath, workspace: workspace)
        }
    }

    /// Spawn (or return) the server for a language. Wires the notification
    /// handler that fans `publishDiagnostics` into the cache.
    private func spawnServerIfNeeded(for language: LanguageID) async throws -> IDELSPServerProcess? {
        let root: URL
        if let existing = workspaceRoot {
            root = existing
        } else if let workspace {
            root = await MainActor.run { workspace.rootURL }
            workspaceRoot = root
        } else {
            throw LSPError.workspaceNotOpen
        }

        let cache = diagnosticsCache
        let onNotification: (LSPMessage) -> Void = { [cache] message in
            guard message.method == "textDocument/publishDiagnostics",
                  let params = message.params,
                  let uri = params["uri"] as? String,
                  let raw = params["diagnostics"] as? [[String: Any]] else { return }
            let parsed = raw.compactMap(Self.parseSingleDiagnostic)
            Task { await cache.publish(uri: uri, diagnostics: parsed) }
        }

        return try await registry.startIfNeeded(
            language: language.rawValue,
            workspaceRoot: root,
            onNotification: onNotification
        )
    }

    /// Fetch the running server for a URI. Returns nil if no server is up
    /// (so callers can quietly return empty results instead of throwing).
    private func activeServer(for relativePath: String) async throws -> IDELSPServerProcess? {
        let uri = try await mapPath(relativePath)
        guard let doc = openDocuments[uri] else { return nil }
        return await registry.server(for: doc.language)
    }

    /// Check whether the workspace has a Cargo.toml at the root. rust-analyzer
    /// refuses to function without one, so we skip the spawn entirely.
    private func hasRustWorkspace() async -> Bool {
        let root: URL?
        if let existing = workspaceRoot {
            root = existing
        } else if let workspace {
            root = await MainActor.run { workspace.rootURL }
        } else {
            root = nil
        }
        guard let root else { return false }
        let cargoPath = root.appendingPathComponent("Cargo.toml").path
        return FileManager.default.fileExists(atPath: cargoPath)
    }

    // MARK: - Parsing LSP responses

    private func parseHover(_ result: Any?) -> LSPHover? {
        guard let dict = result as? [String: Any] else { return nil }
        let contents = Self.flattenHoverContents(dict["contents"])
        guard !contents.isEmpty else { return nil }
        let range = LSPRange.fromJSON(dict["range"] as? [String: Any])
        return LSPHover(contents: contents, range: range)
    }

    /// Hover contents in the LSP spec can be a string, `MarkupContent`, or
    /// an array of either. Collapse all of it into a single markdown-ish
    /// string so the UI doesn't have to care.
    private static func flattenHoverContents(_ value: Any?) -> String {
        if let s = value as? String { return s }
        if let dict = value as? [String: Any] {
            if let v = dict["value"] as? String { return v }
        }
        if let arr = value as? [Any] {
            return arr.map { flattenHoverContents($0) }.joined(separator: "\n\n")
        }
        return ""
    }

    private func parseLocations(_ result: Any?) -> [LSPLocation] {
        if let single = result as? [String: Any],
           let location = Self.parseSingleLocation(single) {
            return [location]
        }
        if let arr = result as? [[String: Any]] {
            return arr.compactMap(Self.parseSingleLocation)
        }
        return []
    }

    private static func parseSingleLocation(_ dict: [String: Any]) -> LSPLocation? {
        guard let uri = dict["uri"] as? String,
              let rangeDict = dict["range"] as? [String: Any],
              let range = LSPRange.fromJSON(rangeDict) else { return nil }
        return LSPLocation(uri: uri, range: range)
    }

    private func parseSymbols(_ result: Any?, uri fallbackURI: String) -> [LSPSymbol] {
        guard let arr = result as? [[String: Any]] else { return [] }
        var out: [LSPSymbol] = []
        for entry in arr {
            if let sym = Self.parseSymbolEntry(entry, fallbackURI: fallbackURI) {
                out.append(sym)
            }
        }
        return out
    }

    private static func parseSymbolEntry(_ dict: [String: Any], fallbackURI: String) -> LSPSymbol? {
        guard let name = dict["name"] as? String else { return nil }
        let kindRaw = (dict["kind"] as? Int) ?? 99
        let kind = LSPSymbolKind(rawValue: kindRaw) ?? .other

        // Two shapes per LSP spec:
        //   SymbolInformation: has `location.uri` and `location.range`.
        //   DocumentSymbol:    has `range` and `selectionRange` directly.
        if let location = dict["location"] as? [String: Any],
           let uri = location["uri"] as? String,
           let rangeDict = location["range"] as? [String: Any],
           let range = LSPRange.fromJSON(rangeDict) {
            let container = dict["containerName"] as? String
            return LSPSymbol(
                name: name,
                detail: nil,
                kind: kind,
                range: range,
                selectionRange: nil,
                containerName: container,
                uri: uri
            )
        }

        if let rangeDict = dict["range"] as? [String: Any],
           let range = LSPRange.fromJSON(rangeDict) {
            let selection = LSPRange.fromJSON(dict["selectionRange"] as? [String: Any])
            let detail = dict["detail"] as? String
            return LSPSymbol(
                name: name,
                detail: detail,
                kind: kind,
                range: range,
                selectionRange: selection,
                containerName: nil,
                uri: fallbackURI
            )
        }
        return nil
    }

    private static func parseSingleDiagnostic(_ dict: [String: Any]) -> LSPDiagnostic? {
        guard let rangeDict = dict["range"] as? [String: Any],
              let range = LSPRange.fromJSON(rangeDict),
              let message = dict["message"] as? String else { return nil }
        let severityRaw = (dict["severity"] as? Int) ?? 1
        let severity = LSPDiagnosticSeverity(rawValue: severityRaw) ?? .error
        let source = dict["source"] as? String
        let code: String?
        if let s = dict["code"] as? String { code = s }
        else if let n = dict["code"] as? Int { code = String(n) }
        else { code = nil }
        return LSPDiagnostic(
            range: range,
            severity: severity,
            source: source,
            message: message,
            code: code
        )
    }

    private func parseCompletion(_ result: Any?) -> [LSPCompletionItem] {
        // Two server response shapes per LSP spec:
        //   * `CompletionItem[]`        — flat array
        //   * `CompletionList`          — { items: [...], isIncomplete: Bool }
        let raw: [[String: Any]]
        if let arr = result as? [[String: Any]] {
            raw = arr
        } else if let list = result as? [String: Any],
                  let items = list["items"] as? [[String: Any]] {
            raw = items
        } else {
            return []
        }

        // Sort by server-supplied sortText when available (stable for equal
        // keys), else fall back to label. Some servers omit `sortText`.
        let parsed = raw.compactMap(Self.parseCompletionItem)
        return parsed.sorted { lhs, rhs in
            let l = lhs.sortText ?? lhs.label
            let r = rhs.sortText ?? rhs.label
            return l.localizedCaseInsensitiveCompare(r) == .orderedAscending
        }
    }

    private static func parseCompletionItem(_ dict: [String: Any]) -> LSPCompletionItem? {
        guard let label = dict["label"] as? String, !label.isEmpty else { return nil }
        let kindRaw = (dict["kind"] as? Int) ?? 1
        let kind = LSPCompletionKind(rawValue: kindRaw) ?? .other
        let detail = dict["detail"] as? String
        let docs: String?
        if let s = dict["documentation"] as? String {
            docs = s
        } else if let d = dict["documentation"] as? [String: Any],
                  let v = d["value"] as? String {
            docs = v
        } else {
            docs = nil
        }
        // Prefer `insertText`, then `textEdit.newText`, else fall back to label.
        let insertText: String
        if let s = dict["insertText"] as? String, !s.isEmpty {
            insertText = s
        } else if let edit = dict["textEdit"] as? [String: Any],
                  let s = edit["newText"] as? String {
            insertText = s
        } else {
            insertText = label
        }
        let sortText = dict["sortText"] as? String
        return LSPCompletionItem(
            label: label,
            kind: kind,
            detail: detail,
            documentation: docs,
            insertText: insertText,
            sortText: sortText
        )
    }

    private func parseWorkspaceEdit(_ result: Any?) -> LSPWorkspaceEdit {
        guard let dict = result as? [String: Any] else {
            return LSPWorkspaceEdit(changes: [:])
        }
        // Most servers return `changes: {uri: [TextEdit]}`. Newer servers
        // return `documentChanges: [TextDocumentEdit]`; we flatten both into
        // the simpler shape.
        if let changes = dict["changes"] as? [String: [[String: Any]]] {
            var out: [String: [LSPTextEdit]] = [:]
            for (uri, editDicts) in changes {
                out[uri] = editDicts.compactMap(Self.parseTextEdit)
            }
            return LSPWorkspaceEdit(changes: out)
        }
        if let documentChanges = dict["documentChanges"] as? [[String: Any]] {
            var out: [String: [LSPTextEdit]] = [:]
            for entry in documentChanges {
                guard let td = entry["textDocument"] as? [String: Any],
                      let uri = td["uri"] as? String,
                      let editDicts = entry["edits"] as? [[String: Any]] else { continue }
                let edits = editDicts.compactMap(Self.parseTextEdit)
                out[uri] = (out[uri] ?? []) + edits
            }
            return LSPWorkspaceEdit(changes: out)
        }
        return LSPWorkspaceEdit(changes: [:])
    }

    private static func parseTextEdit(_ dict: [String: Any]) -> LSPTextEdit? {
        guard let rangeDict = dict["range"] as? [String: Any],
              let range = LSPRange.fromJSON(rangeDict),
              let newText = dict["newText"] as? String else { return nil }
        return LSPTextEdit(range: range, newText: newText)
    }
}
