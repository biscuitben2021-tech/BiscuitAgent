import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Workflow Pattern Store
// Actor-isolated file persistence for workflow patterns. One JSON file per
// pattern in ~/Library/Application Support/Biscuits/v2/Workflows/.

actor WorkflowPatternStore {
    private let baseDir: URL

    init(baseDir: URL = BiscuitsStorage.directory(named: "v2/Workflows")) {
        self.baseDir = baseDir
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    }

    // MARK: - Path Validation

    /// Validate an ID is safe to use as a filename (UUID alphabet only).
    private func isValidID(_ id: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        return !id.isEmpty && id.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    // MARK: - CRUD

    func save(_ pattern: WorkflowPattern) throws {
        let encoder = BiscuitsStorage.makeEncoder()
        let data = try encoder.encode(pattern)
        let path = baseDir.appendingPathComponent("\(pattern.id).json")
        // TOCTOU guard (matches fixes #91/#103/#104/#110/#111/#112/#113/#114):
        // WorkflowPattern.promptExemplar is the raw user prompt that seeded
        // the pattern — users routinely paste credentials/tokens/PII into
        // prompts. The atomic-write temp file is born at 0644 before rename;
        // narrow birth mode to 0600 via umask wrap.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: path, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    func load(id: String) -> WorkflowPattern? {
        guard isValidID(id) else { return nil }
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
        guard isValidID(id) else { return }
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
