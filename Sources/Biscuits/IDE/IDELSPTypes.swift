// IDELSPTypes.swift — Core LSP types and error surface.
// Location: Sources/Biscuits/v2/IDE/
//
// LSP (Language Server Protocol) models used by both the host-side language
// server client (IDELanguageServer) and the agent-facing MCP tool provider
// (VMLSPApp). These mirror the LSP 3.17 spec but carry only the fields the
// Biscuits IDE actually renders or exposes to the agent — we deliberately
// avoid a 1:1 port of the spec to keep the type surface small and Codable.
//
// Threading: pure value types, safe to use from any actor. The only async
// surface is the `IDELanguageServer` actor that produces/consumes them.

import Foundation

// MARK: - Error surface

/// Errors raised anywhere in the LSP stack: process spawn failures, broker
/// reachability, path-escape attempts, oversize responses, timeouts.
enum LSPError: Error, Equatable {
    case brokerUnreachable
    case serverCrashed(language: String)
    case serverNotAvailable(language: String)
    case invalidURI(String)
    case responseTooLarge(bytes: Int)
    case workspaceNotOpen
    case pathEscape(String)
    case timeout(method: String, seconds: Double)
    case protocolError(String)
    case languageNotSupported(String)
    case rpcError(code: Int, message: String)
}

extension LSPError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .brokerUnreachable:
            return "LSP broker is not reachable."
        case .serverCrashed(let language):
            return "Language server for \(language) crashed."
        case .serverNotAvailable(let language):
            return "No language server binary is installed for \(language)."
        case .invalidURI(let uri):
            return "Invalid URI: \(uri)"
        case .responseTooLarge(let bytes):
            return "LSP response too large (\(bytes) bytes)."
        case .workspaceNotOpen:
            return "No workspace is currently open."
        case .pathEscape(let path):
            return "Refused to forward path outside the workspace: \(path)"
        case .timeout(let method, let seconds):
            return "LSP \(method) timed out after \(seconds)s."
        case .protocolError(let detail):
            return "LSP protocol error: \(detail)"
        case .languageNotSupported(let language):
            return "Language '\(language)' is not supported by the LSP layer on this platform."
        case .rpcError(let code, let message):
            return "LSP RPC error \(code): \(message)"
        }
    }
}

// MARK: - Position / Range

/// Zero-indexed LSP position. `character` is in UTF-16 code units per the
/// LSP spec — callers working with multi-byte unicode MUST convert before
/// sending. The `IDELSPURIMapper` has helpers for this.
struct LSPPosition: Codable, Equatable, Hashable {
    let line: Int
    let character: Int

    init(line: Int, character: Int) {
        self.line = line
        self.character = character
    }

    /// JSON projection the broker/transport expects on the wire.
    func toJSON() -> [String: Any] {
        ["line": line, "character": character]
    }

    /// Parse from a `[String: Any]` decoded from a JSON response.
    static func fromJSON(_ dict: [String: Any]?) -> LSPPosition? {
        guard let dict else { return nil }
        guard let line = dict["line"] as? Int, let ch = dict["character"] as? Int else { return nil }
        return LSPPosition(line: line, character: ch)
    }
}

/// LSP range: inclusive start, exclusive end. Both points are UTF-16 counted.
struct LSPRange: Codable, Equatable, Hashable {
    let start: LSPPosition
    let end: LSPPosition

    func toJSON() -> [String: Any] {
        ["start": start.toJSON(), "end": end.toJSON()]
    }

    static func fromJSON(_ dict: [String: Any]?) -> LSPRange? {
        guard let dict else { return nil }
        guard let start = LSPPosition.fromJSON(dict["start"] as? [String: Any]),
              let end = LSPPosition.fromJSON(dict["end"] as? [String: Any]) else { return nil }
        return LSPRange(start: start, end: end)
    }
}

// MARK: - Hover

/// Response to `textDocument/hover`. `contents` is already collapsed into a
/// single markdown string — multiple `MarkedString` values in the raw LSP
/// response are joined with double-newlines before reaching here.
struct LSPHover: Codable, Equatable {
    let contents: String
    let range: LSPRange?

    init(contents: String, range: LSPRange? = nil) {
        self.contents = contents
        self.range = range
    }
}

// MARK: - Location / Diagnostic

/// A file location: URI + range. Used by `definition`, `references`, and
/// workspace-symbol results.
struct LSPLocation: Codable, Equatable, Hashable {
    let uri: String
    let range: LSPRange

    init(uri: String, range: LSPRange) {
        self.uri = uri
        self.range = range
    }
}

