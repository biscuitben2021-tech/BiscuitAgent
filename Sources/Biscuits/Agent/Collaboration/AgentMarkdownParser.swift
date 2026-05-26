import Foundation

// MARK: - Agent Markdown Parser
// Parses agent definition markdown files with YAML frontmatter into CollaborationAgent structs.
// No external YAML library needed — the frontmatter is simple key-value pairs.

enum AgentMarkdownParser {

    /// Parse a markdown file at the given URL into a CollaborationAgent.
    /// - Parameters:
    ///   - url: Path to the .md file.
    ///   - division: The division name (typically the parent directory name).
    /// - Returns: A CollaborationAgent, or nil if parsing fails.
    static func parse(url: URL, division: String) -> CollaborationAgent? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return parse(content: content, filename: url.deletingPathExtension().lastPathComponent, division: division)
    }

    /// Parse markdown content string into a CollaborationAgent.
    static func parse(content: String, filename: String, division: String) -> CollaborationAgent? {
        // Extract YAML frontmatter
        guard let frontmatter = extractFrontmatter(from: content) else { return nil }
        let meta = parseFrontmatter(frontmatter.yaml)

        guard let name = meta["name"], !name.isEmpty else { return nil }

        let body = frontmatter.body

        // Extract sections from the markdown body
        let sections = extractSections(from: body)

        return CollaborationAgent(
            id: filename,
            name: name,
            description: meta["description"] ?? "",
            division: division,
            color: meta["color"] ?? "gray",
            emoji: meta["emoji"] ?? "🤖",
            vibe: meta["vibe"] ?? "",
            systemPromptBody: body,
            sourceFile: "\(filename).md",
            identitySection: sections["identity"] ?? "",
            missionSection: sections["mission"] ?? "",
            rulesSection: sections["rules"] ?? "",
            communicationStyle: sections["communication"] ?? ""
        )
    }

    // MARK: - Frontmatter Extraction

    private struct FrontmatterResult {
        let yaml: String
        let body: String
    }

    /// Split content on `---` fences to separate YAML frontmatter from markdown body.
    private static func extractFrontmatter(from content: String) -> FrontmatterResult? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("---") else { return nil }

        let afterFirst = trimmed.dropFirst(3)
        guard let endRange = afterFirst.range(of: "\n---") else { return nil }

        let yaml = String(afterFirst[afterFirst.startIndex..<endRange.lowerBound])
        let bodyStart = afterFirst.index(endRange.upperBound, offsetBy: 0)
        let body = String(afterFirst[bodyStart...]).trimmingCharacters(in: .whitespacesAndNewlines)

        return FrontmatterResult(yaml: yaml, body: body)
    }

    /// Parse simple YAML key-value pairs (no nesting, no arrays).
    private static func parseFrontmatter(_ yaml: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in yaml.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            guard let colonIndex = trimmed.firstIndex(of: ":") else { continue }

            let key = trimmed[trimmed.startIndex..<colonIndex].trimmingCharacters(in: .whitespaces)
            var value = trimmed[trimmed.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)

            // Strip surrounding quotes
            if (value.hasPrefix("\"") && value.hasSuffix("\"")) ||
               (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }

            result[key] = value
        }
        return result
    }

    // MARK: - Section Extraction

    /// Extract named sections from markdown by `## ` headers.
    /// Returns a dictionary keyed by normalized section type.
    private static func extractSections(from body: String) -> [String: String] {
        var sections: [String: String] = [:]
        var currentKey: String?
        var currentContent: [String] = []

        for line in body.components(separatedBy: .newlines) {
            if line.hasPrefix("## ") {
                // Save the previous section
                if let key = currentKey {
                    sections[key] = currentContent.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                }

                // Classify the new section
                let header = line.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                currentKey = classifySection(header)
                currentContent = []
            } else {
                currentContent.append(line)
            }
        }

        // Save the last section
        if let key = currentKey {
            sections[key] = currentContent.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return sections
    }

    /// Map a section header to a normalized key.
    private static func classifySection(_ header: String) -> String? {
        // Remove emoji prefixes for matching
        let cleaned = header.unicodeScalars.filter { !$0.properties.isEmojiPresentation && !$0.properties.isEmoji }.map(String.init).joined().trimmingCharacters(in: .whitespaces).lowercased()

        // Order matters: more specific patterns before general ones to avoid
        // collisions (e.g. "Learning & Memory" vs "Your Identity & Memory").
        if cleaned.contains("identity") { return "identity" }
        if cleaned.contains("learning") && cleaned.contains("memory") { return "learning" }
        if cleaned.contains("memory") { return "identity" }
        if cleaned.contains("core mission") || cleaned.contains("mission") { return "mission" }
        if cleaned.contains("critical rules") || cleaned.contains("rules") { return "rules" }
        if cleaned.contains("communication") && !cleaned.contains("style") { return "communication" }
        if cleaned.contains("layout") && cleaned.contains("style") { return "communication" }
        if cleaned.contains("style") { return "communication" }
        if cleaned.contains("deliverable") { return "deliverables" }
        if cleaned.contains("workflow") { return "workflow" }
        if cleaned.contains("success") || cleaned.contains("metric") { return "metrics" }
        if cleaned.contains("advanced") || cleaned.contains("capabilities") { return "advanced" }
        if cleaned.contains("learning") { return "learning" }
        return nil
    }
}
