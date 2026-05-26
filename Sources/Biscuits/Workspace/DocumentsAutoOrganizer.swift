// DocumentsAutoOrganizer.swift — Post-turn tidying pass that renames
// loose top-level files inside `<workspace>/Documents/` to a date-prefixed
// form so the user can scan the folder chronologically.
// Location: Sources/Biscuits/Workspace/
//
// Runs automatically after every assistant turn from
// `AssistantService.send` via a fire-and-forget detached task. The user's
// expectation: as the agent authors files into `Documents/`, every
// auto-grabbed file gets a name like `2026-05-01-agent-plan.md` so the
// folder stays sortable by date with no manual work.
//
// File naming format
// ------------------
// Renamed files take the form `YYYY-MM-DD-<short-slug>.<ext>` where:
//   * `YYYY-MM-DD` is today's date in the local timezone (the user's
//     idea of "today" on their Mac, not UTC).
//   * `<short-slug>` is a 2–6 word hyphenated description derived from
//     the file's first markdown heading, first non-empty line, or
//     filename stem (in that priority order). Lower-case, ASCII-only,
//     max 40 chars.
//   * `<ext>` is the original file extension, lower-cased.
//
// (The user wrote "5/1/26-agent-plan" as the example. macOS treats `/`
// as a path separator, so the on-disk format substitutes `/` → `-` and
// uses an unambiguous 4-digit year. The agent's mental model of "date +
// short summary" is preserved.)
//
// Design rules:
//   * **Non-LLM, deterministic, offline.** Slug derivation reads at most
//     8 KB from the head of the file — no network, no model calls.
//     Cheap enough to run every turn.
//   * **Top level only.** We rename regular files that sit directly in
//     `Documents/`. Existing subdirectories (whether agent-created or
//     user-organised) are left alone — the user has imposed structure
//     there and we should not second-guess them.
//   * **Symlink-safe.** Refuses to rename a symlink. The workspace
//     boundary doesn't allow following them, and silently renaming a
//     symlink would surprise the user.
//   * **Idempotent.** Files whose names already match the
//     `YYYY-MM-DD-<slug>.<ext>` pattern are skipped.
//   * **Best-effort.** Per-file failures are logged and skipped. The
//     organize sweep MUST NOT propagate an error up to the assistant
//     loop — a stuck file (permission denied, busy, etc.) cannot be
//     allowed to break chat for the user.
//   * **Recent-write window.** Files modified within the last 2 seconds
//     are skipped — moving / renaming a file mid-write can corrupt it.
//
// Threading: `actor` per the the project guardrails concurrency rules. Heavy I/O type
// with mutable state (`isOrganizing` debounce flag) — `actor` gives us
// compile-time isolation without a manual lock.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Filenames we deliberately leave alone even when they appear at the
/// top of `Documents/`. Pure metadata / OS noise that the user wouldn't
/// want shuffled into a date-prefixed slot.
private let kDocumentsSkippedNames: Set<String> = [
    ".DS_Store",
    ".localized",
    ".gitkeep",
    ".keep"
]

/// Maximum bytes read from the head of a text-like file when deriving a
/// slug. Anything past this is irrelevant for headings / first-line
/// extraction and would only slow the sweep on large files.
private let kSlugReadBudget = 8 * 1024

/// Maximum slug length in characters. Keeps full filename
/// `YYYY-MM-DD-<slug>.<ext>` comfortably under typical filesystem
/// limits and makes Finder display readable.
private let kMaxSlugLength = 40