/// Severity of an LSP diagnostic. Lower numbers are more severe, matching
/// the LSP spec (1 = error, 2 = warning, 3 = info, 4 = hint).
enum LSPDiagnosticSeverity: Int, Codable, Equatable {
    case error = 1
    case warning = 2
    case information = 3
    case hint = 4

    var display: String {
        switch self {
        case .error: return "error"
        case .warning: return "warning"
        case .information: return "info"
        case .hint: return "hint"
        }
    }
}

/// A single diagnostic as emitted by a language server.
struct LSPDiagnostic: Codable, Equatable, Identifiable {
    let id: UUID
    let range: LSPRange
    let severity: LSPDiagnosticSeverity
    let source: String?
    let message: String
    let code: String?

    init(
        id: UUID = UUID(),
        range: LSPRange,
        severity: LSPDiagnosticSeverity,
        source: String? = nil,
        message: String,
        code: String? = nil
    ) {
        self.id = id
        self.range = range
        self.severity = severity
        self.source = source
        self.message = message
        self.code = code
    }
}

// MARK: - Document symbols / workspace symbols

/// Kinds from the LSP spec. We keep a subset that covers >99% of hits; rarer
/// kinds (TypeParameter, Event, Operator, etc.) collapse to `.other`.
enum LSPSymbolKind: Int, Codable, Equatable {
    case file = 1
    case module = 2
    case namespace = 3
    case package = 4
    case classKind = 5
    case method = 6
    case property = 7
    case field = 8
    case constructor = 9
    case enumKind = 10
    case interface = 11
    case function = 12
    case variable = 13
    case constant = 14
    case stringKind = 15
    case numberKind = 16
    case booleanKind = 17
    case arrayKind = 18
    case objectKind = 19
    case keyKind = 20
    case null = 21
    case enumMember = 22
    case structKind = 23
    case other = 99

    var display: String {
        switch self {
        case .file: return "file"
        case .module: return "module"
        case .namespace: return "namespace"
        case .package: return "package"
        case .classKind: return "class"
        case .method: return "method"
        case .property: return "property"
        case .field: return "field"
        case .constructor: return "constructor"
        case .enumKind: return "enum"
        case .interface: return "interface"
        case .function: return "function"
        case .variable: return "variable"
        case .constant: return "constant"
        case .stringKind: return "string"
        case .numberKind: return "number"
        case .booleanKind: return "bool"
        case .arrayKind: return "array"
        case .objectKind: return "object"
        case .keyKind: return "key"
        case .null: return "null"
        case .enumMember: return "enumMember"
        case .structKind: return "struct"
        case .other: return "other"
        }
    }
}

/// Flattened representation of `DocumentSymbol` or `SymbolInformation` so the
/// agent and UI don't have to care which response shape the server used.
struct LSPSymbol: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let detail: String?
    let kind: LSPSymbolKind
    let range: LSPRange
    let selectionRange: LSPRange?
    let containerName: String?
    let uri: String

    init(
        id: UUID = UUID(),
        name: String,
        detail: String? = nil,
        kind: LSPSymbolKind,
        range: LSPRange,
        selectionRange: LSPRange? = nil,
        containerName: String? = nil,
        uri: String
    ) {
        self.id = id
        self.name = name
        self.detail = detail
        self.kind = kind
        self.range = range
        self.selectionRange = selectionRange
        self.containerName = containerName
        self.uri = uri
    }
}

// MARK: - Completion

/// Kinds from the LSP `CompletionItemKind` spec. Subset matching the most
/// common categories surfaced by language servers; everything else collapses
/// to `.text`.
enum LSPCompletionKind: Int, Codable, Equatable {
    case text = 1
    case method = 2
    case function = 3
    case constructor = 4
    case field = 5
    case variable = 6
    case classKind = 7
    case interface = 8
    case module = 9
    case property = 10
    case unit = 11
    case value = 12
    case enumKind = 13
    case keyword = 14
    case snippet = 15
    case color = 16
    case file = 17
    case reference = 18
    case folder = 19
    case enumMember = 20
    case constant = 21
    case structKind = 22
    case event = 23
    case `operator` = 24
    case typeParameter = 25
    case other = 99

