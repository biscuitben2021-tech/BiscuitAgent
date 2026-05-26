// ProjectBrainStore.swift — Per-project persistent context documents. Each
// project owns a durable brain (`BISCUITS.md`) in its metadata directory plus
// project-folder files (`biscuit.md` and `handoff.md`) that humans and agents
// can edit directly.
// Location: Sources/Biscuits/Projects/
//
// Storage layout:
//   <workspace>/.biscuits/projects/<projectID>/BISCUITS.md
//   <project-folder>/biscuit.md
//   <project-folder>/handoff.md
//
// `BISCUITS.md` and `biscuit.md` are synced for durability and direct editing.
// `handoff.md` intentionally lives only in the project folder. Older hidden
// `.biscuits/projects/<projectID>/HANDOFF.md` files are read once for migration
// and then removed.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

@MainActor
final class ProjectBrainStore: ObservableObject {
    /// Per-project brain content, keyed by project ID.
    @Published private(set) var brains: [UUID: String] = [:]
    /// Per-project handoff content, keyed by project ID.
    @Published private(set) var handoffs: [UUID: String] = [:]

    /// Maximum size injected per project document. The full files on disk can
    /// be larger; prompt injection gets a truncation marker.
    static let promptInjectionCap: Int = 32 * 1024

    /// Starter template written into a freshly-created brain.
    static let starterTemplate = """
    # BISCUITS

    > This file is the persistent context the agent reads inside this project.
    > Edit it freely - the agent will pick up your changes on the next project
    > chat or routine. The visible mirror is `biscuit.md`; the app also keeps a
    > hidden `BISCUITS.md` copy for durability.

    ## What this project is

    (One paragraph: what are you trying to accomplish in this project?)

    ## Conventions and constraints

    - (Things the agent should always do)
    - (Things the agent should never do)
    - (File / folder layout if relevant)

    ## Recent decisions

    - YYYY-MM-DD - (a decision the agent should remember)

    ## Open questions

    - (Things the user is still figuring out)
    """

    /// Starter template written into a freshly-created handoff file.
    static let handoffTemplate = """
    # Handoff

    > This file is for the next agent session or human reviewer. Keep it short,
    > factual, and current. Do not store secrets, API keys, tokens, passwords,
    > private credentials, or raw sensitive data here.

    ## Current state

    - Status: Not started
    - Last updated: YYYY-MM-DD

    ## Session log

    - YYYY-MM-DD - Created handoff file.

    ## Changes made

    - (Files, features, fixes, or decisions completed)

    ## What to do next

    - (Concrete next action)

    ## Potential adds

    - (Ideas worth considering, not yet committed)

    ## Blockers / questions

    - (Anything unresolved)
    """

    private enum DocumentKind {
        case brain
        case handoff

        var canonicalFilename: String {
            switch self {
            case .brain: return "BISCUITS.md"
            case .handoff: return "HANDOFF.md"
            }
        }

        var mirrorFilename: String {
            switch self {
            case .brain: return "biscuit.md"
            case .handoff: return "handoff.md"
            }
        }

        var cacheLabel: String {
            switch self {
            case .brain: return "brain"
            case .handoff: return "handoff"
            }
        }
    }

    private struct DocumentCandidate {
        let url: URL
        let modifiedAt: Date
        let content: String
    }

    struct HandoffAppendResult: Equatable {
        let projectID: UUID
        let section: String
        let entry: String
        let updatedAt: Date
        let content: String
    }

    private let projectStore: ProjectStore
    private(set) var workspace: WorkspaceHandle?

    init(projectStore: ProjectStore) {
        self.projectStore = projectStore
    }

    /// Wire to a workspace. Idempotent on the same handle.
    func bind(to workspace: WorkspaceHandle) {
        if let existing = self.workspace, existing.rootURL == workspace.rootURL {
            return
        }
        self.workspace = workspace
        brains.removeAll()
        handoffs.removeAll()
    }

    // MARK: - Brain API (backwards-compatible)

    @discardableResult
    func loadBrain(for projectID: UUID) -> String {
        loadDocument(.brain, for: projectID)
    }

    func saveBrain(_ content: String, for projectID: UUID) throws {
        try saveDocument(content, kind: .brain, for: projectID)
    }

    /// Backwards-compatible seed entry point. It now ensures both context
    /// docs exist because project sessions need the brain and handoff together.
    func seedIfMissing(for projectID: UUID) {
        seedProjectDocsIfMissing(for: projectID)
    }

