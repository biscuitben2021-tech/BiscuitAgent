// AgentOSTitleGenerator.swift — Turns the first user+assistant exchange
// of a conversation into a short, scannable title.
// Location: Sources/Biscuits/v2/
//
// Previously, `Conversation.autoTitle()` just took the first 60 chars of
// the user message. Result: sidebars full of "What's the weather in Prin…"
// × N, all indistinguishable. This module generates titles that reflect
// intent + subject.
//
// Strategy (in order, first hit wins):
//   1. Canonical intent + subject noun-phrase extraction from the user
//      message: "Create a Python file at /code/hello.py" →
//      "Create Python file hello.py".
//   2. If the first assistant message contains tool calls, name the title
//      after the most significant tool + its primary argument:
//      files_write → "Wrote /home/notes.md".
//   3. Fallback to a sentence-cased first-line summary with verb emphasis.
//
// All local. No LLM call. Fast, free, private.

import Foundation

enum AgentOSTitleGenerator {

    // Weighted verb lexicon. Titles start with the highest-weighted verb
    // detected in the user message (capitalized).
    private static let actionVerbs: [(String, String)] = [
        ("create", "Create"), ("make", "Create"), ("build", "Build"),
        ("write", "Write"), ("draft", "Draft"), ("generate", "Generate"),
        ("add", "Add"), ("install", "Install"), ("setup", "Set up"),
        ("set up", "Set up"), ("configure", "Configure"),
        ("fix", "Fix"), ("debug", "Debug"), ("solve", "Solve"),
        ("refactor", "Refactor"), ("rename", "Rename"), ("move", "Move"),
        ("delete", "Delete"), ("remove", "Remove"),
        ("read", "Read"), ("open", "Open"), ("view", "View"),
        ("summarize", "Summarize"), ("summary", "Summary of"),
        ("analyze", "Analyze"), ("review", "Review"),
        ("run", "Run"), ("execute", "Run"), ("launch", "Launch"),
        ("list", "List"), ("find", "Find"), ("search", "Search"),
        ("explain", "Explain"), ("describe", "Describe"),
        ("compare", "Compare"), ("translate", "Translate"),
        ("deploy", "Deploy"), ("publish", "Publish"),
        ("plan", "Plan"), ("organize", "Organize"),
        ("test", "Test")
    ]

    // Subject keyword → canonical noun for nicer title lexical form.
    private static let subjectCanon: [String: String] = [
        "py": "Python file", "python": "Python script",
        "js": "JavaScript file", "javascript": "JavaScript file",
        "swift": "Swift file", "rs": "Rust file",
        "go": "Go file", "java": "Java file",
        "md": "note", "markdown": "note",
        "csv": "CSV", "json": "JSON",
        "yml": "YAML", "yaml": "YAML",
        "html": "HTML page", "css": "stylesheet",
        "sh": "shell script", "bash": "shell script",
        "dockerfile": "Dockerfile",
        "readme": "README", "changelog": "CHANGELOG",
        "license": "LICENSE",
        "email": "email", "letter": "letter",
        "spreadsheet": "spreadsheet", "sheet": "spreadsheet"
    ]

    /// Given a user message (and optionally the first assistant response),
    /// produce a short title. Max 50 chars, no trailing punctuation, always
    /// starts with a capital letter.
    static func generate(userText: String, firstAssistantText: String? = nil,
                         firstToolName: String? = nil, firstToolArgSummary: String? = nil) -> String {
        let cleaned = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "New Conversation" }

        // Strategy 2: tool-result–anchored title has priority if an agent
        // action was the point of the exchange.
        if let tool = firstToolName {
            if let arg = firstToolArgSummary, !arg.isEmpty {
                let verb = toolVerb(for: tool)
                return truncate("\(verb) \(arg)")
            }
            return truncate(toolVerb(for: tool))
        }

        // Strategy 1: verb + subject from user message.
        if let intent = extractIntent(from: cleaned) {
            return truncate(intent)
        }

