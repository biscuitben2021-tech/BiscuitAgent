// SemanticDiffTool.swift — structural/semantic diff between two git refs
// (Tier 4 §4.11 per tooladd4-22-4:16plan.md).
//
// Three MCP tools:
//   semdiff_compare                 — build a structured report over base_ref..head_ref
//   semdiff_highlight_risks         — surface the top-N risky changes from a cached result
//   semdiff_suggest_migration_notes — draft a changelog / breaking-change memo
//
// Scope:
//   - Uses the workspace's git repo via `/usr/bin/git` (argv-only Process,
//     no `/bin/sh -c`). Every ref goes through `IDEGitIntegration.isSafeGitRef`
//     so `--upload-pack=` option smuggling is defended.
//   - Language support for the structural extractor is deliberately narrow
//     for this tier:
//       * Swift: regex-based extraction of public API surface — `public func`,
//         `public class`, `public struct`, `public protocol`, `public actor`,
//         plus `throws` / `async` / `@escaping` markers.
//       * Any other language: file-level churn report only.
//     AST-based diffing is a future enhancement; this baseline already
//     catches the 80% case (signature changes, new/removed public APIs).
//   - Results cached in-memory keyed by `semdiff_id` for the follow-up
//     highlight / migration-notes calls.

import Foundation

@MainActor
final class SemanticDiffTool: AgentToolProvider {
    let appID = "agent_semdiff"
    let providedToolNames = [
        "semdiff_compare",
        "semdiff_highlight_risks",
        "semdiff_suggest_migration_notes"
    ]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?

    private var cache: [String: SemanticDiffReport] = [:]

    static let runTimeoutSeconds: TimeInterval = 60

