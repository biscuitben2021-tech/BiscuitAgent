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

    // MARK: - Full-text Search (real grep on Linux)

    func search(query: String, caseSensitive: Bool = false, maxResults: Int = 50, rootPath: String?) async throws -> [IDESearchResult] {
        let searchDir = rootPath ?? bridge.homeDir
        let caseFlag = caseSensitive ? "" : "-i"
        let cmd = "grep -rn \(caseFlag) --include='*' -m \(maxResults) -- '\(query.replacingOccurrences(of: "'", with: "'\\''"))' '\(searchDir)' 2>/dev/null | head -\(maxResults)"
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
        let escaped = query.replacingOccurrences(of: "'", with: "'\\''")
        let findCmd = "grep -rln \(caseFlag) -- '\(escaped)' '\(searchDir)' 2>/dev/null"
        let findResult = await bridge.exec(findCmd, timeout: 15)

        let files = findResult.stdout.components(separatedBy: "\n").filter { !$0.isEmpty }
        if files.isEmpty { return "No matches found for '\(query)'." }

        // Count matches per file
        var report: [String] = []
        var totalChanges = 0
        for file in files {
            let countCmd = "grep -c \(caseFlag) -- '\(escaped)' '\(file)' 2>/dev/null"
            let countResult = await bridge.exec(countCmd, timeout: 5)
            let count = Int(countResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            totalChanges += count
            report.append("  \(file): \(count) match(es)")

            // Show preview
            let previewCmd = "grep -n \(caseFlag) -- '\(escaped)' '\(file)' 2>/dev/null | head -5"
            let preview = await bridge.exec(previewCmd, timeout: 5)
            for line in preview.stdout.components(separatedBy: "\n").prefix(3) where !line.isEmpty {
                report.append("    \(String(line.prefix(80)))")
            }
        }

        report.insert("\(dryRun ? "Preview" : "Applied"): \(totalChanges) match(es) in \(files.count) file(s)\n", at: 0)

        if !dryRun {
            let sedEscapedQuery = query.replacingOccurrences(of: "/", with: "\\/").replacingOccurrences(of: "'", with: "'\\''")
            let sedEscapedRepl = replacement.replacingOccurrences(of: "/", with: "\\/").replacingOccurrences(of: "'", with: "'\\''")
            let sedFlag = caseSensitive ? "g" : "gI"
            for file in files {
                let sedCmd = "sed -i 's/\(sedEscapedQuery)/\(sedEscapedRepl)/\(sedFlag)' '\(file)'"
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
            let cmd = "grep -rn -- '\(pattern)' '\(searchDir)' 2>/dev/null | head -30"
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
