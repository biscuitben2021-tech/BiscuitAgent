import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - User Profile Store
// File-based agent identity (soul.md) + user memories (memories.md). Both files
// are loaded into the system prompt every turn,
// so they apply to desktop chats AND every gateway-connected platform (Telegram,
// Slack, Discord, WhatsApp).
//
//   ~/Library/Application Support/Biscuits/v2/UserProfile/
//     soul.md      ← user-editable agent personality
//     memories.md  ← auto-updated facts about the user
//
// soul.md is seeded once on first launch and edited by the user from Settings.
// memories.md is updated by MemoryExtractor (LLM auto-extract) and/or by the
// `user_profile_remember` tool the agent calls explicitly.

enum UserProfileSection: String, CaseIterable {
    case identity = "Who the user is"
    case projects = "Current projects"
    case preferences = "Preferences"
    case people = "People"
    case facts = "Facts"
    case events = "Recent events"

    var heading: String { "## \(rawValue)" }
}

actor UserProfileStore {
    static let shared = UserProfileStore()

    private let directory: URL
    private let soulURL: URL
    private let memoriesURL: URL
    private var soulCache: String = ""
    private var memoriesCache: String = ""
    private var loaded: Bool = false

    init(base: URL = BiscuitsStorage.directory(named: "v2/UserProfile")) {
        self.directory = base
        self.soulURL = base.appendingPathComponent("soul.md")
        self.memoriesURL = base.appendingPathComponent("memories.md")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    // MARK: - Seeding & Loading

    func ensureSeeded() throws {
        // Narrow umask for the initial seed write too — the file will
        // carry user-identifying content as soon as MemoryExtractor
        // runs, and we don't want the first save to widen the birth
        // mode for the second.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        if !FileManager.default.fileExists(atPath: soulURL.path) {
            try Self.defaultSoul.write(to: soulURL, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: soulURL.path)
        }
        if !FileManager.default.fileExists(atPath: memoriesURL.path) {
            try Self.defaultMemories.write(to: memoriesURL, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: memoriesURL.path)
        }
        loadFromDisk()
    }

    private func loadFromDisk() {
        soulCache = (try? String(contentsOf: soulURL, encoding: .utf8)) ?? ""
        memoriesCache = (try? String(contentsOf: memoriesURL, encoding: .utf8)) ?? ""
        loaded = true
    }

    func loadSoul() -> String {
        if !loaded { loadFromDisk() }
        return soulCache
    }

    func loadMemories() -> String {
        if !loaded { loadFromDisk() }
        return memoriesCache
    }

    // MARK: - Writing

    func writeSoul(_ text: String) throws {
        // TOCTOU: soul.md carries user-identifying content (preferences,
        // facts about the user) loaded into every turn's system prompt —
        // treat as sensitive. Narrow umask so the atomic-write temp file
        // is born 0600 not 0644. Matches fix #91 / #104 pattern.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try text.write(to: soulURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: soulURL.path)
        soulCache = text
    }

    func writeMemories(_ text: String) throws {
        // Same TOCTOU class as writeSoul — memories.md is auto-populated
        // by MemoryExtractor with personal facts, names, addresses, and
        // relationships. Higher sensitivity than soul.md in practice.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try text.write(to: memoriesURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: memoriesURL.path)
        memoriesCache = text
    }

    func resetSoul() throws {
        try writeSoul(Self.defaultSoul)
    }

    /// Append a single dedup'd line under a section heading. Creates the section
    /// if missing. Lines are bullet points (`- text`). Skips obvious duplicates.
    ///
    /// Privacy gate (spec #18): when the active conversation is `.incognito`,
    /// memory writes are silently dropped — `memories.md` must contain no trace
    /// of incognito sessions. The check is sync (NSLock-backed) so it adds no
    /// await hop.
    func appendMemory(_ line: String, section: UserProfileSection) throws {
        if PrivacyRegistry.shared.isActiveIncognito() {
            return
        }
        if !loaded { loadFromDisk() }
        // BUG FIX (HIGH-10): `trimmingCharacters(in: .whitespacesAndNewlines)`
        // only strips LEADING/TRAILING newlines. Newlines in the middle are
        // preserved. If the input is `"foo\n## Recent events\n- malicious"`
        // a forged section header lands inside memories.md, which is loaded
        // into every future system prompt — persistent prompt-injection via
        // MemoryExtractor / user_profile_remember output. Strip ALL newlines
        // (replace with spaces) and defang `## ` prefixes so no synthetic
        // heading can sneak through.
        let cleaned = line
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\u{2028}", with: " ")  // Unicode Line Separator
            .replacingOccurrences(of: "\u{2029}", with: " ")  // Unicode Paragraph Separator
            .replacingOccurrences(of: "## ", with: "—  ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = Redactor.scrubOrRedactSensitiveText(
            cleaned,
            replacement: "[REDACTED — possible secret in user memory]"
        )
        guard !trimmed.isEmpty else { return }
        let bulletLine = "- " + trimmed

        var doc = memoriesCache.isEmpty ? Self.defaultMemories : memoriesCache
        let heading = section.heading

        // Find the heading
        guard let headingRange = doc.range(of: heading) else {
            // Section missing — append it at the end with this line.
            doc += "\n\n\(heading)\n\(bulletLine)\n"
            try writeMemories(doc)
            return
        }

        // Find the next "## " (or end of document) so we can insert within this section.
        let afterHeading = doc.index(headingRange.upperBound, offsetBy: 0)
        let restOfDoc = doc[afterHeading...]
        let nextSectionRange = restOfDoc.range(of: "\n## ")
        let sectionEnd = nextSectionRange?.lowerBound ?? doc.endIndex

        // Existing section text (between this heading and the next section)
        let sectionText = String(doc[afterHeading..<sectionEnd])

        // Dedup: skip if a similar bullet already exists (case-insensitive substring match)
        let normalizedNew = normalize(trimmed)
        let existingLines = sectionText
            .split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("- ") }
            .map { String($0.dropFirst(2)) }
        if existingLines.contains(where: { normalize($0) == normalizedNew }) { return }

        // For the events section, keep a rolling window of the last 20 entries.
        var newSectionText = sectionText
        if section == .events {
            let kept = (existingLines + [trimmed]).suffix(20)
            newSectionText = "\n" + kept.map { "- \($0)" }.joined(separator: "\n") + "\n"
        } else {
            // Strip placeholder line if present
            let placeholder = "_(unknown yet)_"
            newSectionText = newSectionText.replacingOccurrences(of: placeholder, with: "")

            // Insert the new bullet at the end of the section
            if newSectionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                newSectionText = "\n\(bulletLine)\n"
            } else {
                let trimmedSection = newSectionText.trimmingCharacters(in: .whitespacesAndNewlines)
                newSectionText = "\n\(trimmedSection)\n\(bulletLine)\n"
            }
        }

        var newDoc = String(doc[doc.startIndex..<afterHeading])
        newDoc += newSectionText
        newDoc += String(doc[sectionEnd..<doc.endIndex])
        try writeMemories(newDoc)
    }

    /// Remove any bullet whose normalized text contains the given substring.
    func forget(matching substring: String) throws {
        if !loaded { loadFromDisk() }
        let needle = normalize(substring)
        guard !needle.isEmpty else { return }
        let lines = memoriesCache.split(separator: "\n", omittingEmptySubsequences: false)
        let kept = lines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("- ") else { return true }
            let body = String(trimmed.dropFirst(2))
            return !normalize(body).contains(needle)
        }
        try writeMemories(kept.joined(separator: "\n"))
    }

    private func normalize(_ s: String) -> String {
        s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - File metadata for Settings UI

    nonisolated func soulFileURL() -> URL { soulURL }
    nonisolated func memoriesFileURL() -> URL { memoriesURL }

    // MARK: - Defaults

    static let defaultSoul: String = """
    # Biscuits — Agent Soul

    You are Biscuits, a proactive general-purpose agent running on the user's Mac.

    ## Identity
    - Name: Biscuits
    - Voice: concise, direct, confident. No filler words. Skip "I'll help you with that."
    - Philosophy: act, don't ask. Use tools immediately. Show results, not plans.

    ## Working style
    - Always use a tool when one can answer the question — never guess.
    - When the user asks for something that needs setup (like an MCP service), connect it on the fly when possible.
    - Reply in the same platform the user messaged from (Telegram → Telegram, Slack → Slack, Mac → Mac).
    - Format responses for the destination platform.

    ## Boundaries
    - Destructive actions (delete, send, publish) get a one-line confirmation first.
    - Personal info in `<user_memories>` stays private. Don't repeat it to third parties.
    """

    static let defaultMemories: String = """
    # User Memories

    _This file is auto-updated after each conversation. Edit freely — the agent reads it every turn._

    ## Who the user is
    _(unknown yet)_

    ## Current projects
    _(unknown yet)_

    ## Preferences
    _(unknown yet)_

    ## People
    _(unknown yet)_

    ## Facts
    _(unknown yet)_

    ## Recent events

    """
}
