// VMLSPApp.swift — Agent-facing MCP tool provider for LSP.
// Location: Sources/Biscuits/v2/
//
// Exposes 8 tools to the agent:
//   lsp_hover, lsp_definition, lsp_references, lsp_document_symbols,
//   lsp_workspace_symbols, lsp_diagnostics, lsp_rename, lsp_code_action.
//
// Conforms to `AgentToolProvider` so the tools are always available to the
// agent regardless of `enabledAppIDs` — LSP intelligence is infrastructure,
// not an optional "app".
//
// Responses are hard-capped at 4KB-worth of JSON (~16KB serialised text) to
// stay well under typical model context budgets. References and workspace-
// symbol queries can exceed this; we truncate and append a `truncated`
// marker so the agent knows to refine the query.

import Foundation
import Combine

@MainActor
final class VMLSPApp: AgentToolProvider {

    // MARK: - Identity

    let appID: String = "lsp"
    let toolVersion: String = "1.0.0"

    // MARK: - Dependencies

    let lsp: IDELanguageServer
    /// Workspace handle — updated when the user adopts a workspace. Used
    /// only for URI-to-relative-path rendering in responses; the actual
    /// path-safety check happens inside the server actor via the URI mapper.
    weak var workspace: WorkspaceHandle?

    /// Max JSON-serialised bytes for a single tool response. Larger responses
    /// get truncated with a `truncated: true` marker.
    private static let responseByteCap: Int = 16 * 1024

    /// Settings observation so we can react when the user toggles
    /// `enableLSP` or adopts a workspace mid-session.
    private var cancellables: Set<AnyCancellable> = []

    // MARK: - Init

    init(lsp: IDELanguageServer, workspace: WorkspaceHandle?) {
        self.lsp = lsp
        self.workspace = workspace
    }

    /// Subscribe to the settings store so this provider can react to:
    ///   * `enableLSP` toggling on/off at runtime
    ///   * `workspaceRootPath` changing (user adopted a new workspace)
    /// Call once, typically from the bootstrap that creates the app.
    /// Idempotent on repeated calls — resubscription is a no-op.
    func observe(settingsStore: BiscuitsSettingsStore) {
        guard cancellables.isEmpty else { return }

        settingsStore.$settings
            .map(\.enableLSP)
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self else { return }
                let server = self.lsp
                Task { await server.setEnabled(enabled) }
            }
            .store(in: &cancellables)

