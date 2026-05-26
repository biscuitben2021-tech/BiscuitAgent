import Foundation
import Combine

// MARK: - Text Range

struct IDETextRange: Codable, Equatable {
    var startLine: Int
    var startCol: Int
    var endLine: Int
    var endCol: Int
}

// MARK: - Symbol

enum IDESymbolKind: String, Codable, CaseIterable {
    case function, method, classType = "class", structType = "struct", enumType = "enum"
    case protocolType = "protocol", variable, constant, typeAlias = "typealias", extensionType = "extension"
    var display: String {
        switch self {
        case .function: return "fn"
        case .method: return "method"
        case .classType: return "class"
        case .structType: return "struct"
        case .enumType: return "enum"
        case .protocolType: return "protocol"
        case .variable: return "var"
        case .constant: return "let"
        case .typeAlias: return "typealias"
        case .extensionType: return "extension"
        }
    }
}

struct IDESymbol: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let kind: IDESymbolKind
    let line: Int
    let parent: String?
}

// MARK: - Editor Tab

struct IDETab: Identifiable, Equatable {
    let id: UUID
    var path: String
    var content: String
    var language: String?
    var isDirty: Bool
    var cursorLine: Int
    var cursorCol: Int
    var scrollTopLine: Int
    var undoStack: [String]
    var redoStack: [String]

    init(path: String, content: String, language: String? = nil) {
        self.id = UUID()
        self.path = path
        self.content = content
        self.language = language ?? IDEEditorState.detectLanguage(path)
        self.isDirty = false
        self.cursorLine = 1
        self.cursorCol = 1
        self.scrollTopLine = 1
        self.undoStack = []
        self.redoStack = []
    }

    var lines: [String] { content.components(separatedBy: "\n") }
    var lineCount: Int { lines.count }
    var fileName: String { URL(fileURLWithPath: path).lastPathComponent }

    mutating func pushUndo() {
        undoStack.append(content)
        if undoStack.count > 20 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    mutating func undo() -> Bool {
        guard let prev = undoStack.popLast() else { return false }
        redoStack.append(content)
        content = prev
        isDirty = true
        return true
    }

    static func == (lhs: IDETab, rhs: IDETab) -> Bool { lhs.id == rhs.id }
}

// MARK: - Editor State

final class IDEEditorState: ObservableObject {
    @Published var tabs: [IDETab] = []
    @Published var activeTabIndex: Int = -1

    var activeTab: IDETab? {
        guard activeTabIndex >= 0, activeTabIndex < tabs.count else { return nil }
        return tabs[activeTabIndex]
    }

    // MARK: - Tab Management

    func openTab(path: String, content: String, language: String? = nil) -> IDETab {
        if let idx = tabs.firstIndex(where: { $0.path == path }) {
            activeTabIndex = idx
            return tabs[idx]
        }
        let tab = IDETab(path: path, content: content, language: language)
        tabs.append(tab)
        activeTabIndex = tabs.count - 1
        return tab
    }

    @discardableResult
    func closeTab(path: String? = nil, force: Bool = false) -> (closed: Bool, wasDirty: Bool) {
        let idx: Int
        if let p = path {
            guard let i = tabs.firstIndex(where: { $0.path == p }) else { return (false, false) }
            idx = i
        } else {
            guard activeTabIndex >= 0, activeTabIndex < tabs.count else { return (false, false) }
            idx = activeTabIndex
        }
        let wasDirty = tabs[idx].isDirty
        if wasDirty && !force { return (false, true) }
        tabs.remove(at: idx)
        if tabs.isEmpty { activeTabIndex = -1 }
        else if activeTabIndex >= tabs.count { activeTabIndex = tabs.count - 1 }
        return (true, wasDirty)
    }

    func focusTab(path: String) -> Bool {
        guard let idx = tabs.firstIndex(where: { $0.path == path }) else { return false }
        activeTabIndex = idx
        return true
    }

    func focusTabByIndex(_ index: Int) -> Bool {
        guard index >= 0, index < tabs.count else { return false }
        activeTabIndex = index
        return true
    }

    // MARK: - Content View