    func brainURL(for projectID: UUID) -> URL? {
        canonicalURL(for: .brain, projectID: projectID)
    }

    func brainMirrorURL(for projectID: UUID) -> URL? {
        mirrorURL(for: .brain, projectID: projectID)
    }

    /// Build the prompt-injection block for only the project brain. Existing
    /// callers keep their old behavior; new project flows should prefer
    /// `projectContextPromptBlock(for:)`.
    func promptBlock(for projectID: UUID) -> String? {
        let body = loadBrain(for: projectID).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        return """
        [BISCUITS.md]
        \(cappedForPrompt(body, filename: "BISCUITS.md"))
        [End BISCUITS.md]
        """
    }

    // MARK: - Handoff API

    @discardableResult
    func loadHandoff(for projectID: UUID) -> String {
        loadDocument(.handoff, for: projectID)
    }

    func saveHandoff(_ content: String, for projectID: UUID) throws {
        try saveDocument(content, kind: .handoff, for: projectID)
    }

    @discardableResult
    func appendHandoff(section rawSection: String,
                       entry rawEntry: String,
                       for projectID: UUID,
                       now: Date = Date()) throws -> HandoffAppendResult {
        let section = Self.normalizedHandoffSection(rawSection)
        guard !section.isEmpty else {
            throw ProjectBrainError.invalidHandoffAppend("Section cannot be empty.")
        }
        let entry = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entry.isEmpty else {
            throw ProjectBrainError.invalidHandoffAppend("Entry cannot be empty.")
        }

        seedProjectDocsIfMissing(for: projectID)
        let loaded = loadHandoff(for: projectID)
        let base = loaded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.handoffTemplate
            : loaded
        let lastUpdated = Self.handoffDateFormatter.string(from: now)
        let withTimestamp = Self.replacingLastUpdated(in: base, with: lastUpdated)
        let formattedEntry = Self.formattedHandoffEntry(entry, section: section, now: now)
        let updated = Self.appendingHandoffEntry(formattedEntry, toSection: section, in: withTimestamp)

        try saveHandoff(updated, for: projectID)
        return HandoffAppendResult(
            projectID: projectID,
            section: section,
            entry: formattedEntry,
            updatedAt: now,
            content: updated
        )
    }

    func handoffURL(for projectID: UUID) -> URL? {
        visibleURL(for: .handoff, projectID: projectID)
    }

    func handoffMirrorURL(for projectID: UUID) -> URL? {
        // Retained for callers from the old canonical+mirror layout.
        // `handoff.md` now has no hidden `.biscuits` counterpart.
        nil
    }

