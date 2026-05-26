import Foundation

/// First-run loader that imports the 81 SKILL.md procedures shipped inside the
/// .app bundle (`Resources/BundledSkills/<id>/SKILL.md`) into the writable
/// per-user SkillStore.
///
/// Design:
///   * Source-of-truth lives inside the signed .app bundle so the app is
///     self-contained — no dependency on the developer-machine path.
///   * On every launch, `runIfNeeded()` walks the bundled tree and, for any
///     bundled skill NOT already present in the SkillStore (matched by `name`),
///     parses its YAML frontmatter, constructs a `SkillManifest`, and saves it.
///   * Idempotent: skills already imported are skipped silently. A skill the
///     user later deletes will be re-imported on the next launch — that's the
///     intended behavior for a bundled catalog.
///   * Parse failures are logged at `warning` and skipped — a single malformed
///     SKILL.md must never crash the loader.
///
/// Frontmatter format (hand-rolled parser — scalar keys + bracketed list):
///   ---
///   name: ab-test-design
///   description: One-line summary.
///   trust: curated
///   version: 1.0.0
///   categories: [experimentation, product, statistics]
///   ---
///   <body>
///
/// Yams is a Package.swift dependency for Tier 2 data tools but the bundled
/// frontmatter uses only a small subset of YAML (scalars + one bracketed list),
/// so a hand-rolled parser is simpler and avoids a Yams import in this module.
@MainActor
final class BundledSkillsLoader {
    private let skillStore: SkillStore

    init(skillStore: SkillStore) {
        self.skillStore = skillStore
    }

    // MARK: - Public

    /// Walk the bundled skill tree and import any skill whose `name` is not
    /// already present in the SkillStore. Safe to call on every launch.
    func runIfNeeded() async {
        guard let bundleRoot = Bundle.module.url(
            forResource: "BundledSkills", withExtension: nil
        ) else {
            BiscuitsLog.learning.warning(
                "BundledSkillsLoader: Bundle.module has no BundledSkills resource — import skipped."
            )
            return
        }

        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: bundleRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            BiscuitsLog.learning.warning(
                "BundledSkillsLoader: failed to enumerate \(bundleRoot.path, privacy: .public)"
            )
            return
        }

        // Existing skills indexed by name for O(1) dedup.
        let existingNames = Set(await skillStore.loadAll().map(\.name))

        var imported = 0
        var skipped = 0
        var failed = 0

        for dir in entries {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }

            let skillURL = dir.appendingPathComponent("SKILL.md")
            guard fm.fileExists(atPath: skillURL.path) else { continue }

            guard let raw = try? String(contentsOf: skillURL, encoding: .utf8) else {
                BiscuitsLog.learning.warning(
                    "BundledSkillsLoader: cannot read \(skillURL.lastPathComponent, privacy: .public)"
                )
                failed += 1
                continue
            }

            guard let parsed = Self.parseSkill(raw) else {
                BiscuitsLog.learning.warning(
                    "BundledSkillsLoader: frontmatter parse failed for \(dir.lastPathComponent, privacy: .public)"
                )
                failed += 1
                continue
            }

            // Idempotent re-import: skip if a skill with this name is already
            // on disk. We match by `name` because SkillManifest.init generates
            // a fresh UUID each time, so `id` comparisons would always fail.
            if existingNames.contains(parsed.name) {
                skipped += 1
                continue
            }

            // Use the first category as the primary bucket and the full list
            // as keywords — SkillStore auto-classifies if category is nil, but
            // we're providing one so its classify() path is bypassed.
            var manifest = SkillManifest(
                name: parsed.name,
                description: parsed.description,
                triggerDescription: parsed.description,
                keywords: parsed.categories,
                category: parsed.categories.first,
                parentSkillID: nil,
                lineageType: .manual
            )
            if !parsed.version.isEmpty {
                manifest.version = parsed.version
            }

            do {
                try await skillStore.save(manifest: manifest, body: raw)
                imported += 1
            } catch {
                BiscuitsLog.learning.error(
                    "BundledSkillsLoader: save failed for \(parsed.name, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                failed += 1
            }
        }

        BiscuitsLog.learning.info(
            "BundledSkillsLoader: imported=\(imported, privacy: .public) skipped=\(skipped, privacy: .public) failed=\(failed, privacy: .public)"
        )
    }

    // MARK: - Frontmatter Parser

    /// Subset of YAML frontmatter we care about.
    struct ParsedFrontmatter {
        var name: String
        var description: String
        var version: String
        var trust: String
        var categories: [String]
    }

    /// Parse the leading `---\n...\n---\n` block of a SKILL.md. Returns nil if
    /// the required `name` + `description` fields are missing.
    static func parseSkill(_ raw: String) -> ParsedFrontmatter? {
        // Tolerate a BOM or leading whitespace.
        var text = raw
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }

        // Frontmatter must open with `---` on the first non-empty line.
        var lines = text.components(separatedBy: .newlines)
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        guard let opener = lines.first, opener.trimmingCharacters(in: .whitespaces) == "---" else {
            return nil
        }
        lines.removeFirst()

        // Collect until the closing `---`.
        var frontmatterLines: [String] = []
        var closed = false
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces) == "---" {
                closed = true
                break
            }
            frontmatterLines.append(line)
        }
        guard closed else { return nil }

        // Parse `key: value` pairs (ignoring comments and blank lines).
        var fields: [String: String] = [:]
        for line in frontmatterLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let colonIdx = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: colonIdx)...])
                .trimmingCharacters(in: .whitespaces)
            fields[key.lowercased()] = value
        }

        guard let name = fields["name"], !name.isEmpty else { return nil }
        guard let description = fields["description"], !description.isEmpty else { return nil }

        let version = fields["version"] ?? "1.0.0"
        let trust = fields["trust"] ?? "curated"
        let categories = parseBracketedList(fields["categories"] ?? "")

        return ParsedFrontmatter(
            name: name,
            description: stripSurroundingQuotes(description),
            version: stripSurroundingQuotes(version),
            trust: stripSurroundingQuotes(trust),
            categories: categories
        )
    }

    /// Parse `[a, b, c]` or `[a,b,c]`. Returns `[]` for an empty or malformed
    /// value — the caller falls back to SkillStore's keyword classifier.
    private static func parseBracketedList(_ value: String) -> [String] {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return [] }
        let inner = String(trimmed.dropFirst().dropLast())
        return inner
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map(stripSurroundingQuotes)
            .filter { !$0.isEmpty }
    }

    /// Strip a single matched pair of leading/trailing quotes (either " or ').
    private static func stripSurroundingQuotes(_ s: String) -> String {
        guard s.count >= 2 else { return s }
        let first = s.first!
        let last = s.last!
        if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            return String(s.dropFirst().dropLast())
        }
        return s
    }
}
