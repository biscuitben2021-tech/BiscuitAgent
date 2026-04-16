import Foundation

// MARK: - Diagnostic Severity

enum IDEDiagnosticSeverity: String, Codable, CaseIterable {
    case error, warning, info, hint

    var symbol: String {
        switch self {
        case .error: return "E"
        case .warning: return "W"
        case .info: return "I"
        case .hint: return "H"
        }
    }
}

// MARK: - Diagnostic

struct IDEDiagnostic: Identifiable, Equatable {
    let id: UUID
    let path: String
    let line: Int
    let col: Int
    let severity: IDEDiagnosticSeverity
    let message: String
    let source: String

    init(path: String, line: Int, col: Int = 1, severity: IDEDiagnosticSeverity, message: String, source: String = "ide") {
        self.id = UUID()
        self.path = path
        self.line = line
        self.col = col
        self.severity = severity
        self.message = message
        self.source = source
    }
}

// MARK: - Diagnostics Engine

final class IDEDiagnosticsEngine {
    var diagnostics: [IDEDiagnostic] = []

    // MARK: - Add / Clear

    func add(path: String, line: Int, severity: String, message: String, source: String) {
        let sev = IDEDiagnosticSeverity(rawValue: severity) ?? .warning
        diagnostics.append(IDEDiagnostic(path: path, line: line, severity: sev, message: message, source: source))
    }

    func clear(path: String) {
        diagnostics.removeAll { $0.path == path }
    }

    func clearAll() {
        diagnostics.removeAll()
    }

    // MARK: - List

    func list(path: String?, severity: String?) -> String {
        var filtered = diagnostics

        if let p = path { filtered = filtered.filter { $0.path == p } }
        if let s = severity, let sev = IDEDiagnosticSeverity(rawValue: s) {
            filtered = filtered.filter { $0.severity == sev }
        }

        if filtered.isEmpty { return "No diagnostics." }

        let errs = filtered.filter { $0.severity == .error }.count
        let warns = filtered.filter { $0.severity == .warning }.count
        let infos = filtered.filter { $0.severity == .info }.count

        var lines = ["\(errs) error(s), \(warns) warning(s), \(infos) info\n"]

        // Group by file
        var grouped: [String: [IDEDiagnostic]] = [:]
        for d in filtered { grouped[d.path, default: []].append(d) }

        for (file, diags) in grouped.sorted(by: { $0.key < $1.key }) {
            lines.append("  \(file):")
            for d in diags.sorted(by: { $0.line < $1.line }) {
                lines.append("    \(d.line):\(d.col) \(d.severity.rawValue) [\(d.source)]: \(d.message)")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Built-in Linters

    func lint(tab: IDETab) {
        let path = tab.path
        let lines = tab.lines

        for (i, line) in lines.enumerated() {
            let lineNum = i + 1

            // Line length check (>120 chars)
            if line.count > 120 {
                diagnostics.append(IDEDiagnostic(
                    path: path, line: lineNum, severity: .warning,
                    message: "Line exceeds 120 characters (\(line.count))", source: "line-length"
                ))
            }

            // Trailing whitespace
            if line != line.trimmingTrailingWhitespace && !line.trimmingCharacters(in: .whitespaces).isEmpty {
                diagnostics.append(IDEDiagnostic(
                    path: path, line: lineNum, severity: .hint,
                    message: "Trailing whitespace", source: "whitespace"
                ))
            }

            // TODO/FIXME/HACK detection
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for marker in ["TODO:", "FIXME:", "HACK:", "XXX:"] {
                if trimmed.uppercased().contains(marker) {
                    diagnostics.append(IDEDiagnostic(
                        path: path, line: lineNum, severity: .info,
                        message: "\(marker) marker found", source: "todo-scanner"
                    ))
                    break
                }
            }

            // Console.log / print detection in non-test files
            if !path.contains("test") && !path.contains("spec") {
                if trimmed.hasPrefix("console.log(") || trimmed.hasPrefix("print(") && (tab.language == "javascript" || tab.language == "typescript") {
                    diagnostics.append(IDEDiagnostic(
                        path: path, line: lineNum, severity: .warning,
                        message: "Debug logging left in code", source: "no-debug-logs"
                    ))
                }
            }
        }

        // Bracket matching
        var braces = 0, brackets = 0, parens = 0
        for line in lines {
            for char in line {
                switch char {
                case "{": braces += 1
                case "}": braces -= 1
                case "[": brackets += 1
                case "]": brackets -= 1
                case "(": parens += 1
                case ")": parens -= 1
                default: break
                }
            }
        }
        if braces != 0 {
            diagnostics.append(IDEDiagnostic(
                path: path, line: lines.count, severity: .error,
                message: "Unmatched braces: \(braces > 0 ? "\(braces) unclosed {" : "\(abs(braces)) extra }")", source: "bracket-match"
            ))
        }
        if brackets != 0 {
            diagnostics.append(IDEDiagnostic(
                path: path, line: lines.count, severity: .error,
                message: "Unmatched brackets: \(brackets > 0 ? "\(brackets) unclosed [" : "\(abs(brackets)) extra ]")", source: "bracket-match"
            ))
        }
        if parens != 0 {
            diagnostics.append(IDEDiagnostic(
                path: path, line: lines.count, severity: .error,
                message: "Unmatched parens: \(parens > 0 ? "\(parens) unclosed (" : "\(abs(parens)) extra )")", source: "bracket-match"
            ))
        }
    }

    // MARK: - Summary

    var errorCount: Int { diagnostics.filter { $0.severity == .error }.count }
    var warningCount: Int { diagnostics.filter { $0.severity == .warning }.count }
}

// MARK: - String Helper

private extension String {
    var trimmingTrailingWhitespace: String {
        var s = self
        while s.last?.isWhitespace == true && s.last != "\n" { s.removeLast() }
        return s
    }
}