/// One-shot organiser pass over `<workspace>/Documents/`. Builds nothing
/// during normal operation — zero retained state — so a single instance
/// per app process is fine. `actor` chosen over `enum` because we want a
/// per-instance debounce (`isOrganizing`) so concurrent post-turn
/// invocations collapse into a single in-flight sweep.
actor DocumentsAutoOrganizer {

    /// Set while a sweep is mid-flight. Concurrent calls return immediately
    /// rather than firing redundant scans.
    private var isOrganizing: Bool = false

    /// Singleton — one organiser per app process.
    static let shared = DocumentsAutoOrganizer()

    /// Scan `<workspaceRoot>/Documents/` and rename loose top-level files
    /// to `YYYY-MM-DD-<slug>.<ext>`. Idempotent — re-running on an
    /// already-renamed folder is a no-op.
    ///
    /// - Parameter workspaceRoot: absolute URL of the workspace root.
    /// - Returns: number of files successfully renamed. Zero on no-op or
    ///   missing folder. Caller can log this for diagnostics; failures
    ///   are logged inline and never thrown.
    @discardableResult
    func organize(workspaceRoot: URL) async -> Int {
        if isOrganizing {
            return 0
        }
        isOrganizing = true
        defer { isOrganizing = false }

        let documentsURL = workspaceRoot
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .appendingPathComponent("Documents", isDirectory: true)

        let fm = FileManager.default

        // Refuse to operate when `<workspace>/Documents` is itself a
        // symbolic link — the workspace contract bans symlinks and one
        // pointing outside the workspace would let the organiser walk
        // host directories.
        if let symLinkValues = try? documentsURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
           symLinkValues.isSymbolicLink == true {
            BiscuitsLog.storage.warning("DocumentsAutoOrganizer: \(documentsURL.path, privacy: .public) is a symlink — refusing to organise")
            return 0
        }

        // Bail silently if `Documents/` doesn't exist yet.
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: documentsURL.path, isDirectory: &rootIsDir),
              rootIsDir.boolValue else {
            return 0
        }

        // One-shot migration of the legacy bucket subfolders
        // (`Code/Notes/Images/Data/Papers/Other/`) created by the previous
        // version of this organiser. Flattens their contents back to the top
        // level of `Documents/` so the date-prefix rename pass below picks
        // them up. Guarded by a marker file in `.biscuits/` so it runs at
        // most once per workspace, even across re-installs.
        flattenLegacyBucketsIfNeeded(workspaceRoot: workspaceRoot,
                                     documentsURL: documentsURL,
                                     fm: fm)

        // List direct children only — never recurse. Subdirectories the
        // user (or agent) has already organised stay untouched.
        let children: [URL]
        do {
            children = try fm.contentsOfDirectory(
                at: documentsURL,
                includingPropertiesForKeys: [
                    .isRegularFileKey,
                    .isSymbolicLinkKey,
                    .contentModificationDateKey
                ],
                options: []
            )
        } catch {
            BiscuitsLog.storage.warning("DocumentsAutoOrganizer: cannot list \(documentsURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return 0
        }

        // Skip files modified within the last 2 seconds — another tool
        // (files_write, code_create, image_generate) may still be flushing.
        let recentWriteCutoff = Date().addingTimeInterval(-2)

        // Format today's date once per sweep.
        let datePrefix = Self.formatDatePrefix(Date())

        var renamed = 0
        for child in children {
            let name = child.lastPathComponent

            // Hidden files / OS metadata — leave alone.
            if name.hasPrefix(".") || kDocumentsSkippedNames.contains(name) {
                continue
            }

            let resourceValues: URLResourceValues
            do {
                resourceValues = try child.resourceValues(forKeys: [
                    .isRegularFileKey,
                    .isSymbolicLinkKey,
                    .contentModificationDateKey
                ])
            } catch {
                BiscuitsLog.storage.debug("DocumentsAutoOrganizer: stat failed for \(child.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
            if resourceValues.isSymbolicLink == true { continue }
            if resourceValues.isRegularFile != true { continue }
            if let mtime = resourceValues.contentModificationDate,
               mtime > recentWriteCutoff {
                continue
            }

            // Skip files that already match the canonical pattern.
            if Self.matchesDatePrefixPattern(name) { continue }

            // Skip files whose stem looks like a deliberate user-given name.
            // Heuristic (2026-05-18 user feedback — "test.txt was renamed to
            // 2026-05-18-recent-ai-updates.txt"):
            //   - Short stem (<= 24 chars)
            //   - Composed only of lowercase letters / digits / hyphens / underscores
            //   - At least one letter (rules out "12345.txt")
            // Auto-generated content names tend to be long or mixed-case (e.g.
            // "DocType-html-html-lang-en-head-meta.html"), so this preserves
            // explicit user filenames like "test.txt", "notes.md", "my-report.md"
            // while still organising the auto-generated long-form output.
            if Self.looksLikeUserGivenName(name) { continue }

            // Build the slug: heading → first non-empty line → filename
            // stem. Falls back to "note" if everything is empty.
            let slug = Self.deriveSlug(forFileAt: child)
            let ext = child.pathExtension.lowercased()
            let baseName = ext.isEmpty
                ? "\(datePrefix)-\(slug)"
                : "\(datePrefix)-\(slug).\(ext)"

            guard let dst = uniqueDestination(in: documentsURL,
                                              baseName: baseName,
                                              ext: ext,
                                              fm: fm) else {
                BiscuitsLog.storage.warning("DocumentsAutoOrganizer: no free name for \(name, privacy: .public)")
                continue
            }

            // Skip the rename if source and destination already resolve
            // to the same path (defensive — `matchesDatePrefixPattern`
            // already handles the canonical case).
            if dst.path == child.path { continue }

            do {
                try fm.moveItem(at: child, to: dst)
                renamed += 1
                BiscuitsLog.storage.info("DocumentsAutoOrganizer: \(name, privacy: .public) → \(dst.lastPathComponent, privacy: .public)")
            } catch {
                BiscuitsLog.storage.warning("DocumentsAutoOrganizer: failed to rename \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        if renamed > 0 {
            BiscuitsLog.storage.info("DocumentsAutoOrganizer: renamed \(renamed, privacy: .public) file(s) in \(documentsURL.path, privacy: .public)")
        }
        return renamed
    }

    // MARK: - Legacy bucket flattening

    /// Names of the kind-bucket subfolders the previous organiser created.
    /// We only flatten a folder if its name is in this list AND it is a
    /// regular directory — never a symlink, never a folder the user has
    /// created themselves with one of these names but populated with a
    /// nested structure of their own (the latter is preserved by walking
    /// only direct children and never recursing).
    private static let kLegacyBucketNames: Set<String> = [
        "Code", "Notes", "Images", "Data", "Papers", "Other"
    ]

    /// One-shot flatten: move the direct-child files of any legacy bucket
    /// subfolder back up to `Documents/`, then remove the now-empty bucket.
    /// Guarded by `<root>/.biscuits/.documents-flatten-v1` so it runs at
    /// most once per workspace. If `.biscuits/` doesn't exist yet (legacy
    /// workspace before April 2026) we bail without flattening — the
    /// provisioner will create the metadata dir on the next launch and
    /// this migration will run then.
    private func flattenLegacyBucketsIfNeeded(workspaceRoot: URL,
                                              documentsURL: URL,
                                              fm: FileManager) {
        let metadataURL = workspaceRoot
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .appendingPathComponent(".biscuits", isDirectory: true)
        var metaIsDir: ObjCBool = false
        guard fm.fileExists(atPath: metadataURL.path, isDirectory: &metaIsDir),
              metaIsDir.boolValue else {
            return
        }
        let marker = metadataURL.appendingPathComponent(".documents-flatten-v1", isDirectory: false)
        if fm.fileExists(atPath: marker.path) { return }

        guard let topLevel = try? fm.contentsOfDirectory(
            at: documentsURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            // Document directory listing failed — don't write the marker
            // so we'll retry next sweep.
            return
        }

        var bucketsTouched = 0
        for bucketURL in topLevel {
            let name = bucketURL.lastPathComponent
            guard Self.kLegacyBucketNames.contains(name) else { continue }

            let resourceValues = try? bucketURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard resourceValues?.isDirectory == true,
                  resourceValues?.isSymbolicLink != true else { continue }

            guard let bucketChildren = try? fm.contentsOfDirectory(
                at: bucketURL, includingPropertiesForKeys: nil, options: []
            ) else { continue }

            // Move each direct child up to `Documents/`. Nested directories
            // inside the bucket (rare, but possible if the user manually
            // organised) are moved as-is — we don't recurse into them.
            for child in bucketChildren {
                let dest = uniqueFlattenDestination(in: documentsURL,
                                                    name: child.lastPathComponent,
                                                    fm: fm)
                guard let dst = dest else { continue }
                do {
                    try fm.moveItem(at: child, to: dst)
                } catch {
                    BiscuitsLog.storage.warning("DocumentsAutoOrganizer: flatten failed for \(child.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
            // Remove the bucket if it ended up empty. Don't remove a
            // bucket the user has put nested folders into that we didn't
            // touch — `removeItem` will succeed only if the dir is empty.
            if let remaining = try? fm.contentsOfDirectory(at: bucketURL, includingPropertiesForKeys: nil),
               remaining.isEmpty {
                try? fm.removeItem(at: bucketURL)
            }
            bucketsTouched += 1
        }

        // Drop the marker so the migration is one-shot. `Data()` (empty)
        // is fine — the file's mere existence is the signal.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try? Data().write(to: marker, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)

        if bucketsTouched > 0 {
            BiscuitsLog.storage.info("DocumentsAutoOrganizer: flattened \(bucketsTouched, privacy: .public) legacy bucket(s)")
        }
    }

    /// Pick a non-colliding destination at the top of `dir` for a file
    /// originally named `name`. Used by the legacy bucket flatten — the
    /// flattened files keep their original names; the date-prefix rename
    /// pass that runs immediately after will give them their canonical
    /// `YYYY-MM-DD-<slug>.<ext>` form.
    private nonisolated func uniqueFlattenDestination(in dir: URL,
                                                      name: String,
                                                      fm: FileManager) -> URL? {
        let direct = dir.appendingPathComponent(name, isDirectory: false)
        if !fm.fileExists(atPath: direct.path) { return direct }
        let ns = name as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        for suffix in 2...1000 {
            let candidateName = ext.isEmpty
                ? "\(stem)-\(suffix)"
                : "\(stem)-\(suffix).\(ext)"
            let candidate = dir.appendingPathComponent(candidateName, isDirectory: false)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    // MARK: - Date prefix

    /// Format today as `YYYY-MM-DD` in the user's local timezone — the
    /// `Documents/` folder lives on the user's Mac so "today" follows
    /// their wall clock, not UTC.
    nonisolated static func formatDatePrefix(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// True iff `name` already starts with `YYYY-MM-DD-` and the date
    /// digits form a real-looking date prefix. We don't validate that
    /// the date is in the past — a future-dated file the user dropped
    /// in deliberately should still be left alone.
    nonisolated static func matchesDatePrefixPattern(_ name: String) -> Bool {
        // 11 characters of `YYYY-MM-DD-` plus at least one slug char.
        guard name.count >= 12 else { return false }
        let prefix = name.prefix(11)
        let chars = Array(prefix)
        // YYYY
        guard chars[0].isNumber, chars[1].isNumber, chars[2].isNumber, chars[3].isNumber else { return false }
        guard chars[4] == "-" else { return false }
        // MM
        guard chars[5].isNumber, chars[6].isNumber else { return false }
        guard chars[7] == "-" else { return false }
        // DD
        guard chars[8].isNumber, chars[9].isNumber else { return false }
        guard chars[10] == "-" else { return false }
        return true
    }

    /// Heuristic: does this filename look like a user typed it deliberately?
    /// We preserve such names instead of slug-renaming them.
    ///
    /// Rules:
    /// - Stem length <= 24 chars (auto-generated content stems tend to be long)
    /// - Stem characters: lowercase a-z, digits, hyphen, underscore only
    /// - At least one letter in the stem (rules out "12345.txt" — that's
    ///   probably a timestamp or ID a tool generated)
    ///
    /// Examples kept: `test.txt`, `notes.md`, `my-report.md`, `setup_v2.txt`
    /// Examples renamed: `DocType-html-html-lang-en-head-meta.html` (mixed
    /// case + too long), `Untitled.txt` (mixed case)
    nonisolated static func looksLikeUserGivenName(_ name: String) -> Bool {
        let ns = name as NSString
        let stem = ns.deletingPathExtension
        guard stem.count > 0, stem.count <= 24 else { return false }
        var hasLetter = false
        for ch in stem {
            if ch.isLetter {
                // Must be lowercase. Any uppercase = not a casual user name.
                if !ch.isLowercase { return false }
                hasLetter = true
            } else if ch.isNumber {
                continue
            } else if ch == "-" || ch == "_" {
                continue
            } else {
                return false
            }
        }
        return hasLetter
    }

    // MARK: - Slug derivation

    /// Derive a 2–6 word hyphenated slug from a file's content / name.
    /// Order: first markdown heading (`# Title`) → first non-empty line
    /// → filename stem. Falls back to `"note"`.
    nonisolated static func deriveSlug(forFileAt url: URL) -> String {
        // Read the head of the file — bounded to `kSlugReadBudget` bytes
        // so a 200 MB file doesn't cost real I/O time.
        let head = readHead(of: url, byteLimit: kSlugReadBudget)
        // BUG FIX: each candidate must be re-tested AFTER slugify because
        // slugify strips to ASCII `[a-z0-9]` and a heading composed
        // entirely of CJK / Cyrillic / emoji collapses to "". Prior code
        // returned the empty slug, producing malformed filenames like
        // `2026-04-28-.md`. Cascade through every fallback until one
        // yields a non-empty slug.
        if let candidate = headingFromMarkdown(head), !candidate.isEmpty {
            let s = slugify(candidate)
            if !s.isEmpty { return s }
        }
        if let firstLine = firstNonEmptyLine(in: head), !firstLine.isEmpty {
            let s = slugify(firstLine)
            if !s.isEmpty { return s }
        }
        let stem = (url.lastPathComponent as NSString).deletingPathExtension
        let stemSlug = slugify(stem)
        return stemSlug.isEmpty ? "note" : stemSlug
    }

    /// Read up to `byteLimit` bytes from the start of the file and
    /// decode as UTF-8 (replacement-on-error). Returns empty string on
    /// any I/O failure. We use `FileHandle` rather than `Data(contentsOf:)`
    /// to avoid loading the whole file when the head is enough.
    private nonisolated static func readHead(of url: URL, byteLimit: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let data: Data
        if #available(macOS 10.15.4, *) {
            data = (try? handle.read(upToCount: byteLimit)) ?? Data()
        } else {
            data = handle.readData(ofLength: byteLimit)
        }
        // Replacement-on-error so a binary file (PDF, image) just yields
        // garbage characters that fail the slug filters and we fall
        // through to the filename stem.
        return String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
    }

    /// Return the first markdown heading text, stripped of leading `#`
    /// markers. Honours ATX headings only — setext (`===` underlines)
    /// are rare in agent-authored content and not worth the parser cost.
    private nonisolated static func headingFromMarkdown(_ text: String) -> String? {
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("#") else { continue }
            // Drop leading `#` characters and any space after them.
            let body = trimmed.drop(while: { $0 == "#" })
            let stripped = body.trimmingCharacters(in: .whitespaces)
            if !stripped.isEmpty { return stripped }
        }
        return nil
    }

    /// Return the first non-empty, non-whitespace line of text.
    private nonisolated static func firstNonEmptyLine(in text: String) -> String? {
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// Lower-case, ASCII-only, hyphen-joined slug capped at
    /// `kMaxSlugLength` characters.
    private nonisolated static func slugify(_ raw: String) -> String {
        // Lowercase first so character-class checks work uniformly.
        let lowered = raw.lowercased()
        // Replace any character that isn't `[a-z0-9]` with a space so
        // word boundaries are preserved.
        var spaced = ""
        spaced.reserveCapacity(lowered.count)
        for scalar in lowered.unicodeScalars {
            if (scalar.value >= 0x30 && scalar.value <= 0x39) ||      // 0-9
               (scalar.value >= 0x61 && scalar.value <= 0x7A) {       // a-z
                spaced.unicodeScalars.append(scalar)
            } else {
                spaced.append(" ")
            }
        }
        // Collapse whitespace runs into single hyphens.
        let words = spaced.split(separator: " ", omittingEmptySubsequences: true)
        guard !words.isEmpty else { return "" }
        var joined = words.joined(separator: "-")
        // Cap to `kMaxSlugLength` without splitting a word mid-character.
        if joined.count > kMaxSlugLength {
            let cap = joined.prefix(kMaxSlugLength)
            // If we cut mid-word, walk back to the last hyphen.
            if let lastHyphen = cap.lastIndex(of: "-") {
                joined = String(cap[..<lastHyphen])
            } else {
                joined = String(cap)
            }
        }
        // Strip trailing hyphens that might survive the cap above.
        while joined.hasSuffix("-") { joined.removeLast() }
        return joined
    }

    // MARK: - Collision-safe destination

    /// Return the first non-colliding destination URL inside `dir` for a
    /// file whose desired name is `baseName`. Tries the base name first,
    /// then `<base>-2`, `<base>-3`, … up to 1000 attempts.
    private nonisolated func uniqueDestination(in dir: URL,
                                               baseName: String,
                                               ext: String,
                                               fm: FileManager) -> URL? {
        let direct = dir.appendingPathComponent(baseName, isDirectory: false)
        if !fm.fileExists(atPath: direct.path) {
            return direct
        }

        // Split into stem + extension so the suffix lands before the
        // extension: `2026-05-01-agent-plan-2.md`, not `...md-2`.
        let stem: String
        if ext.isEmpty {
            stem = baseName
        } else {
            let withoutDot = "." + ext
            if baseName.hasSuffix(withoutDot) {
                stem = String(baseName.dropLast(withoutDot.count))
            } else {
                stem = baseName
            }
        }

        for suffix in 2...1000 {
            let candidateName = ext.isEmpty
                ? "\(stem)-\(suffix)"
                : "\(stem)-\(suffix).\(ext)"
            let candidate = dir.appendingPathComponent(candidateName, isDirectory: false)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }
}