    func handoffLastModified(for projectID: UUID) -> Date? {
        [handoffURL(for: projectID)]
            .compactMap { $0 }
            .compactMap { url -> Date? in
                guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                return try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            .max()
    }

    // MARK: - Combined project context

    func seedProjectDocsIfMissing(for projectID: UUID) {
        seedDocumentIfMissing(.brain, template: Self.starterTemplate, for: projectID)
        seedDocumentIfMissing(.handoff, template: Self.handoffTemplate, for: projectID)
    }

    /// Drop the in-memory brain/handoff cache entries for `projectID`. The
    /// on-disk files live under the project's directory and are removed
    /// when `ProjectStore.delete` removes that directory; this purge clears
    /// the cache so a later `loadBrain` for a fresh project doesn't return
    /// stale content if a brand-new project re-uses (impossible-but-belt-and-
    /// braces) the same UUID. Called from `ProjectsCoordinator.deleteProject`.
    func purge(projectID: UUID) {
        brains.removeValue(forKey: projectID)
        handoffs.removeValue(forKey: projectID)
    }

    /// Combined context block for project-scoped chats and routines.
    func projectContextPromptBlock(for projectID: UUID) -> String? {
        let brain = loadBrain(for: projectID).trimmingCharacters(in: .whitespacesAndNewlines)
        let handoff = loadHandoff(for: projectID).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !brain.isEmpty || !handoff.isEmpty else { return nil }

        var parts: [String] = []
        parts.append("[Project context - biscuit.md + handoff.md]")
        parts.append("""
        You are working inside a Biscuits project. Treat `biscuit.md` as the durable project brain: how the project works, conventions, constraints, decisions, and things to pay attention to. Treat `handoff.md` as the handoff surface for the next agent or human: what changed, current state, what to do next, potential adds, blockers, and questions.

        For non-trivial project work, call `handoff_append(section:, entry:)` at meaningful checkpoints and before you finish, especially after file changes, decisions, tests, blockers, or follow-up ideas. Prefer that tool over raw edits because it keeps `handoff.md` structurally current and updates its Last updated marker. Keep entries concise and factual. Never write secrets, API keys, passwords, tokens, private credentials, or raw sensitive data into either project context file.
        """)
        if !brain.isEmpty {
            parts.append("""
            [biscuit.md / BISCUITS.md]
            \(cappedForPrompt(brain, filename: "BISCUITS.md"))
            [End biscuit.md / BISCUITS.md]
            """)
        }
        if !handoff.isEmpty {
            parts.append("""
            [Project handoff - handoff.md]
            \(cappedForPrompt(handoff, filename: "handoff.md"))
            [End project handoff]
            """)
        }
        parts.append("[End of project context]")
        return parts.joined(separator: "\n\n")
    }

    // MARK: - Internals

    private func loadDocument(_ kind: DocumentKind, for projectID: UUID) -> String {
        let urls = documentCandidateURLs(for: kind, projectID: projectID)
        guard !urls.isEmpty else { return "" }
        let candidates = urls.compactMap { readCandidate(at: $0) }
        guard let winner = candidates.max(by: { $0.modifiedAt < $1.modifiedAt }) else {
            cache("", kind: kind, projectID: projectID)
            return ""
        }
        do {
            try syncDocument(winner.content, kind: kind, for: projectID)
        } catch {
            BiscuitsLog.storage.warning("ProjectBrainStore.loadDocument sync failed for \(kind.cacheLabel, privacy: .public) \(projectID.uuidString, privacy: .public): \(error.localizedDescription)")
        }
        cache(winner.content, kind: kind, projectID: projectID)
        return winner.content
    }

    private func saveDocument(_ content: String, kind: DocumentKind, for projectID: UUID) throws {
        guard primaryURL(for: kind, projectID: projectID) != nil else {
            throw ProjectBrainError.workspaceUnavailable
        }
        try syncDocument(content, kind: kind, for: projectID)
        cache(content, kind: kind, projectID: projectID)
    }

    private func seedDocumentIfMissing(_ kind: DocumentKind, template: String, for projectID: UUID) {
        let urls = documentCandidateURLs(for: kind, projectID: projectID)
        guard !urls.isEmpty else { return }
        if urls.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            _ = loadDocument(kind, for: projectID)
            return
        }
        do {
            try saveDocument(template, kind: kind, for: projectID)
        } catch {
            BiscuitsLog.storage.warning("ProjectBrainStore.seedDocumentIfMissing failed for \(kind.cacheLabel, privacy: .public) \(projectID.uuidString, privacy: .public): \(error.localizedDescription)")
        }
    }

    private func syncDocument(_ content: String, kind: DocumentKind, for projectID: UUID) throws {
        switch kind {
        case .brain:
            guard let canonical = canonicalURL(for: kind, projectID: projectID) else {
                throw ProjectBrainError.workspaceUnavailable
            }
            try writeIfNeeded(content, to: canonical)
            if let mirror = mirrorURL(for: kind, projectID: projectID) {
                try writeIfNeeded(content, to: mirror)
            }
        case .handoff:
            guard let handoff = handoffURL(for: projectID) else {
                throw ProjectBrainError.workspaceUnavailable
            }
            try writeIfNeeded(content, to: handoff)
            try removeLegacyHiddenHandoffIfPresent(for: projectID)
        }
    }

