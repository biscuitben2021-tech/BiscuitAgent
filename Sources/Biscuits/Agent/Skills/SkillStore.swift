import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Skill Store
// Persistence for skills on disk. Follows the SavedTaskStore pattern:
// actor isolation, JSON file-per-skill, BiscuitsStorage directory.
// Skills may live in categorized subdirectories (v2/Skills/{category}/{skillID}/)
// or directly at the root level (v2/Skills/{skillID}/) for backward compatibility.

actor SkillStore {
    private let baseDir: URL

    // MARK: - Category Classification
    //
    // Categorisation is delegated to `CapabilityClassifier` so the
    // vocabulary matches the one used by `PluginManager` for installed
    // MCP tools. Folder names are short verbs (`create`, `format`,
    // `search`, …) so the agent's retrieval path can scope to a single
    // capability when intent keywords match — saving tokens on every
    // turn that doesn't need the full skill catalogue.

    private var didMigrate = false

    init(baseDir: URL = BiscuitsStorage.directory(named: "v2/Skills")) {
        self.baseDir = baseDir
        // Migration is deferred to the first read/write call to avoid
        // blocking the main thread during app startup. The migrate() method
        // performs multi-file I/O (contentsOfDirectory, decode, moveItem,
        // encode+write) that should not run synchronously in init.
    }

    /// Ensure migration has run. Called at the top of every public accessor.
    private func ensureMigrated() {
        guard !didMigrate else { return }
        didMigrate = true
        migrate()
    }

    // MARK: - Migration

    /// Scan root-level skill directories and move them into categorized folders.
    private func migrate() {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: baseDir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        ) else { return }

        for dir in contents {
            // Skip if this is already a category folder (contains no manifest.json at its level)
            let manifestPath = dir.appendingPathComponent("manifest.json")
            guard fm.fileExists(atPath: manifestPath.path) else { continue }

            // Load the manifest
            guard let data = try? Data(contentsOf: manifestPath),
                  var manifest = try? BiscuitsStorage.makeDecoder().decode(SkillManifest.self, from: data) else { continue }

            // Already categorized — skip
            if manifest.category != nil { continue }

            // Classify by keywords
            let category = classify(manifest: manifest)
            manifest.category = category

            // Move into category subdirectory
            let categoryDir = baseDir.appendingPathComponent(category, isDirectory: true)
            let destination = categoryDir.appendingPathComponent(manifest.id, isDirectory: true)
            do {
                try fm.createDirectory(at: categoryDir, withIntermediateDirectories: true)
                try fm.moveItem(at: dir, to: destination)
                // Update the manifest with the new category. TOCTOU guard mirrors
                // fix #131 on the primary save path — category-reorg rewrites the
                // same LLM-authored manifest content and must not birth at 0644.
                let encoder = BiscuitsStorage.makeEncoder()
                let mURL = destination.appendingPathComponent("manifest.json")
                let oldMask = umask(0o077)
                defer { umask(oldMask) }
                try encoder.encode(manifest).write(to: mURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: mURL.path)
            } catch {
                // If the move fails (e.g. destination exists), leave in place
                continue
            }
        }
    }

    /// Classify a manifest into a capability folder via the shared
    /// `CapabilityClassifier`. Returns the raw folder name (e.g.
    /// `"create"`, `"format"`, `"other"`).
    private func classify(manifest: SkillManifest) -> String {
        CapabilityClassifier.classify(
            name: manifest.name,
            description: manifest.description,
            keywords: manifest.keywords
        ).rawValue
    }

    // MARK: - Skill Directory Resolution

    private func skillDir(_ skillID: String, category: String? = nil) -> URL {
        let dir: URL
        if let category = category {
            dir = baseDir
                .appendingPathComponent(category, isDirectory: true)
                .appendingPathComponent(skillID, isDirectory: true)
        } else {
            dir = baseDir.appendingPathComponent(skillID, isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Resolve the actual directory for a skill, checking categorized paths first,
    /// then falling back to the flat root layout.
    private func resolveSkillDir(_ skillID: String) -> URL {
        let fm = FileManager.default
        // Check categorized paths first
        if let categories = try? fm.contentsOfDirectory(
            at: baseDir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        ) {
            for catDir in categories {
                let candidate = catDir.appendingPathComponent(skillID, isDirectory: true)
                    .appendingPathComponent("manifest.json")
                if fm.fileExists(atPath: candidate.path) {
                    return catDir.appendingPathComponent(skillID, isDirectory: true)
                }
            }
        }
        // BUG FIX: previously fell back to `skillDir(skillID)` which has the
        // side-effect of CREATING the directory via
        // `FileManager.createDirectory`. That meant every read-side call
        // (`loadManifest`, `loadBody`, `loadVersions`, `loadTestCases`,
        // `loadBenchmark`, `delete`) for a nonexistent skill ID
        // accidentally littered `<baseDir>/<skillID>/` empty stubs on disk.
        // Return the URL only — callers that legitimately need the directory
        // created (`save`, `saveVersion`, `saveTestCases`, `saveBenchmark`)
        // call `skillDir(...)` directly, which still creates as before.
        return baseDir.appendingPathComponent(skillID, isDirectory: true)
    }

    // MARK: - Manifest

    func save(manifest: SkillManifest, body: String) throws {
        ensureMigrated()
        let safeManifest = Self.scrubManifest(manifest)
        let safeBody = Self.scrubSkillBody(body)
        let dir = skillDir(safeManifest.id, category: safeManifest.category)
        let encoder = BiscuitsStorage.makeEncoder()
        // TOCTOU guard (drift from fix #91 pattern): SKILL.md is LLM-paraphrased
        // procedure extracted from an observed user workflow. SkillValidator's
        // security scan reduces the chance of verbatim credentials landing in
        // the body, but prompt exemplars and tool-output fragments frequently
        // contain URLs with embedded tokens, API endpoints, and PII the user
        // pasted into the seed prompt. Narrow the atomic-write birth mode to
        // 0600 via umask wrap so the file is never briefly world-readable
        // during the rename→open window.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        let manifestURL = dir.appendingPathComponent("manifest.json")
        let bodyURL = dir.appendingPathComponent("SKILL.md")
        try encoder.encode(safeManifest).write(to: manifestURL, options: .atomic)
        try safeBody.write(to: bodyURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bodyURL.path)

        // Lineage tracking: if this skill has a parent, add this skill's ID to the parent's childSkillIDs.
        if let parentID = safeManifest.parentSkillID {
            updateParentChildIDs(parentID: parentID.uuidString, childID: safeManifest.id)
        }
    }

    /// Adds a child skill ID to the parent's manifest on disk.
    private func updateParentChildIDs(parentID: String, childID: String) {
        guard var parent = loadManifest(skillID: parentID) else { return }
        let childUUID = UUID(uuidString: childID) ?? UUID()
        if !parent.childSkillIDs.contains(childUUID) {
            parent.childSkillIDs.append(childUUID)
            let dir = resolveSkillDir(parentID)
            let encoder = BiscuitsStorage.makeEncoder()
            // TOCTOU guard mirrors fix #131 on the primary save path — lineage
            // update rewrites the parent manifest and must not birth at 0644.
            let mURL = dir.appendingPathComponent("manifest.json")
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try? encoder.encode(parent).write(to: mURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: mURL.path)
        }
    }

    func loadManifest(skillID: String) -> SkillManifest? {
        ensureMigrated()
        let path = resolveSkillDir(skillID).appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: path) else { return nil }
        return try? BiscuitsStorage.makeDecoder().decode(SkillManifest.self, from: data)
    }

    func loadAll() -> [SkillManifest] {
        ensureMigrated()
        var manifests: [SkillManifest] = []
        let fm = FileManager.default

        guard let contents = try? fm.contentsOfDirectory(
            at: baseDir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        ) else { return [] }

        for dir in contents {
            // Direct child with manifest.json — flat (backward compat)
            let directManifest = dir.appendingPathComponent("manifest.json")
            if fm.fileExists(atPath: directManifest.path) {
                if let data = try? Data(contentsOf: directManifest),
                   let m = try? BiscuitsStorage.makeDecoder().decode(SkillManifest.self, from: data) {
                    manifests.append(m)
                }
                continue
            }

            // Category subdirectory — walk children
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            if let subDirs = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            ) {
                for subDir in subDirs {
                    let subManifest = subDir.appendingPathComponent("manifest.json")
                    if let data = try? Data(contentsOf: subManifest),
                       let m = try? BiscuitsStorage.makeDecoder().decode(SkillManifest.self, from: data) {
                        manifests.append(m)
                    }
                }
            }
        }

        return manifests
    }

    /// Load all skills belonging to a specific category.
    func loadAll(category: String) -> [SkillManifest] {
        let fm = FileManager.default
        let categoryDir = baseDir.appendingPathComponent(category, isDirectory: true)
        guard let subDirs = try? fm.contentsOfDirectory(
            at: categoryDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ) else { return [] }

        return subDirs.compactMap { dir in
            let manifestPath = dir.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: manifestPath) else { return nil }
            return try? BiscuitsStorage.makeDecoder().decode(SkillManifest.self, from: data)
        }
    }

    func loadBody(skillID: String) -> String? {
        let path = resolveSkillDir(skillID).appendingPathComponent("SKILL.md")
        return try? String(contentsOf: path, encoding: .utf8)
    }

    func delete(skillID: String) {
        let dir = resolveSkillDir(skillID)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Versioning

    func saveVersion(_ snapshot: SkillVersion, skillID: String) throws {
        let versionsDir = resolveSkillDir(skillID).appendingPathComponent("versions", isDirectory: true)
        try FileManager.default.createDirectory(at: versionsDir, withIntermediateDirectories: true)
        let encoder = BiscuitsStorage.makeEncoder()
        let safeSnapshot = SkillVersion(
            manifest: Self.scrubManifest(snapshot.manifest),
            body: Self.scrubSkillBody(snapshot.bodySnapshot),
            benchmark: snapshot.benchmark.map(Self.scrubBenchmark)
        )
        let versionURL = versionsDir.appendingPathComponent("\(safeSnapshot.version).json")
        // TOCTOU: narrow umask so the atomic-write temp file is born 0600.
        // Drift from fixes #131 / #145 which covered sibling save paths in this
        // file. SkillVersion snapshots carry the same LLM-paraphrased SKILL.md
        // body that can reference URLs with embedded tokens or PII pulled from
        // seed exemplars.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try encoder.encode(safeSnapshot).write(to: versionURL, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: versionURL.path
        )
    }

    func loadVersions(skillID: String) -> [SkillVersion] {
        let versionsDir = resolveSkillDir(skillID).appendingPathComponent("versions", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: versionsDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ) else { return [] }

        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { file in
                guard let data = try? Data(contentsOf: file) else { return nil }
                return try? BiscuitsStorage.makeDecoder().decode(SkillVersion.self, from: data)
            }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func rollback(skillID: String, toVersion version: String) throws {
        let versions = loadVersions(skillID: skillID)
        guard let target = versions.first(where: { $0.version == version }) else {
            throw SkillStoreError.versionNotFound(version)
        }
        try save(manifest: target.manifest, body: target.bodySnapshot)
    }

    // MARK: - Test Cases

    func saveTestCases(skillID: String, cases: [SkillTestCase]) throws {
        let evalsDir = resolveSkillDir(skillID).appendingPathComponent("evals", isDirectory: true)
        try FileManager.default.createDirectory(at: evalsDir, withIntermediateDirectories: true)
        let encoder = BiscuitsStorage.makeEncoder()
        // TOCTOU guard: test-case prompts may quote user credentials/PII
        // pasted into seed exemplars. Narrow birth mode to 0600.
        let casesURL = evalsDir.appendingPathComponent("cases.json")
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try encoder.encode(cases.map(Self.scrubTestCase)).write(to: casesURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: casesURL.path)
    }

    func loadTestCases(skillID: String) -> [SkillTestCase] {
        let path = resolveSkillDir(skillID).appendingPathComponent("evals/cases.json")
        guard let data = try? Data(contentsOf: path) else { return [] }
        return (try? BiscuitsStorage.makeDecoder().decode([SkillTestCase].self, from: data)) ?? []
    }

    func saveBenchmark(skillID: String, benchmark: SkillBenchmark) throws {
        let evalsDir = resolveSkillDir(skillID).appendingPathComponent("evals", isDirectory: true)
        try FileManager.default.createDirectory(at: evalsDir, withIntermediateDirectories: true)
        let encoder = BiscuitsStorage.makeEncoder()
        // TOCTOU guard: benchmark records carry per-case prompt fragments
        // and assistant outputs that can include credentials from the trace.
        let resultsURL = evalsDir.appendingPathComponent("results.json")
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try encoder.encode(Self.scrubBenchmark(benchmark)).write(to: resultsURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: resultsURL.path)
    }

    func loadBenchmark(skillID: String) -> SkillBenchmark? {
        let path = resolveSkillDir(skillID).appendingPathComponent("evals/results.json")
        guard let data = try? Data(contentsOf: path) else { return nil }
        return try? BiscuitsStorage.makeDecoder().decode(SkillBenchmark.self, from: data)
    }

    private static func scrubManifest(_ manifest: SkillManifest) -> SkillManifest {
        var safe = manifest
        safe.name = Redactor.scrubOrRedactSensitiveText(
            safe.name,
            replacement: "redacted-skill"
        )
        safe.description = Redactor.scrubOrRedactSensitiveText(
            safe.description,
            replacement: "[REDACTED — possible secret in skill description]"
        )
        safe.triggerDescription = Redactor.scrubOrRedactSensitiveText(
            safe.triggerDescription,
            replacement: "[REDACTED — possible secret in skill trigger]"
        )
        safe.keywords = safe.keywords.map(Redactor.scrub)
        safe.category = safe.category.map(Redactor.scrub)
        return safe
    }

    private static func scrubSkillBody(_ body: String) -> String {
        Redactor.scrubSensitiveLines(
            body,
            replacement: "[REDACTED — possible secret in skill body]"
        )
    }

    private static func scrubTestCase(_ testCase: SkillTestCase) -> SkillTestCase {
        SkillTestCase(
            id: testCase.id,
            prompt: Redactor.scrubOrRedactSensitiveText(
                testCase.prompt,
                replacement: "[REDACTED — possible secret in skill test prompt]"
            ),
            expectedOutput: Redactor.scrubOrRedactSensitiveText(
                testCase.expectedOutput,
                replacement: "[REDACTED — possible secret in skill expected output]"
            ),
            assertions: testCase.assertions.map { assertion in
                SkillAssertion(
                    text: Redactor.scrubOrRedactSensitiveText(
                        assertion.text,
                        replacement: "[REDACTED — possible secret in skill assertion]"
                    ),
                    type: assertion.type
                )
            }
        )
    }

    private static func scrubBenchmark(_ benchmark: SkillBenchmark) -> SkillBenchmark {
        SkillBenchmark(
            skillName: Redactor.scrubOrRedactSensitiveText(
                benchmark.skillName,
                replacement: "redacted-skill"
            ),
            withSkill: benchmark.withSkill,
            baseline: benchmark.baseline,
            iterationNumber: benchmark.iterationNumber,
            timestamp: benchmark.timestamp
        )
    }
}

enum SkillStoreError: LocalizedError {
    case versionNotFound(String)
    var errorDescription: String? {
        switch self {
        case .versionNotFound(let v): return "Skill version '\(v)' not found"
        }
    }
}
