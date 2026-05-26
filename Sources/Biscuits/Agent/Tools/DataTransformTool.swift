// DataTransformTool.swift — Structured-data querying + conversion (Tier 2 §2.8).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 3 MCP tools, all `.auto` (pure computation, no side effects):
//   data_query_json: JSONPath-subset query over a JSON string
//   data_convert:    convert between JSON / YAML / CSV / TSV / XML
//   data_jq:         jq-subset filter (select, map, keys, values, length, type)
//
// Security:
//   - Input size cap: 10 MB for every tool.
//   - JSONPath grammar validated against `^[\.\[\]a-zA-Z0-9_\-\*]+$`.
//   - No remote-fetch directives: Yams does not honor `!!` constructors
//     that perform network fetches by default.
//   - Pure computation; no filesystem access, no network.

import Foundation
import Yams

@MainActor
final class DataTransformTool: AgentToolProvider {
    let appID = "agent_data_transform"
    let providedToolNames = ["data_query_json", "data_convert", "data_jq"]
    let toolVersion = "1.0.0"

    /// 10 MB input cap per plan §2.8.
    static let maxInputBytes = 10 * 1024 * 1024

    init() {}

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "data_query_json",
                   description: "Query a JSON document using a JSONPath subset. Supports dot/bracket notation, array indexing, and wildcard '*'. Returns the matched value(s) as pretty-printed JSON.",
                   schema: h.schema(properties: [
                       "json_text": h.stringProp("JSON document text (max 10 MB)."),
                       "path": h.stringProp("JSONPath expression, e.g. '.users[0].name' or '.items[*].id'. Restricted grammar ^[.\\[\\]a-zA-Z0-9_\\-\\*]+$.")
                   ], required: ["json_text", "path"]), format: format),
            h.tool(name: "data_convert",
                   description: "Convert between structured-data formats. Supported: json, yaml, csv, tsv, xml (read/write for json/yaml/csv/tsv; write-only best-effort for xml).",
                   schema: h.schema(properties: [
                       "input": h.stringProp("Source text (max 10 MB)."),
                       "from": h.stringProp("Source format: 'json', 'yaml', 'csv', 'tsv', 'xml'."),
                       "to": h.stringProp("Target format.")
                   ], required: ["input", "from", "to"]), format: format),
            h.tool(name: "data_jq",
                   description: "Apply a jq-subset filter to a JSON document. Supported filters: `.field`, `.[index]`, `.[]`, `select(.x == ...)`, `map(.x)`, `keys`, `values`, `length`, `type`.",
                   schema: h.schema(properties: [
                       "json_text": h.stringProp("JSON document (max 10 MB)."),
                       "filter": h.stringProp("jq-subset filter expression.")
                   ], required: ["json_text", "filter"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool { true }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "data_query_json":
            return "JSONPath query: \(call.arguments["path"]?.stringValue ?? "")"
        case "data_convert":
            let from = call.arguments["from"]?.stringValue ?? "?"
            let to = call.arguments["to"]?.stringValue ?? "?"
            return "Convert \(from) → \(to)"
        case "data_jq":
            return "jq filter: \(call.arguments["filter"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "data_query_json":    return executeQueryJSON(input, metadata: metadata)
        case "data_convert":       return executeConvert(input, metadata: metadata)
        case "data_jq":            return executeJQ(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown data tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - data_query_json

    private func executeQueryJSON(_ input: AgentToolInput,
                                  metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let text = input.parameters["json_text"]?.stringValue,
              let path = input.parameters["path"]?.stringValue else {
            return .failure(.permanent("Missing 'json_text' or 'path'"), metadata: metadata())
        }
        if text.utf8.count > Self.maxInputBytes {
            return .failure(.permanent("Input exceeds 10 MB cap."), metadata: metadata())
        }
        guard Self.isValidJSONPath(path) else {
            return .failure(.permanent(
                "Invalid JSONPath syntax. Grammar: ^[.\\[\\]a-zA-Z0-9_\\-\\*]+$"
            ), metadata: metadata())
        }
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return .failure(.permanent("json_text is not valid JSON."), metadata: metadata())
        }
        let matches = Self.evaluateJSONPath(path: path, root: root)
        if matches.isEmpty {
            return .success(.text("[]"), metadata: metadata())
        }
        let wrap: Any = matches.count == 1 ? matches[0] : matches
        let rendered = (try? JSONSerialization.data(withJSONObject: wrap, options: [.prettyPrinted, .fragmentsAllowed]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "(unable to serialize)"
        return .success(.text(rendered), metadata: metadata())
    }

    // MARK: - data_convert

    private func executeConvert(_ input: AgentToolInput,
                                metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let raw = input.parameters["input"]?.stringValue,
              let fromRaw = input.parameters["from"]?.stringValue,
              let toRaw = input.parameters["to"]?.stringValue else {
            return .failure(.permanent("Missing input / from / to"), metadata: metadata())
        }
        let from = fromRaw.lowercased()
        let to = toRaw.lowercased()
        if raw.utf8.count > Self.maxInputBytes {
            return .failure(.permanent("Input exceeds 10 MB cap."), metadata: metadata())
        }
        // Parse to a Swift `Any` representation, then re-emit in the
        // target format.
        let parsed: Any
        do {
            parsed = try parse(raw, as: from)
        } catch {
            return .failure(.permanent("Parse error (\(from)): \(error.localizedDescription)"),
                            metadata: metadata())
        }
        let rendered: String
        do {
            rendered = try render(parsed, as: to)
        } catch {
            return .failure(.permanent("Render error (\(to)): \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return .success(.text(rendered), metadata: metadata())
    }

    // MARK: - data_jq

    private func executeJQ(_ input: AgentToolInput,
                           metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let text = input.parameters["json_text"]?.stringValue,
              let filter = input.parameters["filter"]?.stringValue else {
            return .failure(.permanent("Missing 'json_text' or 'filter'"), metadata: metadata())
        }
        if text.utf8.count > Self.maxInputBytes {
            return .failure(.permanent("Input exceeds 10 MB cap."), metadata: metadata())
        }
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return .failure(.permanent("json_text is not valid JSON."), metadata: metadata())
        }
        do {
            let result = try Self.applyJQSubset(filter: filter, root: root)
            let rendered = (try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .fragmentsAllowed]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "(unable to serialize)"
            return .success(.text(rendered), metadata: metadata())
        } catch let err as DataJQError {
            return .failure(.permanent(err.message), metadata: metadata())
        } catch {
            return .failure(.transient("jq failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    // MARK: - Format parse/render

    private func parse(_ text: String, as format: String) throws -> Any {
        switch format {
        case "json":
            guard let data = text.data(using: .utf8) else { throw DataError.invalidInput }
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        case "yaml":
            let parsed = try Yams.load(yaml: text)
            return Self.normalizeFromYaml(parsed ?? NSNull())
        case "csv":
            return try Self.parseDelimited(text, delimiter: ",")
        case "tsv":
            return try Self.parseDelimited(text, delimiter: "\t")
        case "xml":
            // Minimal: parse XML into a [String: Any] with element names
            // as keys. Best-effort for simple structures.
            return try Self.parseSimpleXML(text)
        default:
            throw DataError.unsupportedFormat(format)
        }
    }

    private func render(_ value: Any, as format: String) throws -> String {
        switch format {
        case "json":
            let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .fragmentsAllowed])
            return String(data: data, encoding: .utf8) ?? ""
        case "yaml":
            return try Yams.dump(object: Self.normalizeForYaml(value))
        case "csv":
            return try Self.renderDelimited(value, delimiter: ",")
        case "tsv":
            return try Self.renderDelimited(value, delimiter: "\t")
        case "xml":
            return Self.renderSimpleXML(value, rootName: "root")
        default:
            throw DataError.unsupportedFormat(format)
        }
    }

    // MARK: - CSV / TSV

    /// BUG FIX (MEDIUM #11): full RFC-4180 state machine. The previous
    /// implementation split on newlines BEFORE re-splitting on the
    /// delimiter, which silently corrupted any quoted field that
    /// legitimately contained a `\n` (a Notion export, a CRM dump, any
    /// freeform CSV). We now stream the whole text through a single
    /// state machine that tracks `inQuotes` across newlines, treats
    /// `""` inside a quoted field as a literal quote, and recognises
    /// both `\n` and `\r\n` as record separators when NOT inside quotes.
    private static func parseDelimited(_ text: String, delimiter: Character) throws -> Any {
        var rows: [[String]] = []
        var current: String = ""
        var row: [String] = []
        var inQuotes = false
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if inQuotes {
                if c == "\"" {
                    let next = text.index(after: i)
                    if next < text.endIndex, text[next] == "\"" {
                        // Escaped quote inside a quoted field.
                        current.append("\"")
                        i = text.index(after: next)
                        continue
                    }
                    inQuotes = false
                } else {
                    // Newlines INSIDE quotes are part of the field per RFC 4180.
                    current.append(c)
                }
            } else {
                if c == "\"" {
                    inQuotes = true
                } else if c == delimiter {
                    row.append(current)
                    current = ""
                } else if c == "\r" {
                    // Look ahead for "\r\n" — consume both as one record sep.
                    row.append(current)
                    current = ""
                    rows.append(row)
                    row = []
                    let next = text.index(after: i)
                    if next < text.endIndex, text[next] == "\n" {
                        i = text.index(after: next)
                        continue
                    }
                } else if c == "\n" {
                    row.append(current)
                    current = ""
                    rows.append(row)
                    row = []
                } else {
                    current.append(c)
                }
            }
            i = text.index(after: i)
        }
        // Flush trailing field/row. An EOF mid-quoted-field is tolerated:
        // we close the open record with whatever was collected.
        row.append(current)
        if !(row.count == 1 && row[0].isEmpty) {
            rows.append(row)
        }

        guard !rows.isEmpty else { return [[String]]() }
        // Treat first row as headers.
        let headers = rows[0]
        let body = Array(rows.dropFirst())
        if body.isEmpty { return [] as [[String: String]] }
        // De-duplicate headers: if two columns share the same name, suffix
        // subsequent ones with _1, _2, etc. (pandas convention) to prevent
        // silent data loss from dict-key overwrite.
        var deduped: [String] = []
        var counts: [String: Int] = [:]
        for h in headers {
            let count = counts[h, default: 0]
            if count > 0 {
                deduped.append("\(h)_\(count)")
            } else {
                deduped.append(h)
            }
            counts[h] = count + 1
        }
        let records: [[String: String]] = body.map { row in
            var d: [String: String] = [:]
            for (i, h) in deduped.enumerated() {
                d[h] = i < row.count ? row[i] : ""
            }
            return d
        }
        return records
    }

    private static func renderDelimited(_ value: Any, delimiter: Character) throws -> String {
        guard let records = value as? [[String: Any]] else {
            throw DataError.incompatibleShape("CSV/TSV expects an array of objects.")
        }
        // Union of keys preserves column stability.
        var headerSet: [String] = []
        var seen = Set<String>()
        for r in records {
            for key in r.keys where !seen.contains(key) {
                headerSet.append(key); seen.insert(key)
            }
        }
        let delim = String(delimiter)
        var out: [String] = [headerSet.map { Self.csvEscape($0, delimiter: delim) }.joined(separator: delim)]
        for r in records {
            let row = headerSet.map { key -> String in
                let v = r[key]
                let raw: String
                if let s = v as? String { raw = s }
                else if let n = v as? NSNumber, String(cString: n.objCType) == "c" { raw = n.boolValue ? "true" : "false" }
                else if let n = v as? NSNumber { raw = n.stringValue }
                else if v is NSNull || v == nil { raw = "" }
                else { raw = String(describing: v!) }
                return Self.csvEscape(raw, delimiter: delim)
            }
            out.append(row.joined(separator: delim))
        }
        return out.joined(separator: "\n")
    }

    private static func csvEscape(_ s: String, delimiter: String) -> String {
        if s.contains(delimiter) || s.contains("\"") || s.contains("\n") || s.contains("\r") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    // MARK: - Simple XML

    private static func parseSimpleXML(_ text: String) throws -> Any {
        // Return the raw XML as a string field — round-tripping arbitrary
        // XML into a lossless JSON model is beyond scope here.
        ["xml": text]
    }

    private static func renderSimpleXML(_ value: Any, rootName: String) -> String {
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        out += renderXMLElement(value, name: rootName)
        return out
    }

    private static func renderXMLElement(_ value: Any, name: String) -> String {
        if let dict = value as? [String: Any] {
            let body = dict.map { k, v in renderXMLElement(v, name: k) }.joined()
            return "<\(escapeXML(name))>\(body)</\(escapeXML(name))>"
        }
        if let arr = value as? [Any] {
            return arr.map { renderXMLElement($0, name: name) }.joined()
        }
        let text: String
        if let s = value as? String { text = s }
        else if let n = value as? NSNumber { text = n.stringValue }
        else if value is NSNull { text = "" }
        else { text = String(describing: value) }
        return "<\(escapeXML(name))>\(escapeXML(text))</\(escapeXML(name))>"
    }

    private static func escapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - YAML bridging

    /// Yams returns `Any?` trees using Swift primitives + `[AnyHashable: Any]`
    /// dictionaries. Normalize into `[String: Any]` so the rest of the
    /// pipeline (including JSONSerialization) can consume them.
    private static func normalizeFromYaml(_ value: Any) -> Any {
        if let dict = value as? [AnyHashable: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                out[String(describing: k)] = normalizeFromYaml(v)
            }
            return out
        }
        if let arr = value as? [Any] {
            return arr.map { normalizeFromYaml($0) }
        }
        return value
    }

    /// Yams requires values to be in its accepted primitives; coerce Foundation
    /// types that appear from `JSONSerialization` (e.g. `NSNumber`) into Swift.
    private static func normalizeForYaml(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict { out[k] = normalizeForYaml(v) }
            return out
        }
        if let arr = value as? [Any] {
            return arr.map { normalizeForYaml($0) }
        }
        if let n = value as? NSNumber {
            // NSNumber straddles Bool; disambiguate via objCType.
            let typeChar = String(cString: n.objCType)
            if typeChar == "c" { return n.boolValue }
            return n.doubleValue
        }
        return value
    }

    // MARK: - JSONPath subset

    static func isValidJSONPath(_ path: String) -> Bool {
        let trimmed = path.trimmedBiscuitsValue
        guard !trimmed.isEmpty, trimmed.count <= 1024 else { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-[]*")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Evaluate `path` against `root`. Supported steps:
    ///   `.field`   → dictionary key
    ///   `[N]`      → array index
    ///   `[*]`      → all array elements
    /// A leading `.` is optional.
    static func evaluateJSONPath(path: String, root: Any) -> [Any] {
        var current: [Any] = [root]
        var buf = path
        if buf.hasPrefix(".") { buf.removeFirst() }
        var i = buf.startIndex
        func takeIdentifier() -> String? {
            var out = ""
            while i < buf.endIndex, let ch = buf[i].asciiValue,
                  (ch >= 0x41 && ch <= 0x5A) || (ch >= 0x61 && ch <= 0x7A) ||
                  (ch >= 0x30 && ch <= 0x39) || ch == 0x5F || ch == 0x2D {
                out.append(buf[i])
                i = buf.index(after: i)
            }
            return out.isEmpty ? nil : out
        }
        while i < buf.endIndex {
            let ch = buf[i]
            if ch == "." {
                i = buf.index(after: i)
                continue
            }
            if ch == "[" {
                i = buf.index(after: i)
                // Collect until "]"
                var inside = ""
                while i < buf.endIndex, buf[i] != "]" {
                    inside.append(buf[i])
                    i = buf.index(after: i)
                }
                if i < buf.endIndex { i = buf.index(after: i) }  // skip ']'
                let trimmed = inside.trimmingCharacters(in: .whitespaces)
                if trimmed == "*" {
                    var next: [Any] = []
                    for v in current {
                        if let arr = v as? [Any] { next.append(contentsOf: arr) }
                    }
                    current = next
                } else if let idx = Int(trimmed) {
                    current = current.compactMap { v -> Any? in
                        guard let arr = v as? [Any], idx >= 0, idx < arr.count else { return nil }
                        return arr[idx]
                    }
                } else {
                    // Unsupported subscript shape → return empty.
                    return []
                }
                continue
            }
            if let ident = takeIdentifier() {
                current = current.compactMap { v -> Any? in
                    guard let dict = v as? [String: Any] else { return nil }
                    return dict[ident]
                }
                continue
            }
            // Unknown char — bail.
            return current
        }
        return current
    }

    // MARK: - jq subset

    struct DataJQError: Error { let message: String }
    enum DataError: Error, LocalizedError {
        case invalidInput
        case unsupportedFormat(String)
        case incompatibleShape(String)
        var errorDescription: String? {
            switch self {
            case .invalidInput: return "invalid input"
            case .unsupportedFormat(let f): return "unsupported format: \(f)"
            case .incompatibleShape(let m): return m
            }
        }
    }

    /// BUG FIX: adversarial filter like `map(map(map(...)))` could recurse
    /// unboundedly and blow the stack. Enforce a depth cap of 32 — deeper
    /// than any realistic user query but well short of the default stack.
    static let jqMaxDepth = 32

    /// Minimal jq evaluator. Supports the following program shapes:
    ///   `.`
    ///   `.field` (chained: `.a.b.c`)
    ///   `.[N]` or `.[]` (array index / flatten)
    ///   `keys`, `values`, `length`, `type`
    ///   `map(<expr>)` — apply inner expression to each array element
    ///   `select(.field == <lit>)` — filter arrays
    static func applyJQSubset(filter: String, root: Any) throws -> Any {
        return try applyJQSubset(filter: filter, root: root, depth: 0)
    }

    private static func applyJQSubset(filter: String, root: Any, depth: Int) throws -> Any {
        if depth >= jqMaxDepth {
            throw DataJQError(message: "jq filter exceeds max nesting depth (\(jqMaxDepth))")
        }
        let trimmed = filter.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed == "." {
            return root
        }
        if trimmed == "keys" {
            if let dict = root as? [String: Any] {
                return Array(dict.keys).sorted()
            }
            throw DataJQError(message: "keys: input is not an object")
        }
        if trimmed == "values" {
            if let dict = root as? [String: Any] {
                return Array(dict.values)
            }
            if let arr = root as? [Any] { return arr }
            throw DataJQError(message: "values: input is not an object/array")
        }
        if trimmed == "length" {
            if let arr = root as? [Any] { return arr.count }
            if let dict = root as? [String: Any] { return dict.count }
            if let s = root as? String { return s.count }
            throw DataJQError(message: "length: input is not array/object/string")
        }
        if trimmed == "type" {
            return typeName(of: root)
        }
        if trimmed.hasPrefix("map(") && trimmed.hasSuffix(")") {
            let inner = String(trimmed.dropFirst(4).dropLast())
            guard let arr = root as? [Any] else {
                throw DataJQError(message: "map: input is not an array")
            }
            return try arr.map { try applyJQSubset(filter: inner, root: $0, depth: depth + 1) }
        }
        if trimmed.hasPrefix("select(") && trimmed.hasSuffix(")") {
            let cond = String(trimmed.dropFirst(7).dropLast())
            return try selectFilter(cond: cond, root: root)
        }
        if trimmed.hasPrefix(".") {
            // Path-like: evaluate with JSONPath subset semantics.
            let matches = evaluateJSONPath(path: trimmed, root: root)
            if matches.count == 1 { return matches[0] }
            return matches
        }
        throw DataJQError(message: "Unsupported jq filter: \(trimmed)")
    }

    private static func typeName(of v: Any) -> String {
        if v is NSNull { return "null" }
        if v is String { return "string" }
        if v is Bool { return "boolean" }
        if let n = v as? NSNumber {
            let typeChar = String(cString: n.objCType)
            if typeChar == "c" { return "boolean" }
            return "number"
        }
        if v is [Any] { return "array" }
        if v is [String: Any] { return "object" }
        return "unknown"
    }

    private static func selectFilter(cond: String, root: Any) throws -> Any {
        // Very narrow support: `.x == "str"`, `.x == N`, `.x == true/false/null`.
        let parts = cond.components(separatedBy: "==")
        guard parts.count == 2 else {
            throw DataJQError(message: "select: only == comparisons supported")
        }
        let lhs = parts[0].trimmingCharacters(in: .whitespaces)
        let rhsRaw = parts[1].trimmingCharacters(in: .whitespaces)
        let rhs: Any
        if rhsRaw == "null" { rhs = NSNull() }
        else if rhsRaw == "true" { rhs = true }
        else if rhsRaw == "false" { rhs = false }
        else if rhsRaw.hasPrefix("\"") && rhsRaw.hasSuffix("\"") {
            rhs = String(rhsRaw.dropFirst().dropLast())
        } else if let n = Double(rhsRaw) {
            rhs = n
        } else {
            throw DataJQError(message: "select: unsupported rhs \(rhsRaw)")
        }
        let matches = evaluateJSONPath(path: lhs, root: root)
        let actual = matches.first ?? NSNull()
        return equalish(actual, rhs) ? root : NSNull()
    }

    private static func equalish(_ a: Any, _ b: Any) -> Bool {
        if a is NSNull && b is NSNull { return true }
        if let x = a as? String, let y = b as? String { return x == y }
        // Disambiguate Bool from numeric NSNumber using objCType.
        // __NSCFBoolean has objCType "c"; without this guard, `1 == true`
        // would evaluate true (NSNumber bridging makes Bool match `as? NSNumber`).
        if let x = a as? NSNumber, let y = b as? NSNumber {
            let xIsBool = String(cString: x.objCType) == "c"
            let yIsBool = String(cString: y.objCType) == "c"
            if xIsBool != yIsBool { return false } // type mismatch: Bool vs number
            if xIsBool { return x.boolValue == y.boolValue }
            return x.compare(y) == .orderedSame
        }
        return false
    }
}