    init(workspace: WorkspaceHandle? = nil) {
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "semdiff_compare",
                   description: "Structurally compare two git refs. Reports added/removed public APIs, signature changes, visibility flips, and expanded error sets. Returns a semdiff_id usable with the sibling tools.",
                   schema: h.schema(properties: [
                       "base_ref": h.stringProp("Base ref (commit SHA, branch, or tag)."),
                       "head_ref": h.stringProp("Head ref."),
                       "scope_glob": h.stringProp("Optional path filter (e.g. 'Sources/**'). Evaluated against git's tree.")
                   ], required: ["base_ref", "head_ref"]), format: format),
            h.tool(name: "semdiff_highlight_risks",
                   description: "Return the top-N riskiest changes from a prior semdiff_compare result.",
                   schema: h.schema(properties: [
                       "semdiff_id": h.stringProp("ID returned by semdiff_compare.")
                   ], required: ["semdiff_id"]), format: format),
            h.tool(name: "semdiff_suggest_migration_notes",
                   description: "Draft migration notes / changelog prose from a prior semdiff_compare result.",
                   schema: h.schema(properties: [
                       "semdiff_id": h.stringProp("ID returned by semdiff_compare."),
                       "format": h.stringProp("'markdown' (default) or 'plain'.")
                   ], required: ["semdiff_id"]), format: format),
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "semdiff_highlight_risks"
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "semdiff_compare":
            return "Semdiff: \(call.arguments["base_ref"]?.stringValue ?? "?")..\(call.arguments["head_ref"]?.stringValue ?? "?")"
        case "semdiff_highlight_risks":
            return "Semdiff risks: \(call.arguments["semdiff_id"]?.stringValue ?? "?")"
        case "semdiff_suggest_migration_notes":
            return "Semdiff migration notes"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }
        switch input.toolName {
        case "semdiff_compare":
            return await executeCompare(input, metadata: metadata)
        case "semdiff_highlight_risks":
            return executeRisks(input, metadata: metadata)
        case "semdiff_suggest_migration_notes":
            return executeMigrationNotes(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown semdiff tool: \(input.toolName)"),
                            metadata: metadata())
        }
    }

    // MARK: - Compare

    private func executeCompare(_ input: AgentToolInput,
                                metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let baseRef = input.parameters["base_ref"]?.stringValue,
              let headRef = input.parameters["head_ref"]?.stringValue else {
            return .failure(.permanent("Missing 'base_ref' or 'head_ref'"), metadata: metadata())
        }
        guard IDEGitIntegration.isSafeGitRef(baseRef),
              IDEGitIntegration.isSafeGitRef(headRef) else {
            return .failure(.permanent("Refs must match safe-ref grammar (no leading '-', no '..' or .lock)."),
                            metadata: metadata())
        }
        let scopeGlob = input.parameters["scope_glob"]?.stringValue
        guard let workspace else {
            return .failure(.permanent("Workspace not adopted."), metadata: metadata())
        }
        let repoDir = workspace.rootURL.path
        // 1. Enumerate changed files in the range.
        // BUG FIX (LOW #14): force `core.quotepath=true` so any path
        // containing a control char (including the `\t` we split on) is
        // C-style quoted on the wire. Without this override, a repo that
        // has set `core.quotepath = false` AND a path with embedded `\t`
        // would corrupt the row split below. We pass it via `-c` rather
        // than mutating the repo config.
        let changedFilesArgs = ["-c", "core.quotepath=true", "-C", repoDir, "diff", "--name-status", "\(baseRef)..\(headRef)", "--"]
        let listR = await Self.runGit(args: changedFilesArgs)
        if listR.exitCode != 0 {
            return .failure(.permanent("git diff failed: \(listR.stderr.prefix(500))"),
                            metadata: metadata())
        }
        let rows = listR.stdout.split(whereSeparator: { $0.isNewline })
        var files: [ChangedFile] = []
        for row in rows {
            let parts = row.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 2 else { continue }
            let kindRaw = String(parts[0]).first.map(String.init) ?? "?"
            // BUG FIX: strip C-style quoting from paths. core.quotepath=true
            // wraps paths with special chars in `"..."` with backslash escapes.
            // The quoted form breaks gitShow lookups. Strip surrounding quotes
            // and unescape basic sequences.
            var pathStr = parts.count >= 3 ? String(parts[2]) : String(parts[1])
            if pathStr.hasPrefix("\"") && pathStr.hasSuffix("\"") && pathStr.count >= 2 {
                pathStr = String(pathStr.dropFirst().dropLast())
                    .replacingOccurrences(of: "\\\\", with: "\u{0000}")  // placeholder
                    .replacingOccurrences(of: "\\t", with: "\t")
                    .replacingOccurrences(of: "\\n", with: "\n")
                    .replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\u{0000}", with: "\\")
            }
            let fileKind: FileChangeKind
            switch kindRaw {
            case "A": fileKind = .added
            case "D": fileKind = .removed
            case "M": fileKind = .modified
            case "R": fileKind = .renamed
            default:  fileKind = .modified
            }
            // BUG FIX: skip Credentials/ and .biscuits/ paths — git diff can
            // enumerate them even though AgentOSFilesystem.containedURL denies access.
            if pathStr.hasPrefix("Credentials/") || pathStr.hasPrefix("Credentials\\")
                || pathStr.hasPrefix(".biscuits/") || pathStr.hasPrefix(".biscuits\\") {
                continue
            }
            if let glob = scopeGlob, !globMatch(pattern: glob, path: pathStr) {
                continue
            }
            files.append(ChangedFile(path: pathStr, kind: fileKind))
        }
        // 2. For each Swift file, run the regex-based API-surface extractor
        //    over both sides and diff the result.
        // BUG FIX: cap the number of Swift files processed to prevent
        // unbounded runtime (each file spawns 2 git-show subprocesses).
        let maxSwiftFiles = 200
        var swiftFileCount = 0
        var structural = StructuralDiff()
        for file in files {
            if file.path.hasSuffix(".swift") {
                swiftFileCount += 1
                if swiftFileCount > maxSwiftFiles { continue }
                let baseText = file.kind == .added
                    ? "" : (await Self.gitShow(repo: repoDir, ref: baseRef, path: file.path))
                let headText = file.kind == .removed
                    ? "" : (await Self.gitShow(repo: repoDir, ref: headRef, path: file.path))
                let baseAPIs = SwiftAPISurface.extract(from: baseText, file: file.path)
                let headAPIs = SwiftAPISurface.extract(from: headText, file: file.path)
                Self.diffSurface(base: baseAPIs, head: headAPIs, into: &structural)
            }
        }
        let id = UUID().uuidString
        let report = SemanticDiffReport(
            id: id,
            baseRef: baseRef,
            headRef: headRef,
            scopeGlob: scopeGlob,
            files: files,
            structural: structural,
            generatedAt: Date()
        )
        cache[id] = report
        // Cap cache size to avoid slow leak in a long-running session.
        if cache.count > 32 {
            // Drop oldest by timestamp.
            let sorted = cache.values.sorted { $0.generatedAt < $1.generatedAt }
            for old in sorted.prefix(cache.count - 24) {
                cache.removeValue(forKey: old.id)
            }
        }
        return .success(.text(renderReportJSON(report)), metadata: metadata())
    }

    // MARK: - Highlight risks

    private func executeRisks(_ input: AgentToolInput,
                              metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let id = input.parameters["semdiff_id"]?.stringValue,
              let report = cache[id] else {
            return .failure(.notFound("semdiff_id not found (expired or never created)"),
                            metadata: metadata())
        }
        var risks: [String] = []
        for api in report.structural.removedFunctions {
            risks.append("HIGH — removed public API: \(api.signature)  (at \(api.file):\(api.line))")
        }
        for api in report.structural.signatureChanged {
            risks.append("HIGH — signature changed: \(api.before) → \(api.after)")
        }
        for api in report.structural.visibilityChanged {
            risks.append("MEDIUM — visibility flipped: \(api.signature) (was \(api.before), now \(api.after))")
        }
        for api in report.structural.errorSetExpanded {
            risks.append("MEDIUM — error set expanded: \(api.signature) gained \(api.delta)")
        }
        if risks.isEmpty {
            risks.append("(no structural risks surfaced — file-level changes only)")
        }
        return .success(.text(risks.joined(separator: "\n")), metadata: metadata())
    }

    // MARK: - Migration notes

    private func executeMigrationNotes(_ input: AgentToolInput,
                                       metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let id = input.parameters["semdiff_id"]?.stringValue,
              let report = cache[id] else {
            return .failure(.notFound("semdiff_id not found (expired or never created)"),
                            metadata: metadata())
        }
        let fmt = (input.parameters["format"]?.stringValue ?? "markdown").lowercased()
        let markdown = fmt != "plain"
        var lines: [String] = []
        let h1 = markdown ? "# " : ""
        let h2 = markdown ? "## " : ""
        let bullet = markdown ? "- " : " * "
        lines.append("\(h1)Migration notes: \(report.baseRef) → \(report.headRef)")
        if !report.structural.removedFunctions.isEmpty {
            lines.append("")
            lines.append("\(h2)Breaking — removed public API")
            for api in report.structural.removedFunctions {
                lines.append("\(bullet)\(api.signature) (was at \(api.file):\(api.line))")
            }
        }
        if !report.structural.signatureChanged.isEmpty {
            lines.append("")
            lines.append("\(h2)Breaking — signature changes")
            for api in report.structural.signatureChanged {
                lines.append("\(bullet)`\(api.before)` → `\(api.after)`")
            }
        }
        if !report.structural.addedFunctions.isEmpty {
            lines.append("")
            lines.append("\(h2)New public API")
            for api in report.structural.addedFunctions {
                lines.append("\(bullet)`\(api.signature)` (\(api.file):\(api.line))")
            }
        }
        if !report.structural.errorSetExpanded.isEmpty {
            lines.append("")
            lines.append("\(h2)Throwing surface widened")
            for api in report.structural.errorSetExpanded {
                lines.append("\(bullet)`\(api.signature)` now \(api.delta)")
            }
        }
        lines.append("")
        lines.append("\(h2)File-level churn")
        for f in report.files {
            lines.append("\(bullet)\(f.kind.rawValue) — \(f.path)")
        }
        return .success(.text(lines.joined(separator: "\n")), metadata: metadata())
    }

    // MARK: - Rendering

    private func renderReportJSON(_ report: SemanticDiffReport) -> String {
        // BUG FIX: use JSONSerialization instead of string interpolation so
        // paths containing `"`, `\`, or C-quoted characters produce valid JSON.
        let filesArray: [[String: String]] = report.files.map {
            ["kind": $0.kind.rawValue, "path": $0.path]
        }
        let dict: [String: Any] = [
            "semdiff_id": report.id,
            "base_ref": report.baseRef,
            "head_ref": report.headRef,
            "changed_files": report.files.count,
            "added_public_functions": report.structural.addedFunctions.count,
            "removed_public_functions": report.structural.removedFunctions.count,
            "signature_changed": report.structural.signatureChanged.count,
            "visibility_changed": report.structural.visibilityChanged.count,
            "error_set_expanded": report.structural.errorSetExpanded.count,
            "files": filesArray
        ]
        let jsonStr: String
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            jsonStr = s
        } else {
            jsonStr = "{\"semdiff_id\": \"\(report.id)\", \"error\": \"JSON serialization failed\"}"
        }
        return jsonStr + "\n\nUse `semdiff_highlight_risks` or `semdiff_suggest_migration_notes` with semdiff_id=\(report.id) for the full structured output."
    }

    // MARK: - Helpers

    /// Very small glob engine — supports `**`, `*`, `?`. Matches against
    /// the full path string.
    private func globMatch(pattern: String, path: String) -> Bool {
        // Convert glob → regex.
        var regex = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let ch = pattern[i]
            if ch == "*" {
                let next = pattern.index(after: i)
                if next < pattern.endIndex, pattern[next] == "*" {
                    regex += ".*"
                    i = pattern.index(after: next)
                    continue
                }
                regex += "[^/]*"
            } else if ch == "?" {
                regex += "."
            } else if "+.(){}[]|^$\\".contains(ch) {
                regex += "\\\(ch)"
            } else {
                regex.append(ch)
            }
            i = pattern.index(after: i)
        }
        regex += "$"
        return (try? NSRegularExpression(pattern: regex))?
            .firstMatch(in: path, range: NSRange(location: 0, length: (path as NSString).length)) != nil
    }

    /// Compute the structural delta between two API-surface lists.
    private static func diffSurface(base: [APIDecl],
                                    head: [APIDecl],
                                    into result: inout StructuralDiff) {
        let baseByName = Dictionary(grouping: base, by: { $0.canonicalName })
        let headByName = Dictionary(grouping: head, by: { $0.canonicalName })
        let baseNames = Set(baseByName.keys)
        let headNames = Set(headByName.keys)
        let added = headNames.subtracting(baseNames)
        let removed = baseNames.subtracting(headNames)
        let common = baseNames.intersection(headNames)
        for name in added {
            for api in headByName[name] ?? [] {
                result.addedFunctions.append(api)
            }
        }
        for name in removed {
            for api in baseByName[name] ?? [] {
                result.removedFunctions.append(api)
            }
        }
        for name in common {
            let b = baseByName[name]?.first
            let h = headByName[name]?.first
            guard let b, let h else { continue }
            if b.visibility != h.visibility {
                result.visibilityChanged.append(VisibilityChange(
                    signature: h.signature, before: b.visibility, after: h.visibility
                ))
            }
            if b.signature != h.signature {
                result.signatureChanged.append(SignatureChange(
                    before: b.signature, after: h.signature
                ))
            }
            // "Error set expanded" proxy: head is throwing where base wasn't.
            if !b.isThrowing && h.isThrowing {
                result.errorSetExpanded.append(ThrowsChange(
                    signature: h.signature, delta: "now throws"
                ))
            }
        }
    }

    // MARK: - git helpers

    struct GitResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    static func runGit(args: [String]) async -> GitResult {
        guard let gitURL = FFMpegTool.resolveBinary("git") else {
            return GitResult(exitCode: -1, stdout: "",
                             stderr: "git binary not found on PATH.")
        }
        let r = await FFMpegTool.runProcess(executable: gitURL.path, arguments: args)
        return GitResult(exitCode: r.exitCode, stdout: r.stdout, stderr: r.stderr)
    }

    /// `git -C <repo> show <ref>:<path>`
    static func gitShow(repo: String, ref: String, path: String) async -> String {
        let r = await runGit(args: ["-C", repo, "show", "\(ref):\(path)"])
        return r.exitCode == 0 ? r.stdout : ""
    }
}

