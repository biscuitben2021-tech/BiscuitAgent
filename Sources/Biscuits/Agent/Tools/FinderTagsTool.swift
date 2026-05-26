// FinderTagsTool.swift — Finder tags via extended attributes (Tier 2 §2.16).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 4 MCP tools that read/write `com.apple.metadata:_kMDItemUserTags`
// via setxattr/listxattr/getxattr. Tags are stored as a binary plist of
// strings (each string is either "Name" or "Name\n<colorIndex>").
//
// Security:
//   - Path containment via `WorkspaceHandle.resolveSubpath`.
//   - Tag names rejected if they contain NUL / CR / LF.

import Foundation
import Darwin

@MainActor
final class FinderTagsTool: AgentToolProvider {
    let appID = "agent_finder_tags"
    let providedToolNames = [
        "finder_tag_list",
        "finder_tag_set",
        "finder_tag_add",
        "finder_tag_remove"
    ]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?

    /// Extended attribute name macOS uses for Finder user tags.
    static let xattrName = "com.apple.metadata:_kMDItemUserTags"

    init(workspace: WorkspaceHandle? = nil) {
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "finder_tag_list",
                   description: "List Finder tags on a workspace file.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path.")
                   ], required: ["path"]), format: format),
            h.tool(name: "finder_tag_set",
                   description: "Replace the Finder tags on a file. The provided array becomes the complete tag list.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path."),
                       "tags": [
                           "type": "array",
                           "items": ["type": "string"],
                           "description": "Tag names. Must not contain NUL/CR/LF."
                       ],
                       "color": h.intProp("Optional color index (0=none, 1=gray, 2=green, 3=purple, 4=blue, 5=yellow, 6=red, 7=orange).")
                   ], required: ["path", "tags"]), format: format),
            h.tool(name: "finder_tag_add",
                   description: "Add a single Finder tag to a file (preserves existing tags).",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path."),
                       "tag": h.stringProp("Tag name to add.")
                   ], required: ["path", "tag"]), format: format),
            h.tool(name: "finder_tag_remove",
                   description: "Remove a single Finder tag from a file.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path."),
                       "tag": h.stringProp("Tag name to remove.")
                   ], required: ["path", "tag"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "finder_tag_list"
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let p = call.arguments["path"]?.stringValue ?? ""
        switch call.name {
        case "finder_tag_list": return "List tags: \(p)"
        case "finder_tag_set":  return "Set tags on \(p)"
        case "finder_tag_add":  return "Add tag \(call.arguments["tag"]?.stringValue ?? "") to \(p)"
        case "finder_tag_remove": return "Remove tag \(call.arguments["tag"]?.stringValue ?? "") from \(p)"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "finder_tag_list":     return executeList(input, metadata: metadata)
        case "finder_tag_set":      return executeSet(input, metadata: metadata)
        case "finder_tag_add":      return executeAdd(input, metadata: metadata)
        case "finder_tag_remove":   return executeRemove(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown finder_tag tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Impls

    private func executeList(_ input: AgentToolInput,
                             metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        do {
            let url = try resolvePath(input)
            let tags = try Self.readTags(at: url)
            if tags.isEmpty {
                return .success(.text("(no tags)"), metadata: metadata())
            }
            return .success(.text(tags.joined(separator: "\n")), metadata: metadata())
        } catch let err as FilesystemError {
            return .failure(.permanent(err.localizedDescription), metadata: metadata())
        } catch {
            return .failure(.transient(error.localizedDescription), metadata: metadata())
        }
    }

    private func executeSet(_ input: AgentToolInput,
                            metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let tagsValue = input.parameters["tags"]?.arrayValue else {
            return .failure(.permanent("Missing 'tags' (array)"), metadata: metadata())
        }
        let tagNames = tagsValue.compactMap { $0.stringValue }
        guard tagNames.allSatisfy({ Self.isValidTagName($0) }) else {
            return .failure(.permanent("Tag names must not contain NUL/CR/LF and must be 1-128 chars."),
                            metadata: metadata())
        }
        // BUG FIX: ToolValue.intValue uses `Int(Double)` which traps on NaN/Inf/
        // overflow. Read as Double first and guard before converting to Int.
        let color: Int?
        if let colorValue = input.parameters["color"] {
            guard let dbl = colorValue.doubleValue, dbl.isFinite,
                  dbl >= Double(Int.min), dbl <= Double(Int.max) else {
                return .failure(.permanent("color must be an integer 0-7"), metadata: metadata())
            }
            color = Int(dbl)
        } else {
            color = nil
        }
        if let c = color, !(0...7).contains(c) {
            return .failure(.permanent("color must be 0-7"), metadata: metadata())
        }
        do {
            let url = try resolvePath(input)
            try Self.writeTags(at: url, tags: tagNames, color: color)
            return .success(.text("Set \(tagNames.count) tag(s) on \(url.lastPathComponent)."),
                            metadata: metadata())
        } catch let err as FilesystemError {
            return .failure(.permanent(err.localizedDescription), metadata: metadata())
        } catch {
            return .failure(.transient(error.localizedDescription), metadata: metadata())
        }
    }

    private func executeAdd(_ input: AgentToolInput,
                            metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let tag = input.parameters["tag"]?.stringValue, Self.isValidTagName(tag) else {
            return .failure(.permanent("Invalid 'tag'"), metadata: metadata())
        }
        do {
            let url = try resolvePath(input)
            var existing = try Self.readTags(at: url)
            if !existing.contains(tag) {
                existing.append(tag)
                try Self.writeTags(at: url, tags: existing, color: nil)
            }
            return .success(.text("Added tag '\(tag)'."), metadata: metadata())
        } catch let err as FilesystemError {
            return .failure(.permanent(err.localizedDescription), metadata: metadata())
        } catch {
            return .failure(.transient(error.localizedDescription), metadata: metadata())
        }
    }

    private func executeRemove(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let tag = input.parameters["tag"]?.stringValue, Self.isValidTagName(tag) else {
            return .failure(.permanent("Invalid 'tag'"), metadata: metadata())
        }
        do {
            let url = try resolvePath(input)
            var existing = try Self.readTags(at: url)
            existing.removeAll(where: { $0 == tag || $0.hasPrefix("\(tag)\n") })
            try Self.writeTags(at: url, tags: existing, color: nil)
            return .success(.text("Removed tag '\(tag)'."), metadata: metadata())
        } catch let err as FilesystemError {
            return .failure(.permanent(err.localizedDescription), metadata: metadata())
        } catch {
            return .failure(.transient(error.localizedDescription), metadata: metadata())
        }
    }

    // MARK: - Helpers

    private func resolvePath(_ input: AgentToolInput) throws -> URL {
        guard let p = input.parameters["path"]?.stringValue else {
            throw FilesystemError.emptyPath
        }
        guard let ws = workspace else { throw FilesystemError.workspaceUnavailable }
        return try ws.resolveSubpath(p, containment: .workspaceExcludingCreds)
    }

    static func isValidTagName(_ s: String) -> Bool {
        // BUG FIX: validate the RAW input, not a trimmed copy. The old code
        // trimmed whitespace/newlines before checking for embedded CR/LF/NUL,
        // so a tag like "Work\n" would trim to "Work", pass validation, but
        // be stored with the raw trailing newline — ambiguous with the Finder
        // color-suffix separator and un-removable through this tool.
        guard (1...128).contains(s.count) else { return false }
        return !s.unicodeScalars.contains(where: { $0 == "\u{00}" || $0 == "\n" || $0 == "\r" })
            && s.trimmingCharacters(in: .whitespacesAndNewlines) == s
    }

    /// XATTR_NOFOLLOW prevents symlink-following on xattr syscalls.
    /// Without this, a TOCTOU race between resolveSubpath and the xattr
    /// call could follow a symlink swap to an arbitrary host path.
    private static let xattrNoFollow: Int32 = 0x0001

    /// Read the tag plist from the xattr and return the raw tag strings
    /// (which may include "\n<colorIndex>" suffixes).
    static func readTags(at url: URL) throws -> [String] {
        let path = url.path
        let size = getxattr(path, xattrName, nil, 0, 0, xattrNoFollow)
        if size <= 0 { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        let read = getxattr(path, xattrName, &buffer, size, 0, xattrNoFollow)
        if read <= 0 { return [] }
        let data = Data(buffer.prefix(read))
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ) as? [String] else { return [] }
        return plist
    }

    /// Write tags + optional color as a binary plist xattr. If the tag
    /// array is empty, the xattr is removed entirely.
    static func writeTags(at url: URL, tags: [String], color: Int?) throws {
        let path = url.path
        if tags.isEmpty {
            _ = removexattr(path, xattrName, xattrNoFollow)
            return
        }
        // Finder encodes tags as "Name" or "Name\n<colorIndex>".
        let encoded: [String]
        if let c = color, (0...7).contains(c) {
            encoded = tags.map { "\($0)\n\(c)" }
        } else {
            encoded = tags
        }
        let data = try PropertyListSerialization.data(
            fromPropertyList: encoded, format: .binary, options: 0
        )
        let bytes = [UInt8](data)
        let rc = bytes.withUnsafeBufferPointer { buf -> Int32 in
            setxattr(path, xattrName, buf.baseAddress, buf.count, 0, xattrNoFollow)
        }
        if rc != 0 {
            throw NSError(domain: "FinderTags", code: Int(errno),
                          userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }
    }
}
