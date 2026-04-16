import Foundation

// MARK: - Workflow Pattern Store
// Actor-isolated file persistence for workflow patterns. One JSON file per
// pattern in ~/Library/Application Support/Biscuits/v2/Workflows/.

actor WorkflowPatternStore {
    private let baseDir: URL

    init(baseDir: URL = BiscuitsStorage.directory(named: "v2/Workflows")) {
        self.baseDir = baseDir
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    }

    // MARK: - CRUD

    func save(_ pattern: WorkflowPattern) throws {
        let encoder = BiscuitsStorage.makeEncoder()
        let data = try encoder.encode(pattern)
        let path = baseDir.appendingPathComponent("\(pattern.id).json")
        try data.write(to: path, options: .atomic)
    }

    func load(id: String) -> WorkflowPattern? {
        let path = baseDir.appendingPathComponent("\(id).json")
        guard let data = try? Data(contentsOf: path) else { return nil }
        return try? BiscuitsStorage.makeDecoder().decode(WorkflowPattern.self, from: data)
    }

    func loadAll() -> [WorkflowPattern] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: baseDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ) else { return [] }

        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? BiscuitsStorage.makeDecoder().decode(WorkflowPattern.self, from: data)
            }
    }

    func delete(id: String) {
        let path = baseDir.appendingPathComponent("\(id).json")
        try? FileManager.default.removeItem(at: path)
    }

    /// Increment usage count and update lastUsedAt. Returns the updated pattern.
    @discardableResult
    func incrementUsage(id: String) throws -> WorkflowPattern? {
        guard var pattern = load(id: id) else { return nil }
        pattern.usageCount += 1
        pattern.lastUsedAt = Date()
        try save(pattern)
        return pattern
    }

    /// Find existing patterns whose similarityHash matches the given hash.
    func findByHash(_ hash: String) -> [WorkflowPattern] {
        loadAll().filter { $0.similarityHash == hash }
    }

    /// Mark a pattern as promoted to a skill.
    func markPromoted(patternID: String, skillID: String) throws {
        guard var pattern = load(id: patternID) else { return }
        pattern.promotedToSkillID = skillID
        try save(pattern)
    }
}
