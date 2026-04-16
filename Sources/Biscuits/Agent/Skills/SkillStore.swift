import Foundation

// MARK: - Skill Store
// Persistence for skills on disk. Follows the SavedTaskStore pattern:
// actor isolation, JSON file-per-skill, BiscuitsStorage directory.
// Skills may live in categorized subdirectories (v2/Skills/{category}/{skillID}/)
// or directly at the root level (v2/Skills/{skillID}/) for backward compatibility.

actor SkillStore {
    private let baseDir: URL

    // MARK: - Category Classification

    static let categoryMap: [(keywords: [String], category: String)] = [
        (["research", "search", "lookup", "find", "investigate"], "research"),
        (["format", "render", "export", "pdf", "ppt", "document", "presentation"], "format"),
        (["code", "debug", "test", "refactor", "program", "develop"], "code"),
        (["data", "analyze", "chart", "graph", "visualize", "csv"], "data"),
        (["email", "message", "communicate", "notify", "send"], "communication"),
        (["file", "organize", "manage", "clean", "sort"], "organization"),
    ]

    init(baseDir: URL = BiscuitsStorage.directory(named: "v2/Skills")) {
        self.baseDir = baseDir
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
                // Update the manifest with the new category
                let encoder = BiscuitsStorage.makeEncoder()
                try encoder.encode(manifest).write(to: destination.appendingPathComponent("manifest.json"), options: .atomic)
            } catch {
                // If the move fails (e.g. destination exists), leave in place
                continue
            }
        }
    }

    /// Classify a manifest based on its keywords and description.
    private func classify(manifest: SkillManifest) -> String {
        let searchText = (manifest.keywords + [manifest.name, manifest.description])
            .joined(separator: " ").lowercased()

        for entry in Self.categoryMap {
            for keyword in entry.keywords {
                if searchText.contains(keyword) {
                    return entry.category
                }
            }
        }
        return "general"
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
        // Fall back to flat layout
        return skillDir(skillID)
    }

    // MARK: - Manifest

    func save(manifest: SkillManifest, body: String) throws {
        let dir = skillDir(manifest.id, category: manifest.category)
        let encoder = BiscuitsStorage.makeEncoder()
        try encoder.encode(manifest).write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
        try body.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        // Lineage tracking: if this skill has a parent, add this skill's ID to the parent's childSkillIDs.
        if let parentID = manifest.parentSkillID {
            updateParentChildIDs(parentID: parentID.uuidString, childID: manifest.id)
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
            try? encoder.encode(parent).write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
        }
    }

    func loadManifest(skillID: String) -> SkillManifest? {
        let path = resolveSkillDir(skillID).appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: path) else { return nil }
        return try? BiscuitsStorage.makeDecoder().decode(SkillManifest.self, from: data)
    }

    func loadAll() -> [SkillManifest] {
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
        try encoder.encode(snapshot).write(
            to: versionsDir.appendingPathComponent("\(snapshot.version).json"),
            options: .atomic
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
        try encoder.encode(cases).write(to: evalsDir.appendingPathComponent("cases.json"), options: .atomic)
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
        try encoder.encode(benchmark).write(to: evalsDir.appendingPathComponent("results.json"), options: .atomic)
    }

    func loadBenchmark(skillID: String) -> SkillBenchmark? {
        let path = resolveSkillDir(skillID).appendingPathComponent("evals/results.json")
        guard let data = try? Data(contentsOf: path) else { return nil }
        return try? BiscuitsStorage.makeDecoder().decode(SkillBenchmark.self, from: data)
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