    func viewContent(path: String? = nil, startLine: Int? = nil, endLine: Int? = nil) -> (content: String, tab: IDETab)? {
        let tab: IDETab
        if let p = path, let t = tabs.first(where: { $0.path == p }) { tab = t }
        else if let t = activeTab { tab = t }
        else { return nil }

        let lines = tab.lines
        let start = max((startLine ?? 1) - 1, 0)
        let end = min(endLine ?? lines.count, lines.count)
        // BUG FIX (CRITICAL): agent-controlled start_line/end_line can produce
        // start > end (e.g. start_line=100 end_line=50, or negative endLine).
        // Swift's half-open range start..<end traps when start > end.
        guard start <= end else { return ("", tab) }
        let numbered = lines[start..<end].enumerated().map { offset, line in
            let lineNum = start + offset + 1
            let marker = lineNum == tab.cursorLine ? " > " : "   "
            return String(format: "%@%4d  %@", marker, lineNum, line)
        }.joined(separator: "\n")
        return (numbered, tab)
    }

    // MARK: - Editing

    func edit(oldText: String, newText: String) -> (success: Bool, error: String?) {
        guard activeTabIndex >= 0, activeTabIndex < tabs.count else {
            return (false, "No file open.")
        }
        let count = tabs[activeTabIndex].content.components(separatedBy: oldText).count - 1
        guard count == 1 else {
            return (false, "\(count) occurrences found, need exactly 1.")
        }
        tabs[activeTabIndex].pushUndo()
        tabs[activeTabIndex].content = tabs[activeTabIndex].content.replacingOccurrences(of: oldText, with: newText)
        tabs[activeTabIndex].isDirty = true
        return (true, nil)
    }

    func multiEdit(edits: [(oldText: String, newText: String)]) -> (applied: Int, errors: [String]) {
        guard activeTabIndex >= 0, activeTabIndex < tabs.count else {
            return (0, ["No file open."])
        }
        tabs[activeTabIndex].pushUndo()
        var applied = 0
        var errors: [String] = []
        for (i, e) in edits.enumerated() {
            let count = tabs[activeTabIndex].content.components(separatedBy: e.oldText).count - 1
            if count == 1 {
                tabs[activeTabIndex].content = tabs[activeTabIndex].content.replacingOccurrences(of: e.oldText, with: e.newText)
                applied += 1
            } else {
                errors.append("Edit \(i+1): \(count) occurrences of target text.")
            }
        }
        if applied > 0 { tabs[activeTabIndex].isDirty = true }
        return (applied, errors)
    }

    func writeContent(_ content: String) -> Bool {
        guard activeTabIndex >= 0, activeTabIndex < tabs.count else { return false }
        tabs[activeTabIndex].pushUndo()
        tabs[activeTabIndex].content = content
        tabs[activeTabIndex].isDirty = true
        return true
    }

    func insertAtLine(_ line: Int, text: String) -> (success: Bool, linesInserted: Int) {
        guard activeTabIndex >= 0, activeTabIndex < tabs.count else { return (false, 0) }
        tabs[activeTabIndex].pushUndo()
        var lines = tabs[activeTabIndex].lines
        let idx = max(min(line - 1, lines.count), 0)
        let newLines = text.components(separatedBy: "\n")
        lines.insert(contentsOf: newLines, at: idx)
        tabs[activeTabIndex].content = lines.joined(separator: "\n")
        tabs[activeTabIndex].isDirty = true
        return (true, newLines.count)
    }

    func deleteLines(start: Int, end: Int) -> (success: Bool, linesDeleted: Int) {
        guard activeTabIndex >= 0, activeTabIndex < tabs.count else { return (false, 0) }
        tabs[activeTabIndex].pushUndo()
        var lines = tabs[activeTabIndex].lines
        let s = max(start - 1, 0)
        let e = min(end, lines.count)
        guard s < e else { return (false, 0) }
        lines.removeSubrange(s..<e)
        tabs[activeTabIndex].content = lines.joined(separator: "\n")
        tabs[activeTabIndex].isDirty = true
        return (true, e - s)
    }

    func markSaved(path: String) {
        if let idx = tabs.firstIndex(where: { $0.path == path }) {
            tabs[idx].isDirty = false
        }
    }