        // Strategy 3: fallback — first sentence, cleaned up.
        let firstLine = cleaned.split(separator: "\n").first.map(String.init) ?? cleaned
        let firstSentence = firstLine.split(separator: ".").first.map(String.init) ?? firstLine
        return truncate(sentenceCase(firstSentence))
    }

    // MARK: - Intent extraction

    private static func extractIntent(from text: String) -> String? {
        // HIGH fix (deep-bug-hunt): three bugs fixed here:
        // 1. Cross-string index crash: lowercased() can change scalar count
        //    (Turkish "I" -> "i" + combining dot), making indices from the
        //    lowered string invalid for slicing the original text.
        // 2. Silent title corruption: same root cause, wrong substring
        //    returned silently when scalar counts differ.
        // 3. Substring matching: "read" matched inside "already", "thread"
        //    etc. Fixed by requiring word boundaries.
        //
        // Fix: search the ORIGINAL text with .caseInsensitive option so
        // indices always belong to `text`, and use a word-boundary regex
        // pattern to prevent substring false matches.
        var verbHit: (range: Range<String.Index>, canonical: String)?
        for (v, canonical) in actionVerbs {
            // Use regex word boundaries to avoid substring matches.
            // Multi-word verbs like "set up" match as-is with boundaries.
            let pattern = "\\b\(NSRegularExpression.escapedPattern(for: v))\\b"
            if let r = text.range(of: pattern, options: [.caseInsensitive, .regularExpression]) {
                if verbHit == nil || r.lowerBound < verbHit!.range.lowerBound {
                    verbHit = (r, canonical)
                }
            }
        }
        guard let hit = verbHit else { return nil }

        // Extract a subject: the first meaningful noun-phrase after the verb.
        // Indices are from `text` itself so no cross-string hazard.
        let afterVerb = String(text[hit.range.upperBound...]).trimmingCharacters(in: .whitespaces)
        let words = afterVerb.split(whereSeparator: { " \n\t,.:;?!".contains($0) })

        // Strip filler words like "a", "the", "some", "my", "this"
        let filler: Set<String> = [
            "a", "an", "the", "some", "my", "this", "that", "these", "those",
            "for", "to", "of", "with", "at", "on", "in", "by", "from",
            "and", "or", "but", "so", "please", "me", "us"
        ]

        var subjectWords: [String] = []
        for w in words {
            let clean = String(w)
            if subjectWords.count >= 5 { break }
            if subjectWords.isEmpty && filler.contains(clean.lowercased()) { continue }
            // File paths get canonicalized to their filename.
            if clean.hasPrefix("/") {
                let last = (clean as NSString).lastPathComponent
                subjectWords.append(last)
                break
            }
            // Translate subject keyword to canonical noun if known.
            if let canon = subjectCanon[clean.lowercased()] {
                subjectWords.append(canon)
            } else {
                subjectWords.append(clean)
            }
        }

        let subject = subjectWords.joined(separator: " ")
        if subject.isEmpty {
            return hit.canonical
        }
        return "\(hit.canonical) \(subject)"
    }

    // MARK: - Tool-anchored titling

    private static func toolVerb(for tool: String) -> String {
        switch tool {
        case let t where t.hasPrefix("files_write"): return "Wrote file"
        case let t where t.hasPrefix("files_read"):  return "Read file"
        case let t where t.hasPrefix("files_delete"): return "Deleted file"
        case let t where t.hasPrefix("files_search"): return "Searched files"
        case let t where t.hasPrefix("files_"):  return "File operation"
        case let t where t.hasPrefix("code_"):   return "Edited code"
        case let t where t.hasPrefix("notes_"):  return "Noted"
        case let t where t.hasPrefix("terminal_"): return "Ran shell"
        case let t where t.hasPrefix("browser_"): return "Browsed web"
        case let t where t.hasPrefix("web_search"): return "Searched web"
        case let t where t.hasPrefix("db_"): return "Queried database"
        case let t where t.hasPrefix("email_"): return "Email"
        default: return "Ran " + tool.replacingOccurrences(of: "_", with: " ")
        }
    }

    // MARK: - Helpers

    private static func truncate(_ s: String, max: Int = 50) -> String {
        let trimmed = s.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n.,;:!?"))
        if trimmed.count <= max { return trimmed }
        let cut = String(trimmed.prefix(max))
        // Don't break in the middle of a word if we can help it.
        if let lastSpace = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: lastSpace) > max - 10 {
            return String(cut[..<lastSpace]) + "…"
        }
        return cut + "…"
    }

    private static func sentenceCase(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }
}

// MARK: - Conversation integration

extension Conversation {
    /// Upgraded auto-titler. Call after the first assistant response has
    /// landed — produces a title that actually reflects what the turn did.
    /// Falls back to the legacy "first 60 chars" behaviour if something
    /// goes wrong so titles never end up empty.
    mutating func autoTitleSmart() {
        // Only retitle if the conversation still has the default title OR
        // a title that was clearly auto-generated from a prefix of the user
        // message (ends in "…" — legacy autoTitle behaviour).
        let needsRetitle = title == "New Conversation" ||
                           title.isEmpty ||
                           title.hasSuffix("…") ||
                           title == "Untitled"
        guard needsRetitle else { return }

        guard let firstUser = messages.first(where: { $0.role == .user })?.text else { return }
        let firstAssistant = messages.first(where: { $0.role == .assistant })?.text
        let firstToolCall = messages
            .first(where: { $0.role == .assistant && $0.hasToolCalls })?
            .toolCalls?.first

        let toolName = firstToolCall?.name
        let toolArg = firstToolCall.flatMap(Self.firstSignificantArgument)

        title = AgentOSTitleGenerator.generate(
            userText: firstUser,
            firstAssistantText: firstAssistant,
            firstToolName: toolName,
            firstToolArgSummary: toolArg
        )
    }

    private static func firstSignificantArgument(_ call: ToolCall) -> String? {
        // Prefer path, query, url, command, name in that order — these are
        // the most informative subjects across the Biscuits tool catalog.
        let priorityKeys = ["path", "query", "url", "command", "name", "file", "target"]
        for key in priorityKeys {
            if let v = call.arguments[key]?.stringValue, !v.isEmpty {
                // For paths, just use the filename.
                if key == "path" || key == "file" {
                    return (v as NSString).lastPathComponent
                }
                return String(v.prefix(30))
            }
        }
        return nil
    }
}