    private func readCandidate(at url: URL) -> DocumentCandidate? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
            return DocumentCandidate(
                url: url,
                modifiedAt: values.contentModificationDate ?? .distantPast,
                content: content
            )
        } catch {
            BiscuitsLog.storage.warning("ProjectBrainStore: failed to read \(url.path, privacy: .public): \(error.localizedDescription)")
            return nil
        }
    }

    private func write(_ content: String, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        guard let data = content.data(using: .utf8) else {
            throw ProjectBrainError.encodingFailed
        }
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: url, options: [.atomic])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func writeIfNeeded(_ content: String, to url: URL) throws {
        if let existing = try? String(contentsOf: url, encoding: .utf8),
           existing == content {
            return
        }
        try write(content, to: url)
    }

    private func canonicalURL(for kind: DocumentKind, projectID: UUID) -> URL? {
        guard kind == .brain, let workspace else { return nil }
        return projectStore.projectDirectory(for: projectID, in: workspace)
            .appendingPathComponent(kind.canonicalFilename, isDirectory: false)
    }

    private func mirrorURL(for kind: DocumentKind, projectID: UUID) -> URL? {
        guard kind == .brain else { return nil }
        return visibleURL(for: kind, projectID: projectID)
    }

    private func visibleURL(for kind: DocumentKind, projectID: UUID) -> URL? {
        guard let workspace,
              let dir = projectStore.visibleDirectory(for: projectID, in: workspace) else {
            return nil
        }
        return dir.appendingPathComponent(kind.mirrorFilename, isDirectory: false)
    }

    private func primaryURL(for kind: DocumentKind, projectID: UUID) -> URL? {
        switch kind {
        case .brain:
            return canonicalURL(for: kind, projectID: projectID)
        case .handoff:
            return handoffURL(for: projectID)
        }
    }

    private func documentCandidateURLs(for kind: DocumentKind, projectID: UUID) -> [URL] {
        switch kind {
        case .brain:
            return [canonicalURL(for: kind, projectID: projectID), mirrorURL(for: kind, projectID: projectID)]
                .compactMap { $0 }
        case .handoff:
            return [handoffURL(for: projectID), legacyHiddenHandoffURL(for: projectID)]
                .compactMap { $0 }
        }
    }

    private func legacyHiddenHandoffURL(for projectID: UUID) -> URL? {
        guard let workspace else { return nil }
        return projectStore.projectDirectory(for: projectID, in: workspace)
            .appendingPathComponent(DocumentKind.handoff.canonicalFilename, isDirectory: false)
    }

    private func removeLegacyHiddenHandoffIfPresent(for projectID: UUID) throws {
        guard let legacy = legacyHiddenHandoffURL(for: projectID),
              FileManager.default.fileExists(atPath: legacy.path) else {
            return
        }
        try FileManager.default.removeItem(at: legacy)
    }

    private func cappedForPrompt(_ body: String, filename: String) -> String {
        if body.count > Self.promptInjectionCap {
            return String(body.prefix(Self.promptInjectionCap)) + "\n\n[Truncated - full \(filename) is on disk]"
        }
        return body
    }

    private func cache(_ content: String, kind: DocumentKind, projectID: UUID) {
        switch kind {
        case .brain:
            brains[projectID] = content
        case .handoff:
            handoffs[projectID] = content
        }
    }

    private static let knownHandoffSections: [String: String] = [
        "current state": "Current state",
        "state": "Current state",
        "status": "Current state",
        "session log": "Session log",
        "log": "Session log",
        "checkpoint": "Session log",
        "checkpoints": "Session log",
        "changes": "Changes made",
        "changes made": "Changes made",
        "changed": "Changes made",
        "decisions": "Changes made",
        "what to do next": "What to do next",
        "next": "What to do next",
        "next steps": "What to do next",
        "next actions": "What to do next",
        "todo": "What to do next",
        "potential adds": "Potential adds",
        "ideas": "Potential adds",
        "future": "Potential adds",
        "blockers": "Blockers / questions",
        "blockers questions": "Blockers / questions",
        "blockers / questions": "Blockers / questions",
        "questions": "Blockers / questions"
    ]

    private static let handoffTemplatePlaceholders: Set<String> = [
        "- (Files, features, fixes, or decisions completed)",
        "- (Concrete next action)",
        "- (Ideas worth considering, not yet committed)",
        "- (Anything unresolved)"
    ]

    private static let handoffDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        // BUG FIX (2026-05-18 audit, LOW-G): pin the calendar to ISO 8601
        // (Gregorian) so handoff timestamps render consistently for
        // users in non-Gregorian locales (e.g. Japanese era calendar,
        // Hebrew, Buddhist). POSIX locale alone does not pin the
        // calendar — `DateFormatter` falls back to `Calendar.current`,
        // which can produce era-year values like `0006-05-18` (Reiwa
        // year 6) on a Japanese user's Mac. Pinning makes the stored
        // dates portable across handoff exchanges.
        formatter.calendar = Calendar(identifier: .iso8601)
        return formatter
    }()

    private static func normalizedHandoffSection(_ raw: String) -> String {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^#+\s*"#, with: "", options: .regularExpression)
        let key = stripped
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "/", with: " / ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return knownHandoffSections[key] ?? stripped
    }

    private static func replacingLastUpdated(in content: String, with stamp: String) -> String {
        let pattern = #"(?m)^-\s*Last updated:\s*.*$"#
        if content.range(of: pattern, options: .regularExpression) != nil {
            return content.replacingOccurrences(
                of: pattern,
                with: "- Last updated: \(stamp)",
                options: .regularExpression
            )
        }
        return appendingHandoffEntry("- Last updated: \(stamp)", toSection: "Current state", in: content)
    }

    private static func formattedHandoffEntry(_ raw: String, section: String, now: Date) -> String {
        var lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        while lines.first?.isEmpty == true { lines.removeFirst() }
        while lines.last?.isEmpty == true { lines.removeLast() }
        guard let first = lines.first else { return "- " }

        let firstLine: String
        if section == "Session log" && !firstLineStartsWithDateOrBullet(first) {
            firstLine = "\(handoffDateFormatter.string(from: now)) - \(first)"
        } else {
            firstLine = first
        }

        if isMarkdownListItem(firstLine) {
            return ([firstLine] + lines.dropFirst().map { $0.isEmpty ? "" : "  \($0)" })
                .joined(separator: "\n")
        }
        return (["- \(firstLine)"] + lines.dropFirst().map { $0.isEmpty ? "" : "  \($0)" })
            .joined(separator: "\n")
    }

    private static func firstLineStartsWithDateOrBullet(_ line: String) -> Bool {
        if isMarkdownListItem(line) { return true }
        return line.range(of: #"^\d{4}-\d{2}-\d{2}\b"#, options: .regularExpression) != nil
    }

    private static func isMarkdownListItem(_ line: String) -> Bool {
        line.range(of: #"^(\s*[-*]\s+|\s*\d+\.\s+)"#, options: .regularExpression) != nil
    }

    private static func appendingHandoffEntry(_ entry: String, toSection section: String, in content: String) -> String {
        var lines = content.components(separatedBy: "\n")
        if lines.isEmpty {
            lines = ["# Handoff", ""]
        }

        if let headingIndex = lines.firstIndex(where: { handoffHeadingTitle($0) == section.lowercased() }) {
            var insertionIndex = lines.count
            for idx in lines.index(after: headingIndex)..<lines.count {
                if handoffHeadingTitle(lines[idx]) != nil {
                    insertionIndex = idx
                    break
                }
            }
            let sectionStart = lines.index(after: headingIndex)
            if insertionIndex > sectionStart {
                for idx in stride(from: insertionIndex - 1, through: sectionStart, by: -1) {
                    let trimmed = lines[idx].trimmingCharacters(in: .whitespacesAndNewlines)
                    if handoffTemplatePlaceholders.contains(trimmed) {
                        lines.remove(at: idx)
                        insertionIndex -= 1
                    }
                }
            }
            if insertionIndex > headingIndex + 1,
               lines[insertionIndex - 1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                insertionIndex -= 1
            }
            let insertLines = entry.components(separatedBy: "\n")
            lines.insert(contentsOf: insertLines, at: insertionIndex)
            return lines.joined(separator: "\n").ensuringTrailingNewline()
        }

        var base = content.trimmingCharacters(in: .newlines)
        if base.isEmpty {
            base = "# Handoff"
        }
        return "\(base)\n\n## \(section)\n\n\(entry)\n".ensuringTrailingNewline()
    }

    private static func handoffHeadingTitle(_ line: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"^##\s+(.+?)\s*$"#) else { return nil }
        let range = NSRange(line.startIndex..., in: line)
        guard let match = regex.firstMatch(in: line, range: range),
              let titleRange = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return String(line[titleRange]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

private extension String {
    func ensuringTrailingNewline() -> String {
        hasSuffix("\n") ? self : self + "\n"
    }
}

// MARK: - Errors

enum ProjectBrainError: Error, LocalizedError {
    case workspaceUnavailable
    case encodingFailed
    case invalidHandoffAppend(String)

    var errorDescription: String? {
        switch self {
        case .workspaceUnavailable: return "Workspace is not bound; cannot read or write the project context."
        case .encodingFailed:       return "Could not encode the project context as UTF-8."
        case .invalidHandoffAppend(let message): return message
        }
    }
}