    var display: String {
        switch self {
        case .method: return "method"
        case .function: return "fn"
        case .constructor: return "init"
        case .field: return "field"
        case .variable: return "var"
        case .classKind: return "class"
        case .interface: return "interface"
        case .module: return "module"
        case .property: return "property"
        case .unit: return "unit"
        case .value: return "value"
        case .enumKind: return "enum"
        case .keyword: return "keyword"
        case .snippet: return "snippet"
        case .color: return "color"
        case .file: return "file"
        case .reference: return "ref"
        case .folder: return "folder"
        case .enumMember: return "enumMember"
        case .constant: return "const"
        case .structKind: return "struct"
        case .event: return "event"
        case .operator: return "op"
        case .typeParameter: return "typeParam"
        case .text: return "text"
        case .other: return "other"
        }
    }
}

/// A single completion suggestion. `insertText` is the string the editor
/// would actually insert if accepted; `label` is the human-readable name
/// shown in the completion list.
struct LSPCompletionItem: Codable, Equatable, Identifiable {
    let id: UUID
    let label: String
    let kind: LSPCompletionKind
    let detail: String?
    let documentation: String?
    let insertText: String
    let sortText: String?

    init(
        id: UUID = UUID(),
        label: String,
        kind: LSPCompletionKind,
        detail: String? = nil,
        documentation: String? = nil,
        insertText: String,
        sortText: String? = nil
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.detail = detail
        self.documentation = documentation
        self.insertText = insertText
        self.sortText = sortText
    }
}

// MARK: - Workspace edit (rename/code_action preview)

/// A proposed text edit the server would make to a file. The UI renders the
/// accumulated `LSPWorkspaceEdit` as a unified diff so the user can preview
/// what a `lsp_rename` or `lsp_code_action` would do BEFORE the edit is
/// applied. Applying is a separate step that the agent only performs after
/// the user has confirmed.
struct LSPTextEdit: Codable, Equatable {
    let range: LSPRange
    let newText: String

    init(range: LSPRange, newText: String) {
        self.range = range
        self.newText = newText
    }
}

/// Grouping of edits by URI. Same shape as LSP `WorkspaceEdit.changes`.
struct LSPWorkspaceEdit: Codable, Equatable {
    /// Map from file URI to the ordered list of edits to apply.
    let changes: [String: [LSPTextEdit]]

    /// Convenience: total number of edits across all files.
    var totalEdits: Int { changes.values.reduce(0) { $0 + $1.count } }

    /// Convenience: list of URIs that will be modified, alphabetised for
    /// deterministic preview rendering.
    var affectedURIs: [String] { changes.keys.sorted() }

    init(changes: [String: [LSPTextEdit]]) {
        self.changes = changes
    }
}

// MARK: - LanguageID (file → language)

/// Language identifier strings as the LSP spec / server registry expect. The
/// values match what `ServerRegistry.serverBinaries` keys on.
enum LanguageID: String, Codable, Equatable {
    case python
    case typescript
    case javascript
    case rust
    case go
    case c
    case cpp
    case swift
    case ruby
    case java
    case kotlin
    case php
    case lua
    case bash
    case html
    case css
    case json
    case yaml
    case dart
    case zig
    case elixir
    case haskell
    case scala
    case ocaml
    case markdown
    case terraform
    case nix
    case vue
    case unknown

    /// Map a file URL (or agent-supplied path string) to a language by
    /// extension. Missing extensions and unknown extensions return `.unknown`.
    static func from(uri url: URL) -> LanguageID {
        from(path: url.path)
    }

    /// Map a path string to a language by extension. Used both by the URI
    /// mapper (URL-based) and by tool callers that only have a string.
    static func from(path: String) -> LanguageID {
        // Strip everything up to the last `.` — but only if it's part of the
        // basename, not a dot earlier in the path. The `pathExtension`
        // helper on NSString handles this but we need it to stay a String.
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "py", "pyi": return .python
        case "ts", "tsx": return .typescript
        case "js", "jsx", "mjs", "cjs": return .javascript
        case "rs": return .rust
        case "go": return .go
        case "c", "h": return .c
        case "cc", "cpp", "cxx", "hpp", "hh": return .cpp
        case "swift": return .swift
        case "rb": return .ruby
        case "java": return .java
        case "kt", "kts": return .kotlin
        case "php": return .php
        case "lua": return .lua
        case "sh", "bash", "zsh": return .bash
        case "html", "htm": return .html
        case "css", "scss", "sass", "less": return .css
        case "json", "jsonc": return .json
        case "yaml", "yml": return .yaml
        case "dart": return .dart
        case "zig": return .zig
        case "ex", "exs": return .elixir
        case "hs", "lhs": return .haskell
        case "scala", "sc": return .scala
        case "ml", "mli": return .ocaml
        case "md", "markdown": return .markdown
        case "tf", "tfvars": return .terraform
        case "nix": return .nix
        case "vue": return .vue
        default: return .unknown
        }
    }
}
