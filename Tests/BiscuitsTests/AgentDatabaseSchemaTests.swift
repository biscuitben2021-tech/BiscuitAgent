import XCTest
import GRDB
@testable import Biscuits

/// Smoke tests for `AgentDatabase` schema migrations and parameterized SQL.
///
/// Every agent subsystem (`AgentEventStore`, `EditSnapshotStore`,
/// `MemoryStore`, knowledge graph, …) writes through this DB. A migration
/// regression silently breaks all of them. These tests just open a fresh
/// temp-path database, walk the resulting schema, and confirm the critical
/// tables / indexes / columns exist with the right shape — including the
/// columns added by post-Phase-1 migrations.
final class AgentDatabaseSchemaTests: XCTestCase {

    private var tempDir: URL!
    private var dbPath: String!
    private var db: AgentDatabase!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdb-schema-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        dbPath = tempDir.appendingPathComponent("agent.db").path
        db = try AgentDatabase(path: dbPath)
    }

    override func tearDown() async throws {
        db = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        dbPath = nil
        try await super.tearDown()
    }

    // MARK: - Required tables exist

    func testCoreTablesExist() throws {
        let expected: Set<String> = [
            "events", "kv_store", "memories",
            "entities", "edges", "clusters", "vectors",
            "skill_metrics", "healing_patterns", "triggers", "workflows",
            "edit_snapshots", "platform_sessions",
        ]
        try db.dbPool.read { db in
            let names: Set<String> = try Set(String.fetchAll(db,
                sql: "SELECT name FROM sqlite_master WHERE type='table'"))
            for table in expected {
                XCTAssertTrue(names.contains(table), "missing table: \(table)")
            }
        }
    }

    // MARK: - Activity-link migration columns exist

    func testEventsHasConversationAndMessageLinkColumns() throws {
        try db.dbPool.read { db in
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info('events')")
            let columnNames = Set(columns.compactMap { $0["name"] as? String })
            XCTAssertTrue(columnNames.contains("conversationID"),
                          "events.conversationID must exist (migration addEventConversationLink)")
            XCTAssertTrue(columnNames.contains("messageID"),
                          "events.messageID must exist (migration addEventConversationLink)")
        }
    }

    func testEditSnapshotsHasBranchColumn() throws {
        try db.dbPool.read { db in
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info('edit_snapshots')")
            let columnNames = Set(columns.compactMap { $0["name"] as? String })
            XCTAssertTrue(columnNames.contains("branch"),
                          "edit_snapshots.branch must exist (migration addBranchToSnapshots)")
        }
    }

    // MARK: - Indexes exist

    func testCriticalIndexesExist() throws {
        let expected: Set<String> = [
            "idx_events_type", "idx_events_timestamp", "idx_events_toolName",
            "idx_events_conversationID",
            "idx_memories_type", "idx_memories_lastAccessed",
            "idx_snapshots_filePath", "idx_snapshots_timestamp", "idx_snapshots_branch",
        ]
        try db.dbPool.read { db in
            let names: Set<String> = try Set(String.fetchAll(db,
                sql: "SELECT name FROM sqlite_master WHERE type='index'"))
            for idx in expected {
                XCTAssertTrue(names.contains(idx), "missing index: \(idx)")
            }
        }
    }

    // MARK: - Parameterized SQL round-trip (no injection vector)

    func testParameterizedKVInsertReadsBack() throws {
        // The KV store is the most-exercised parameterized-SQL surface in
        // the agent stack. Confirm a row-level round-trip works with both
        // ? positional and :name binding styles.
        try db.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO kv_store (key, namespace, value, updatedAt)
                VALUES (?, ?, ?, ?)
                """, arguments: ["my-key", "my-ns", "{\"x\":1}", Date()])
        }

        try db.dbPool.read { db in
            let value: String? = try String.fetchOne(db,
                sql: "SELECT value FROM kv_store WHERE namespace = ? AND key = ?",
                arguments: ["my-ns", "my-key"])
            XCTAssertEqual(value, "{\"x\":1}")
        }
    }

    func testParameterizedSQLEscapesQuotesSafely() {
        // Belt-and-suspenders: parameterized binding must not interpret a
        // raw quote in the value as SQL syntax. Without proper binding the
        // string "Bob's table'); DROP TABLE kv_store;--" would torpedo the
        // table.
        let payload = "Bob's table'); DROP TABLE kv_store;--"
        XCTAssertNoThrow(try db.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO kv_store (key, namespace, value, updatedAt)
                VALUES (?, ?, ?, ?)
                """, arguments: ["evil-key", "evil-ns", payload, Date()])
        })
        // Table must still exist after.
        XCTAssertNoThrow(try db.dbPool.read { db in
            _ = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM kv_store")
        })
        // And the row's value is the raw string, not interpreted SQL.
        try? db.dbPool.read { db in
            let val: String? = try String.fetchOne(db,
                sql: "SELECT value FROM kv_store WHERE key = ?",
                arguments: ["evil-key"])
            XCTAssertEqual(val, payload)
        }
    }

    // MARK: - WAL mode enabled

    func testWALModeIsEnabled() throws {
        try db.dbPool.read { db in
            let mode: String? = try String.fetchOne(db, sql: "PRAGMA journal_mode")
            // GRDB's DatabasePool sets WAL mode automatically. If it ever
            // regresses to delete/journal we lose concurrent reads.
            XCTAssertEqual(mode?.lowercased(), "wal",
                           "DatabasePool should configure WAL mode")
        }
    }

    // MARK: - Foreign key cascade on edges

    func testEdgesCascadeDeleteFromEntities() throws {
        // Insert an entity + an edge, delete the entity, the edge must go.
        let now = Date()
        try db.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO entities (id, type, name, confidence, source,
                                       createdAt, lastAccessed, lastUpdated)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: ["ent-1", "person", "Alice", 1.0, "test",
                                 now, now, now])
            try db.execute(sql: """
                INSERT INTO entities (id, type, name, confidence, source,
                                       createdAt, lastAccessed, lastUpdated)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: ["ent-2", "person", "Bob", 1.0, "test",
                                 now, now, now])
            try db.execute(sql: """
                INSERT INTO edges (id, fromEntityID, toEntityID, type,
                                    strength, createdAt, lastReinforced)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: ["edge-1", "ent-1", "ent-2", "knows",
                                 1.0, now, now])
        }

        try db.dbPool.write { db in
            // Enable foreign keys (GRDB enables them per connection by
            // default, but explicit is safer in test).
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            try db.execute(sql: "DELETE FROM entities WHERE id = ?",
                           arguments: ["ent-1"])
        }

        try db.dbPool.read { db in
            let edgeCount = try Int.fetchOne(db,
                sql: "SELECT COUNT(*) FROM edges WHERE id = ?",
                arguments: ["edge-1"]) ?? -1
            XCTAssertEqual(edgeCount, 0,
                           "deleting an entity must cascade to its edges")
        }
    }

    // MARK: - platform_sessions unique constraint

    func testPlatformSessionsUniquePerPlatformAndUser() throws {
        let now = Date()
        try db.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO platform_sessions
                    (platform, platform_user_id, conversation_id,
                     user_display_name, created_at, last_active)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: ["telegram", "user-1", "conv-1", "Alice",
                                 now, now])
        }

        // A duplicate (platform, user_id) row must raise — the unique
        // index `idx_platform_sessions_unique` covers it.
        var didThrow = false
        do {
            try db.dbPool.write { db in
                try db.execute(sql: """
                    INSERT INTO platform_sessions
                        (platform, platform_user_id, conversation_id,
                         user_display_name, created_at, last_active)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: ["telegram", "user-1", "conv-2",
                                     "Alice2", now, now])
            }
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow,
                      "(platform, platform_user_id) duplicate must throw")
    }
}