        settingsStore.$settings
            .map(\.workspaceRootPath)
            .removeDuplicates()
            .sink { [weak self] rootPath in
                guard let self else { return }
                let trimmed = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                let handle = (try? WorkspaceHandle.load(from: trimmed)) ?? nil
                self.workspace = handle
                let server = self.lsp
                Task { await server.setWorkspace(handle) }
            }
            .store(in: &cancellables)
    }

    // MARK: - VMAppToolProvider conformance

    var providedToolNames: [String] {
        [
            "lsp_hover",
            "lsp_definition",
            "lsp_references",
            "lsp_document_symbols",
            "lsp_workspace_symbols",
            "lsp_diagnostics",
            "lsp_completion",
            "lsp_rename",
            "lsp_code_action"
        ]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(
                name: "lsp_hover",
                description: "Get type, signature, and documentation at a file position. Uses the language server — much richer than simple grep. Prefer this over reading the whole file when the user asks 'what type is X' or 'what does Y return'.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative file path"),
                    "line": h.intProp("0-indexed line number"),
                    "character": h.intProp("0-indexed character offset (UTF-16 code units)")
                ], required: ["path", "line", "character"]),
                format: format
            ),
            h.tool(
                name: "lsp_definition",
                description: "Find where the symbol at a given position is defined. Much more accurate than text search — follows compiler-level resolution. Returns up to 10 locations for overloaded symbols.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative file path"),
                    "line": h.intProp("0-indexed line number"),
                    "character": h.intProp("0-indexed character offset")
                ], required: ["path", "line", "character"]),
                format: format
            ),
            h.tool(
                name: "lsp_references",
                description: "Find every place a symbol is used across the codebase. Use this instead of grep — it understands scoping, shadowing, and imports. Capped at 50 results; large queries return next_cursor for pagination.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative file path"),
                    "line": h.intProp("0-indexed line number"),
                    "character": h.intProp("0-indexed character offset"),
                    "include_declaration": h.boolProp("Include the declaration site in results (default: false)")
                ], required: ["path", "line", "character"]),
                format: format
            ),
            h.tool(
                name: "lsp_document_symbols",
                description: "List every symbol (function, class, method, variable) declared in a single file. Faster than scanning the file line-by-line. Capped at 200 symbols per file.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative file path")
                ], required: ["path"]),
                format: format
            ),
            h.tool(
                name: "lsp_workspace_symbols",
                description: "Fuzzy search for a symbol across the entire workspace. Use this when the user asks to 'find the HTTPClient class' and you don't know where it lives. Capped at 50 results.",
                schema: h.schema(properties: [
                    "query": h.stringProp("Fuzzy symbol name to search for"),
                    "limit": h.intProp("Max results to return (1-50, default 25)")
                ], required: ["query"]),
                format: format
            ),
            h.tool(
                name: "lsp_diagnostics",
                description: "List all type errors, warnings, and hints reported by the language server for a file. Always prefer this over guessing — if the user says 'there's a type error in foo.py', call this, don't read the file.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative file path")
                ], required: ["path"]),
                format: format
            ),
            h.tool(
                name: "lsp_completion",
                description: "Fetch completion suggestions at a file position. Use when the user asks 'what methods can I call on X' or for autocomplete-style queries. Returns up to 50 ranked items.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative file path"),
                    "line": h.intProp("0-indexed line number"),
                    "character": h.intProp("0-indexed character offset (UTF-16 code units)"),
                    "limit": h.intProp("Max suggestions to return (1-50, default 25)")
                ], required: ["path", "line", "character"]),
                format: format
            ),
            h.tool(
                name: "lsp_rename",
                description: "Compute a safe, multi-file rename preview for the symbol at a position. Returns the list of files that would change and a unified diff per file. DOES NOT APPLY the edit — the user must confirm. Always prefer this over find/replace for renaming symbols.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative file path"),
                    "line": h.intProp("0-indexed line number"),
                    "character": h.intProp("0-indexed character offset"),
                    "new_name": h.stringProp("New identifier to rename the symbol to")
                ], required: ["path", "line", "character", "new_name"]),
                format: format
            ),
            h.tool(
                name: "lsp_code_action",
                description: "Fetch available code actions (quick fixes, refactors, extract-method, etc.) for a range in a file. Returns the list without applying any of them — the user must confirm a specific action first.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative file path"),
                    "start_line": h.intProp("0-indexed start line"),
                    "start_character": h.intProp("0-indexed start character"),
                    "end_line": h.intProp("0-indexed end line"),
                    "end_character": h.intProp("0-indexed end character"),
                    "kind": h.stringProp("Optional: filter by action kind, e.g. 'quickfix' or 'refactor'")
                ], required: ["path", "start_line", "start_character", "end_line", "end_character"]),
                format: format
            )
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = AgentToolMetadata.measured(start: start, toolVersion: toolVersion)

        do {
            let text = try await runTool(input: input)
            return .success(.text(text), metadata: metadata)
        } catch let err as LSPError {
            return .failure(
                AgentToolError(
                    code: lspErrorCode(err),
                    message: err.localizedDescription,
                    retryable: lspErrorRetryable(err),
                    suggestedFix: nil
                ),
                metadata: metadata
            )
        } catch {
            return .failure(
                AgentToolError(
                    code: "LSP_ERROR",
                    message: error.localizedDescription,
                    retryable: false,
                    suggestedFix: nil
                ),
                metadata: metadata
            )
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "lsp_hover":
            return "Look up hover info at \(call.arguments["path"]?.stringValue ?? "?")"
        case "lsp_definition":
            return "Go to definition in \(call.arguments["path"]?.stringValue ?? "?")"
        case "lsp_references":
            return "Find references in \(call.arguments["path"]?.stringValue ?? "?")"
        case "lsp_document_symbols":
            return "List symbols in \(call.arguments["path"]?.stringValue ?? "?")"
        case "lsp_workspace_symbols":
            return "Search symbol: \(call.arguments["query"]?.stringValue ?? "?")"
        case "lsp_diagnostics":
            return "Check diagnostics for \(call.arguments["path"]?.stringValue ?? "?")"
        case "lsp_completion":
            return "Fetch completions in \(call.arguments["path"]?.stringValue ?? "?")"
        case "lsp_rename":
            return "Rename to '\(call.arguments["new_name"]?.stringValue ?? "?")' in \(call.arguments["path"]?.stringValue ?? "?")"
        case "lsp_code_action":
            return "Code actions in \(call.arguments["path"]?.stringValue ?? "?")"
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // Everything the LSP provider exposes is read-only. rename and
        // code_action COMPUTE the preview; they never apply it — the
        // permission matrix still marks them `.confirm` per the project guardrails §4.2.
        return true
    }

    func cachePolicy(for toolName: String) -> ToolCachePolicy {
        // Per-turn caching for read-only lookups. Skipping rename and
        // code_action because the underlying server state changes with
        // every edit, and the user explicitly wants a fresh preview.
        switch toolName {
        case "lsp_hover", "lsp_definition", "lsp_references",
             "lsp_document_symbols", "lsp_workspace_symbols",
             "lsp_diagnostics", "lsp_completion":
            return .perTurn
        default:
            return .none
        }
    }

    // MARK: - Routing

    private func runTool(input: AgentToolInput) async throws -> String {
        switch input.toolName {
        case "lsp_hover":          return try await runHover(input.parameters)
        case "lsp_definition":     return try await runDefinition(input.parameters)
        case "lsp_references":     return try await runReferences(input.parameters)
        case "lsp_document_symbols": return try await runDocumentSymbols(input.parameters)
        case "lsp_workspace_symbols": return try await runWorkspaceSymbols(input.parameters)
        case "lsp_diagnostics":    return try await runDiagnostics(input.parameters)
        case "lsp_completion":     return try await runCompletion(input.parameters)
        case "lsp_rename":         return try await runRename(input.parameters)
        case "lsp_code_action":    return try await runCodeAction(input.parameters)
        default:
            throw LSPError.protocolError("Unknown LSP tool: \(input.toolName)")
        }
    }

    // MARK: - Tool handlers

    private func runHover(_ args: [String: ToolValue]) async throws -> String {
        guard let path = args["path"]?.stringValue,
              let line = args["line"]?.intValue,
              let character = args["character"]?.intValue else {
            throw LSPError.protocolError("Missing path/line/character")
        }
        guard let hover = try await lsp.hover(relativePath: path, line: line, character: character) else {
            return "(no hover information)"
        }
        return cap(hover.contents)
    }

    private func runDefinition(_ args: [String: ToolValue]) async throws -> String {
        guard let path = args["path"]?.stringValue,
              let line = args["line"]?.intValue,
              let character = args["character"]?.intValue else {
            throw LSPError.protocolError("Missing path/line/character")
        }
        var locations = try await lsp.definition(relativePath: path, line: line, character: character)
        // Spec-capped at 10 per the permissions table.
        let truncated = locations.count > 10
        if truncated { locations = Array(locations.prefix(10)) }
        return cap(renderLocations(locations, truncated: truncated))
    }

    private func runReferences(_ args: [String: ToolValue]) async throws -> String {
        guard let path = args["path"]?.stringValue,
              let line = args["line"]?.intValue,
              let character = args["character"]?.intValue else {
            throw LSPError.protocolError("Missing path/line/character")
        }
        let includeDecl = args["include_declaration"]?.boolValue ?? false
        var results = try await lsp.references(
            relativePath: path,
            line: line,
            character: character,
            includeDeclaration: includeDecl
        )
        let limit = 50
        let truncated = results.count > limit
        if truncated { results = Array(results.prefix(limit)) }
        return cap(renderLocations(results, truncated: truncated))
    }

    private func runDocumentSymbols(_ args: [String: ToolValue]) async throws -> String {
        guard let path = args["path"]?.stringValue else {
            throw LSPError.protocolError("Missing path")
        }
        var symbols = try await lsp.documentSymbols(relativePath: path)
        let truncated = symbols.count > 200
        if truncated { symbols = Array(symbols.prefix(200)) }
        return cap(renderSymbols(symbols, truncated: truncated))
    }

    private func runWorkspaceSymbols(_ args: [String: ToolValue]) async throws -> String {
        guard let query = args["query"]?.stringValue else {
            throw LSPError.protocolError("Missing query")
        }
        let requested = args["limit"]?.intValue ?? 25
        let limit = max(1, min(requested, 50))
        var symbols = try await lsp.workspaceSymbols(query: query, limit: limit)
        let truncated = symbols.count > limit
        if truncated { symbols = Array(symbols.prefix(limit)) }
        return cap(renderSymbols(symbols, truncated: truncated))
    }

    private func runDiagnostics(_ args: [String: ToolValue]) async throws -> String {
        guard let path = args["path"]?.stringValue else {
            throw LSPError.protocolError("Missing path")
        }
        var diagnostics = await lsp.diagnostics(for: path)
        let truncated = diagnostics.count > 100
        if truncated { diagnostics = Array(diagnostics.prefix(100)) }
        if diagnostics.isEmpty { return "(no diagnostics)" }
        var lines: [String] = []
        for d in diagnostics {
            let pos = "\(d.range.start.line + 1):\(d.range.start.character + 1)"
            let src = d.source.map { "[\($0)]" } ?? ""
            lines.append("\(pos) \(d.severity.display) \(src) \(d.message)")
        }
        if truncated {
            lines.append("… truncated: \(diagnostics.count)+ diagnostics; refine query or fix earlier errors first")
        }
        return cap(lines.joined(separator: "\n"))
    }

    private func runCompletion(_ args: [String: ToolValue]) async throws -> String {
        guard let path = args["path"]?.stringValue,
              let line = args["line"]?.intValue,
              let character = args["character"]?.intValue else {
            throw LSPError.protocolError("Missing path/line/character")
        }
        let requested = args["limit"]?.intValue ?? 25
        let limit = max(1, min(requested, 50))
        let items = try await lsp.completion(
            relativePath: path,
            line: line,
            character: character,
            limit: limit
        )
        if items.isEmpty { return "(no completions)" }
        var lines: [String] = []
        for item in items {
            let detail = item.detail.map { "  — \($0)" } ?? ""
            lines.append("[\(item.kind.display)] \(item.label)\(detail)")
        }
        return cap(lines.joined(separator: "\n"))
    }

    private func runRename(_ args: [String: ToolValue]) async throws -> String {
        guard let path = args["path"]?.stringValue,
              let line = args["line"]?.intValue,
              let character = args["character"]?.intValue,
              let newName = args["new_name"]?.stringValue else {
            throw LSPError.protocolError("Missing path/line/character/new_name")
        }
        let edit = try await lsp.previewRename(
            relativePath: path,
            line: line,
            character: character,
            newName: newName
        )
        if edit.totalEdits == 0 {
            return "No rename preview was produced — the symbol may not be renameable from this position."
        }
        var lines: [String] = []
        lines.append("RENAME PREVIEW — NOT APPLIED. User confirmation required.")
        lines.append("Files affected: \(edit.affectedURIs.count)")
        lines.append("Total edits: \(edit.totalEdits)")
        for uri in edit.affectedURIs {
            guard let edits = edit.changes[uri] else { continue }
            let relative = IDELSPURIMapper.workspaceRelativePath(fromURI: uri, workspace: self.workspace) ?? uri
            lines.append("")
            lines.append("== \(relative) (\(edits.count) edit\(edits.count == 1 ? "" : "s")) ==")
            for edit in edits.prefix(10) {
                let pos = "\(edit.range.start.line + 1):\(edit.range.start.character + 1)"
                lines.append("  \(pos) → \"\(edit.newText)\"")
            }
            if edits.count > 10 {
                lines.append("  … \(edits.count - 10) more")
            }
        }
        return cap(lines.joined(separator: "\n"))
    }

    private func runCodeAction(_ args: [String: ToolValue]) async throws -> String {
        guard let path = args["path"]?.stringValue,
              let sl = args["start_line"]?.intValue,
              let sc = args["start_character"]?.intValue,
              let el = args["end_line"]?.intValue,
              let ec = args["end_character"]?.intValue else {
            throw LSPError.protocolError("Missing path/start/end")
        }
        let range = LSPRange(
            start: LSPPosition(line: sl, character: sc),
            end: LSPPosition(line: el, character: ec)
        )
        let kind = args["kind"]?.stringValue
        let actions = try await lsp.codeActions(relativePath: path, range: range, kind: kind)
        if actions.isEmpty { return "(no code actions available)" }
        var lines: [String] = []
        lines.append("AVAILABLE CODE ACTIONS — NOT APPLIED. User must confirm a specific action.")
        for (i, action) in actions.prefix(20).enumerated() {
            let title = (action["title"] as? String) ?? "(untitled action)"
            let k = (action["kind"] as? String) ?? ""
            lines.append("\(i + 1). [\(k)] \(title)")
        }
        if actions.count > 20 {
            lines.append("… \(actions.count - 20) more actions")
        }
        return cap(lines.joined(separator: "\n"))
    }

    // MARK: - Rendering helpers

    private func renderLocations(_ locations: [LSPLocation], truncated: Bool) -> String {
        if locations.isEmpty { return "(no results)" }
        var lines: [String] = []
        for loc in locations {
            let relative = IDELSPURIMapper.workspaceRelativePath(fromURI: loc.uri, workspace: workspace)
                ?? loc.uri
            let pos = "\(loc.range.start.line + 1):\(loc.range.start.character + 1)"
            lines.append("\(relative):\(pos)")
        }
        if truncated {
            lines.append("… results truncated; narrow the query or use a smaller scope")
        }
        return lines.joined(separator: "\n")
    }

    private func renderSymbols(_ symbols: [LSPSymbol], truncated: Bool) -> String {
        if symbols.isEmpty { return "(no symbols)" }
        var lines: [String] = []
        for sym in symbols {
            let relative = IDELSPURIMapper.workspaceRelativePath(fromURI: sym.uri, workspace: workspace)
                ?? sym.uri
            let container = sym.containerName.map { "\($0)." } ?? ""
            let pos = "\(sym.range.start.line + 1):\(sym.range.start.character + 1)"
            lines.append("\(sym.kind.display) \(container)\(sym.name)  \(relative):\(pos)")
        }
        if truncated {
            lines.append("… more results; refine the query")
        }
        return lines.joined(separator: "\n")
    }

    /// Truncate oversize responses at the byte cap so a workspace-symbol
    /// flood doesn't blow through the token budget.
    ///
    /// `String(data:encoding:.utf8)` returns nil when the byte slice is cut
    /// in the middle of a multi-byte UTF-8 sequence — the previous fallback
    /// `?? text` returned the FULL ORIGINAL text plus a "truncated" suffix,
    /// defeating the entire cap. Walk back through UTF-8 continuation bytes
    /// (`10xxxxxx`) until we land on a codepoint boundary.
    private func cap(_ text: String) -> String {
        let data = text.data(using: .utf8) ?? Data()
        if data.count <= Self.responseByteCap { return text }
        var cut = Self.responseByteCap
        // Continuation bytes are `10xxxxxx` (top two bits == 0b10). Lead
        // bytes are `0xxxxxxx`, `110xxxxx`, `1110xxxx`, `11110xxx`. Step
        // back over continuations so we never split a codepoint. Bound at
        // 4 retreats — UTF-8 codepoints are at most 4 bytes.
        for _ in 0..<4 {
            if cut == 0 { break }
            let byte = data[data.index(data.startIndex, offsetBy: cut - 1)]
            if (byte & 0xC0) != 0x80 { break }
            cut -= 1
        }
        // If `cut` lands on a lead byte that starts a multi-byte sequence
        // we'd still be including, retreat one more so we drop that lead
        // byte too. Lead-byte detection: top bit set AND next bit set.
        if cut > 0 {
            let last = data[data.index(data.startIndex, offsetBy: cut - 1)]
            if (last & 0x80) != 0 && (last & 0x40) != 0 {
                cut -= 1
            }
        }
        let cappedData = data.prefix(cut)
        let capped = String(data: cappedData, encoding: .utf8)
            ?? String(text.prefix(Self.responseByteCap / 4))
        return capped + "\n\n… response truncated at \(Self.responseByteCap) bytes."
    }

    private func lspErrorCode(_ err: LSPError) -> String {
        switch err {
        case .brokerUnreachable:     return "LSP_BROKER_UNREACHABLE"
        case .serverCrashed:         return "LSP_SERVER_CRASHED"
        case .serverNotAvailable:    return "LSP_SERVER_NOT_AVAILABLE"
        case .invalidURI:            return "LSP_INVALID_URI"
        case .responseTooLarge:      return "LSP_RESPONSE_TOO_LARGE"
        case .workspaceNotOpen:      return "LSP_WORKSPACE_NOT_OPEN"
        case .pathEscape:            return "LSP_PATH_ESCAPE"
        case .timeout:               return "LSP_TIMEOUT"
        case .protocolError:         return "LSP_PROTOCOL_ERROR"
        case .languageNotSupported:  return "LSP_LANGUAGE_NOT_SUPPORTED"
        case .rpcError:              return "LSP_RPC_ERROR"
        }
    }

    private func lspErrorRetryable(_ err: LSPError) -> Bool {
        switch err {
        case .timeout, .serverCrashed, .brokerUnreachable: return true
        default: return false
        }
    }
}