    /// Apply user keystrokes from a SwiftUI TextEditor binding. Skips when the
    /// new content is identical to avoid feedback loops while a tab is being
    /// rebuilt mid-switch.
    func updateActiveContent(_ new: String) {
        guard activeTabIndex >= 0, activeTabIndex < tabs.count else { return }
        guard tabs[activeTabIndex].content != new else { return }
        tabs[activeTabIndex].pushUndo()
        tabs[activeTabIndex].content = new
        tabs[activeTabIndex].isDirty = true
        let lineCount = max(1, tabs[activeTabIndex].lineCount)
        if tabs[activeTabIndex].cursorLine > lineCount {
            tabs[activeTabIndex].cursorLine = lineCount
        }
    }

    /// Reorder tabs (drag-to-reorder in the tab bar). Keeps the previously
    /// active tab highlighted regardless of where it lands.
    func moveTab(from source: Int, to destination: Int) {
        guard source != destination,
              source >= 0, source < tabs.count,
              destination >= 0, destination <= tabs.count else { return }
        let activeID = activeTab?.id
        let moved = tabs.remove(at: source)
        let insertIndex = source < destination ? destination - 1 : destination
        tabs.insert(moved, at: max(0, min(insertIndex, tabs.count)))
        if let id = activeID, let newIdx = tabs.firstIndex(where: { $0.id == id }) {
            activeTabIndex = newIdx
        }
    }

    func markAllSaved() {
        for i in tabs.indices { tabs[i].isDirty = false }
    }

    func undo() -> Bool {
        guard activeTabIndex >= 0, activeTabIndex < tabs.count else { return false }
        return tabs[activeTabIndex].undo()
    }

    func goTo(line: Int, col: Int? = nil) -> String? {
        guard activeTabIndex >= 0, activeTabIndex < tabs.count else { return nil }
        let lines = tabs[activeTabIndex].lines
        let clampedLine = max(1, min(line, lines.count))
        tabs[activeTabIndex].cursorLine = clampedLine
        tabs[activeTabIndex].cursorCol = col ?? 1

        let start = max(clampedLine - 6, 0)
        let end = min(clampedLine + 5, lines.count)
        return lines[start..<end].enumerated().map { offset, text in
            let num = start + offset + 1
            let marker = num == clampedLine ? " > " : "   "
            return String(format: "%@%4d  %@", marker, num, text)
        }.joined(separator: "\n")
    }

    var dirtyTabs: [IDETab] { tabs.filter(\.isDirty) }

    // MARK: - Symbol Extraction

    func extractSymbols(path: String? = nil) -> [IDESymbol] {
        let tab: IDETab
        if let p = path, let t = tabs.first(where: { $0.path == p }) { tab = t }
        else if let t = activeTab { tab = t }
        else { return [] }

        return IDEEditorState.parseSymbols(from: tab.content, language: tab.language)
    }

