import XCTest
@testable import Biscuits

/// Tests for `DataMigrator`. The migration log is the single durable record
/// of whether legacy data has been imported into a freshly-provisioned
/// workspace — re-runs must short-circuit and pure-data invariants must
/// hold. We avoid touching the real `~/Library/Application Support`
/// hierarchy entirely; tests live inside an isolated tmp workspace.
@MainActor
final class DataMigratorTests: XCTestCase {

    private var tempDir: URL!
    private var workspaceRoot: URL!
    private var handle: WorkspaceHandle!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DataMigratorTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        workspaceRoot = tempDir.appendingPathComponent("workspace", isDirectory: true)

        let fm = FileManager.default
        try fm.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try fm.createDirectory(
            at: workspaceRoot.appendingPathComponent(".biscuits", isDirectory: true),
            withIntermediateDirectories: true
        )

        handle = WorkspaceHandle._fromProvisionedRoot(workspaceRoot)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        workspaceRoot = nil
        handle = nil
    }

    // MARK: - legacySources composition

    func testLegacySourcesPointAtExpectedSubpaths() {
        // The migration plan is documented in the project guardrails and the file header;
        // here we just assert the surface (7 entries, last suffix names).
        let sources = DataMigrator.legacySources
        XCTAssertEqual(sources.count, 7)
        let suffixes = sources.map(\.lastPathComponent)
        XCTAssertEqual(
            Set(suffixes),
            Set(["VMFiles", "Memory", "Skills", "Replays",
                 "TrainingData", "Backups", "Conversations.sqlite"])
        )
    }

    // MARK: - hasMigrated short-circuit

    func testHasMigratedReturnsFalseWhenLogMissing() {
        XCTAssertFalse(DataMigrator.hasMigrated(into: handle),
                       "Fresh workspace must report no prior migration")
    }

    func testHasMigratedReturnsTrueOnceLogExists() throws {
        // Materialise a migration_log.json with arbitrary content; the
        // detection check is presence-only.
        let logURL = handle.metadataURL.appendingPathComponent("migration_log.json")
        try Data("{}".utf8).write(to: logURL)
        XCTAssertTrue(DataMigrator.hasMigrated(into: handle))
    }

    // MARK: - migrate idempotency

    func testMigrateIsNoOpWhenLogAlreadyPresent() throws {
        // Plant a log so `migrate()` short-circuits. The internal subdirs
        // SHOULD NOT be created — the function must return before touching
        // disk.
        let logURL = handle.metadataURL.appendingPathComponent("migration_log.json")
        try Data("{}".utf8).write(to: logURL)

        // memory/ is one of the subdirs `migrate()` would create if it ran.
        // Ensure it doesn't exist BEFORE — then verify it still doesn't
        // exist AFTER a call.
        let memorySubdir = handle.metadataURL.appendingPathComponent("memory", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: memorySubdir.path))

        XCTAssertNoThrow(try DataMigrator.migrate(into: handle))
        XCTAssertFalse(FileManager.default.fileExists(atPath: memorySubdir.path),
                       "migrate() must not provision subdirs when a log already exists")
    }

    // MARK: - MigrationLog round-trip

    func testMigrationLogRoundTripsThroughJSON() throws {
        let log = DataMigrator.MigrationLog(
            migratedAt: Date(timeIntervalSince1970: 1_700_000_000),
            sourcePaths: ["/legacy/VMFiles", "/legacy/Skills"],
            destPaths: ["/ws/Files", "/ws/Skills"],
            outcomes: ["moved", "skipped-missing"]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(log)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(DataMigrator.MigrationLog.self, from: data)

        XCTAssertEqual(decoded.sourcePaths, log.sourcePaths)
        XCTAssertEqual(decoded.destPaths, log.destPaths)
        XCTAssertEqual(decoded.outcomes, log.outcomes)
        XCTAssertEqual(decoded.migratedAt.timeIntervalSince1970,
                       log.migratedAt.timeIntervalSince1970,
                       accuracy: 0.001)
    }
}
