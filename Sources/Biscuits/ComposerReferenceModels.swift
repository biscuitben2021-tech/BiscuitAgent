import Foundation

// MARK: - Composer References
//
// Lightweight @-mentions for the chat composer. The selected reference stays
// as a compact token in the visible prompt, and the send path prepends a small
// context block so the model gets the exact file/symbol without first spending
// a tool call to rediscover it.

enum ComposerReferenceKind: String, Equatable {
    case file
    case symbol
    case semantic
    case lspSymbol

    var label: String {
        switch self {
        case .file: return "File"
        case .symbol: return "Symbol"
        case .semantic: return "Semantic"
        case .lspSymbol: return "LSP"
        }
    }

    var systemImage: String {
        switch self {
        case .file: return "doc.text"
        case .symbol: return "curlybraces"
        case .semantic: return "sparkle.magnifyingglass"
        case .lspSymbol: return "scope"
        }
    }
}

struct ComposerReferenceSuggestion: Identifiable, Equatable {
    let id: String
    let kind: ComposerReferenceKind
    let title: String
    let subtitle: String
    let referenceText: String
    let preambleLine: String
}

struct ComposerReferenceMention: Identifiable, Equatable {
    let id = UUID()
    let suggestion: ComposerReferenceSuggestion
}

struct ComposerReferenceQuery: Equatable {
    let query: String
    let range: Range<String.Index>
}

enum ComposerReferenceTrigger {
    /// Returns the active @-query when the user is currently typing a token
    /// such as `@WorkspaceHandle` at the end of the draft. We intentionally
    /// avoid matching email addresses (`a@b.com`) by requiring a delimiter
    /// before the `@`.
    static func activeQuery(in text: String) -> ComposerReferenceQuery? {
        guard let atIndex = text.lastIndex(of: "@") else { return nil }

        if atIndex > text.startIndex {
            let previous = text[text.index(before: atIndex)]
            guard isMentionDelimiter(previous) else { return nil }
        }

        let afterAt = text.index(after: atIndex)
        let candidate = text[afterAt...]
        guard candidate.count <= 80 else { return nil }
        guard !candidate.contains(where: { $0.isNewline }) else { return nil }
        guard !candidate.contains(where: { $0.isWhitespace }) else { return nil }

        return ComposerReferenceQuery(
            query: String(candidate),
            range: atIndex..<text.endIndex
        )
    }

    static func replaceActiveQuery(in text: String, with referenceText: String) -> String {
        guard let query = activeQuery(in: text) else { return text }
        var updated = text
        updated.replaceSubrange(query.range, with: referenceText)
        if updated.last?.isWhitespace != true {
            updated.append(" ")
        }
        return updated
    }

    private static func isMentionDelimiter(_ char: Character) -> Bool {
        if char.isWhitespace || char.isNewline { return true }
        return "([{\"'`".contains(char)
    }
}

enum ComposerReferencePromptBuilder {
    static func prependReferences(
        to text: String,
        mentions: [ComposerReferenceMention]
    ) -> String {
        let active = activeMentions(in: text, mentions: mentions)
        guard !active.isEmpty else { return text }

        let lines = active.map { $0.suggestion.preambleLine }
        let block = "[Referenced context]\n\(lines.joined(separator: "\n"))\n\n"
        return block + text
    }

    private static func activeMentions(
        in text: String,
        mentions: [ComposerReferenceMention]
    ) -> [ComposerReferenceMention] {
        var seen = Set<String>()
        var result: [ComposerReferenceMention] = []
        for mention in mentions {
            let key = mention.suggestion.id
            guard !seen.contains(key) else { continue }
            guard text.contains(mention.suggestion.referenceText) else { continue }
            seen.insert(key)
            result.append(mention)
        }
        return result
    }
}

enum ComposerReferenceFormatting {
    static func file(path: String) -> ComposerReferenceSuggestion {
        let escapedPath = quote(path)
        return ComposerReferenceSuggestion(
            id: "file:\(path)",
            kind: .file,
            title: URL(fileURLWithPath: path).lastPathComponent,
            subtitle: path,
            referenceText: "@file(\(escapedPath))",
            preambleLine: "- File: \(path)"
        )
    }

    static func symbol(
        name: String,
        kind: ComposerReferenceKind,
        symbolKind: String,
        file: String,
        line: Int,
        detail: String?
    ) -> ComposerReferenceSuggestion {
        let pathLine = "\(file):\(line)"
        let escapedName = quote(name)
        let escapedFile = quote(file)
        let parenthesizedDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = parenthesizedDetail?.isEmpty == false ? " - \(parenthesizedDetail!)" : ""
        return ComposerReferenceSuggestion(
            id: "\(kind.rawValue):\(name):\(pathLine)",
            kind: kind,
            title: name,
            subtitle: "\(symbolKind) in \(pathLine)",
            referenceText: "@symbol(\(escapedName), path: \(escapedFile), line: \(line))",
            preambleLine: "- \(symbolKind.capitalized): \(name) in \(pathLine)\(suffix)"
        )
    }

    private static func quote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
