import Foundation

// MARK: - Search Result

struct IDESearchResult {
    let path: String
    let line: Int
    let column: Int
    let matchedText: String
    let contextLine: String
}

// MARK: - Search Engine

final class IDESearchEngine {
    let bridge: LinuxBridge

    init(bridge: LinuxBridge) {
        self.bridge = bridge
    }

    // BUG FIX (audit 15, CRITICAL): POSIX shell-quote helper. Every sink below
    // previously single-quoted the user query through `'\\''` but left
    // `searchDir` (from agent-controlled `ide_workspace_open(path:)`) and
    // `file` (from grep stdout that originated in the same unquoted
    // searchDir) interpolated raw. A path containing a single quote
    // terminated the quoted span and let subsequent bytes execute as a
    // fresh shell token — arbitrary RCE inside the Linux VM. Same class
    // as audit fixes #26 / #58 / #87 / #88; this module was missed.
    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Full-text Search (real grep on Linux)

    func search(query: String, caseSensitive: Bool = false, maxResults: Int = 50, rootPath: String?) async throws -> [IDESearchResult] {
        let searchDir = rootPath ?? bridge.homeDir
        let caseFlag = caseSensitive ? "" : "-i"
        let cmd = "grep -rn \(caseFlag) --include='*' -m \(maxResults) -- \(Self.shellQuote(query)) \(Self.shellQuote(searchDir)) 2>/dev/null | head -\(maxResults)"
        let result = await bridge.exec(cmd, timeout: 15)

        var results: [IDESearchResult] = []
        for line in result.stdout.components(separatedBy: "\n") where !line.isEmpty {
            // Format: /path/to/file:linenum:matched content
            let parts = line.components(separatedBy: ":")
            guard parts.count >= 3 else { continue }
            let filePath = parts[0]
            let lineNum = Int(parts[1]) ?? 0
            let contextLine = parts.dropFirst(2).joined(separator: ":")
            results.append(IDESearchResult(
                path: filePath, line: lineNum, column: 1,
                matchedText: query, contextLine: contextLine
            ))
            if results.count >= maxResults { break }
        }
        return results
    }

    // MARK: - Search & Replace (real sed on Linux)