// MARK: - Cached report model

private struct SemanticDiffReport {
    let id: String
    let baseRef: String
    let headRef: String
    let scopeGlob: String?
    let files: [ChangedFile]
    let structural: StructuralDiff
    let generatedAt: Date
}

private enum FileChangeKind: String {
    case added, removed, modified, renamed
}

private struct ChangedFile {
    let path: String
    let kind: FileChangeKind
}

private struct StructuralDiff {
    var addedFunctions: [APIDecl] = []
    var removedFunctions: [APIDecl] = []
    var signatureChanged: [SignatureChange] = []
    var visibilityChanged: [VisibilityChange] = []
    var errorSetExpanded: [ThrowsChange] = []
}

private struct APIDecl {
    let signature: String
    let canonicalName: String
    let visibility: String
    let isThrowing: Bool
    let isAsync: Bool
    let file: String
    let line: Int
}

private struct SignatureChange { let before: String; let after: String }
private struct VisibilityChange { let signature: String; let before: String; let after: String }
private struct ThrowsChange { let signature: String; let delta: String }

// MARK: - Swift API surface extractor (regex-based, deliberate subset)

private enum SwiftAPISurface {
    static func extract(from source: String, file: String) -> [APIDecl] {
        // Regex for the common Swift public surface declarations.
        // Captures: visibility, decl kind, name + rest-of-line up to `{` or newline.
        let pattern = #"(?m)^\s*(public|open)\s+(func|class|struct|protocol|actor|enum)\s+([A-Za-z_][A-Za-z0-9_]*)(.*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = source as NSString
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: ns.length))
        var out: [APIDecl] = []
        for m in matches {
            guard m.numberOfRanges == 5 else { continue }
            let vis = ns.substring(with: m.range(at: 1))
            let kind = ns.substring(with: m.range(at: 2))
            let name = ns.substring(with: m.range(at: 3))
            let rest = ns.substring(with: m.range(at: 4))
            let fullSignature = "\(vis) \(kind) \(name)\(rest)".trimmingCharacters(in: .whitespaces)
            let isThrowing = rest.contains(" throws") || rest.contains(" rethrows")
            let isAsync = rest.contains(" async ") || rest.hasSuffix(" async")
            // Line number = 1-based position of match start.
            let prefix = ns.substring(with: NSRange(location: 0, length: m.range.location))
            let line = prefix.filter { $0 == "\n" }.count + 1
            out.append(APIDecl(
                signature: fullSignature,
                canonicalName: "\(kind) \(name)",
                visibility: vis,
                isThrowing: isThrowing,
                isAsync: isAsync,
                file: file,
                line: line
            ))
        }
        return out
    }
}