    static func parseSymbols(from content: String, language: String?) -> [IDESymbol] {
        var symbols: [IDESymbol] = []
        let lines = content.components(separatedBy: "\n")

        let patterns: [(String, IDESymbolKind)] = [
            (#"(?:public |private |internal |open |fileprivate )?func\s+(\w+)"#, .function),
            (#"(?:public |private |internal |open |fileprivate )?class\s+(\w+)"#, .classType),
            (#"(?:public |private |internal |open |fileprivate )?struct\s+(\w+)"#, .structType),
            (#"(?:public |private |internal |open |fileprivate )?enum\s+(\w+)"#, .enumType),
            (#"(?:public |private |internal |open |fileprivate )?protocol\s+(\w+)"#, .protocolType),
            (#"(?:public |private |internal |open |fileprivate )?extension\s+(\w+)"#, .extensionType),
            (#"(?:export\s+)?(?:async\s+)?function\s+(\w+)"#, .function),
            (#"(?:const|let|var)\s+(\w+)\s*="#, .variable),
            (#"def\s+(\w+)\s*\("#, .function),
            (#"class\s+(\w+)\s*[:\(]"#, .classType),
        ]

        for (lineIdx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("#") || trimmed.hasPrefix("*") { continue }

            for (pattern, kind) in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                      match.numberOfRanges >= 2,
                      let nameRange = Range(match.range(at: 1), in: line) else { continue }
                symbols.append(IDESymbol(name: String(line[nameRange]), kind: kind, line: lineIdx + 1, parent: nil))
                break
            }
        }
        return symbols
    }

    // MARK: - Diff

    func diffWithDisk(path: String, diskContent: String) -> String {
        let tab: IDETab
        if let t = tabs.first(where: { $0.path == path }) { tab = t }
        else { return "File not open in editor." }

        if tab.content == diskContent { return "No changes." }

        let oldLines = diskContent.components(separatedBy: "\n")
        let newLines = tab.content.components(separatedBy: "\n")
        return IDEEditorState.unifiedDiff(oldLines: oldLines, newLines: newLines, fileName: tab.fileName)
    }

    static func unifiedDiff(oldLines: [String], newLines: [String], fileName: String) -> String {
        var diff = "--- a/\(fileName)\n+++ b/\(fileName)\n"
        let maxLen = max(oldLines.count, newLines.count)
        var i = 0
        while i < maxLen {
            let oldLine = i < oldLines.count ? oldLines[i] : nil
            let newLine = i < newLines.count ? newLines[i] : nil
            if oldLine != newLine {
                let hunkStart = max(i - 2, 0)
                var hunkEnd = i
                while hunkEnd < maxLen {
                    let o = hunkEnd < oldLines.count ? oldLines[hunkEnd] : nil
                    let n = hunkEnd < newLines.count ? newLines[hunkEnd] : nil
                    if o == n {
                        var allSame = true
                        for j in (hunkEnd+1)..<min(hunkEnd+3, maxLen) {
                            let oj = j < oldLines.count ? oldLines[j] : nil
                            let nj = j < newLines.count ? newLines[j] : nil
                            if oj != nj { allSame = false; break }
                        }
                        if allSame { break }
                    }
                    hunkEnd += 1
                }
                let ctxEnd = min(hunkEnd + 2, maxLen)
                diff += "@@ -\(hunkStart+1),\(min(ctxEnd, oldLines.count) - hunkStart) +\(hunkStart+1),\(min(ctxEnd, newLines.count) - hunkStart) @@\n"
                for j in hunkStart..<ctxEnd {
                    let o = j < oldLines.count ? oldLines[j] : nil
                    let n = j < newLines.count ? newLines[j] : nil
                    if o == n { diff += " \(o ?? "")\n" }
                    else {
                        if let o = o { diff += "-\(o)\n" }
                        if let n = n { diff += "+\(n)\n" }
                    }
                }
                i = ctxEnd
            } else { i += 1 }
        }
        return diff.isEmpty ? "No changes." : diff
    }

    // MARK: - Language Detection

    static func detectLanguage(_ path: String) -> String? {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return languageMap[ext]
    }

    static let languageMap: [String: String] = [
        "swift": "swift", "py": "python", "js": "javascript", "ts": "typescript",
        "tsx": "typescriptreact", "jsx": "javascriptreact",
        "html": "html", "css": "css", "scss": "scss", "less": "less",
        "json": "json", "yaml": "yaml", "yml": "yaml", "toml": "toml",
        "md": "markdown", "rb": "ruby", "go": "go", "rs": "rust",
        "java": "java", "kt": "kotlin", "c": "c", "cpp": "cpp", "h": "c",
        "hpp": "cpp", "cs": "csharp", "php": "php", "sh": "bash",
        "zsh": "bash", "fish": "fish", "sql": "sql", "xml": "xml",
        "vue": "vue", "svelte": "svelte", "dart": "dart", "lua": "lua",
        "r": "r", "pl": "perl", "ex": "elixir", "exs": "elixir",
        "hs": "haskell", "ml": "ocaml", "zig": "zig", "nim": "nim",
        "txt": "plaintext", "log": "plaintext", "env": "dotenv",
        "dockerfile": "dockerfile", "makefile": "makefile",
        "gradle": "groovy", "tf": "terraform", "proto": "protobuf",
    ]
}