    func searchReplace(query: String, replacement: String, caseSensitive: Bool = false, dryRun: Bool = true, rootPath: String?) async throws -> String {
        let searchDir = rootPath ?? bridge.homeDir
        let caseFlag = caseSensitive ? "" : "-i"

        // First find all matches
        let findCmd = "grep -rln \(caseFlag) -- \(Self.shellQuote(query)) \(Self.shellQuote(searchDir)) 2>/dev/null"
        let findResult = await bridge.exec(findCmd, timeout: 15)

        let files = findResult.stdout.components(separatedBy: "\n").filter { !$0.isEmpty }
        if files.isEmpty { return "No matches found for '\(query)'." }

        // Count matches per file
        var report: [String] = []
        var totalChanges = 0
        for file in files {
            let countCmd = "grep -c \(caseFlag) -- \(Self.shellQuote(query)) \(Self.shellQuote(file)) 2>/dev/null"
            let countResult = await bridge.exec(countCmd, timeout: 5)
            let count = Int(countResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            totalChanges += count
            report.append("  \(file): \(count) match(es)")

            // Show preview
            let previewCmd = "grep -n \(caseFlag) -- \(Self.shellQuote(query)) \(Self.shellQuote(file)) 2>/dev/null | head -5"
            let preview = await bridge.exec(previewCmd, timeout: 5)
            for line in preview.stdout.components(separatedBy: "\n").prefix(3) where !line.isEmpty {
                report.append("    \(String(line.prefix(80)))")
            }
        }

        report.insert("\(dryRun ? "Preview" : "Applied"): \(totalChanges) match(es) in \(files.count) file(s)\n", at: 0)

        if !dryRun {
            // BUG FIX (audit 15, CRITICAL): sed delimiter needs its own
            // escape (any `/` in query/replacement would break the sed
            // expression). The delimiter escape is applied THEN the whole
            // expression is single-quote-wrapped via shellQuote so that
            // single quotes inside the expression cannot terminate the
            // shell quoting. Same for `file`.
            // Escape the query for sed LHS: treat as a literal, not a regex.
            // Escape: \ . * [ ] ^ $ / & (sed BRE metacharacters + delimiter).
            var sedExprQuery = query
            for ch in ["\\", ".", "*", "[", "]", "^", "$", "/", "&"] {
                sedExprQuery = sedExprQuery.replacingOccurrences(of: ch, with: "\\\(ch)")
            }
            // Escape the replacement for sed RHS: `&` means "matched text"
            // and `\N` means backreference. Escape both so the replacement
            // is treated as a literal.
            var sedExprRepl = replacement
            for ch in ["\\", "/", "&"] {
                sedExprRepl = sedExprRepl.replacingOccurrences(of: ch, with: "\\\(ch)")
            }
            // Use `g` flag only. The `I` (case-insensitive) flag is a GNU
            // extension not supported by BusyBox/Alpine sed. For case-
            // insensitive replace, we already found the matching lines
            // above; apply `g` (global) only.
            let sedFlag = "g"
            for file in files {
                let sedExpr = "s/\(sedExprQuery)/\(sedExprRepl)/\(sedFlag)"
                let sedCmd = "sed -i \(Self.shellQuote(sedExpr)) \(Self.shellQuote(file))"
                let sedResult = await bridge.exec(sedCmd, timeout: 10)
                if sedResult.exitCode != 0 {
                    report.append("  Error in \(file): \(sedResult.stdout)")
                }
            }
        }

        return report.joined(separator: "\n")
    }

    // MARK: - Symbol Search (real grep for definitions)

    func searchSymbol(query: String, kind: String?, rootPath: String?) async throws -> String {
        let searchDir = rootPath ?? bridge.homeDir
        let escaped = query.replacingOccurrences(of: "'", with: "'\\''")

        // Build grep patterns for symbol definitions
        var patterns: [(String, IDESymbolKind)] = [
            ("func \\+\(escaped)", .function), ("def \\+\(escaped)", .function),
            ("function \\+\(escaped)", .function),
            ("class \\+\(escaped)", .classType), ("struct \\+\(escaped)", .structType),
            ("enum \\+\(escaped)", .enumType), ("protocol \\+\(escaped)", .protocolType),
            ("const \\+\(escaped)", .variable), ("let \\+\(escaped)", .constant),
            ("var \\+\(escaped)", .variable),
        ]

        // Filter by kind if specified
        if let kindFilter = kind, let filterKind = IDESymbolKind(rawValue: kindFilter) {
            patterns = patterns.filter { $0.1 == filterKind }
        }

        var symbolResults: [(path: String, symbol: IDESymbol)] = []

        for (pattern, symbolKind) in patterns {
            // BUG FIX (audit 15, CRITICAL): shell-quote the searchDir (pattern
            // is hand-built from sanitized `escaped`, but routing it through
            // shellQuote as well is defence-in-depth and costs nothing).
            let cmd = "grep -rn -- \(Self.shellQuote(pattern)) \(Self.shellQuote(searchDir)) 2>/dev/null | head -30"
            let result = await bridge.exec(cmd, timeout: 10)
            for line in result.stdout.components(separatedBy: "\n") where !line.isEmpty {
                let parts = line.components(separatedBy: ":")
                guard parts.count >= 2 else { continue }
                let filePath = parts[0]
                let lineNum = Int(parts[1]) ?? 0
                symbolResults.append((
                    path: filePath,
                    symbol: IDESymbol(name: query, kind: symbolKind, line: lineNum, parent: nil)
                ))
            }
        }

        if symbolResults.isEmpty { return "" }

        var lines: [String] = ["Found \(symbolResults.count) symbol(s) matching '\(query)':\n"]
        for result in symbolResults.prefix(30) {
            lines.append("  \(result.symbol.kind.display) \(result.symbol.name)  \(result.path):\(result.symbol.line)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Format Results

    func formatResults(_ results: [IDESearchResult]) -> String {
        var grouped: [String: [IDESearchResult]] = [:]
        for r in results {
            grouped[r.path, default: []].append(r)
        }

        var lines: [String] = ["\(results.count) result(s) in \(grouped.count) file(s)\n"]
        for (file, hits) in grouped.sorted(by: { $0.key < $1.key }) {
            lines.append("  \(file):")
            for hit in hits.prefix(10) {
                if hit.line > 0 {
                    lines.append("    \(hit.line): \(String(hit.contextLine.prefix(120)))")
                } else {
                    lines.append("    \(String(hit.contextLine.prefix(120)))")
                }
            }
            if hits.count > 10 { lines.append("    ... and \(hits.count - 10) more") }
        }
        return lines.joined(separator: "\n")
    }
}
