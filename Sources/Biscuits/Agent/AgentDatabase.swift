import Foundation
import GRDB

// MARK: - Agent Database

/// Central SQLite database for all agent subsystems. Uses GRDB with WAL mode
/// for concurrent reads. Stored at ~/Library/Application Support/Biscuits/v2/AgentBrain/agent.db
///
/// Schema is built incrementally:
/// - Phase 1: events, kv_store
/// - Phase 3: entities, edges, clusters, vectors, memories
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - `dbPool: DatabasePool` is `let`-bound after init.
//  - GRDB's `DatabasePool` is documented thread-safe: every read closure
//    runs on a managed reader queue, every write closure runs serialized
//    on the dedicated writer queue. WAL mode enables concurrent reads.
// All mutation goes through GRDB's `DatabasePool` synchronization;
// no in-memory mutable state exists outside it.
final class AgentDatabase: @unchecked Sendable {
    let dbPool: DatabasePool

    init(path: String? = nil) throws {
        let dbPath = path ?? AgentDatabase.defaultPath
        let dir = (dbPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let config = Configuration()
        // SQL tracing can be enabled for debugging by uncommenting:
        // config.prepareDatabase { db in
        //     db.trace { BiscuitsLog.storage.debug("SQL: \($0)") }
        // }

        dbPool = try DatabasePool(path: dbPath, configuration: config)
        try migrate()
    }

    static var defaultPath: String {
        BiscuitsStorage.directory(named: "v2/AgentBrain")
            .appendingPathComponent("agent.db").path
    }

    // MARK: - Migrations

    private func migrate() throws {
        var migrator = DatabaseMigrator()

        // Phase 1: Events table
        migrator.registerMigration("createEvents") { db in
            try db.create(table: "events") { t in
                t.primaryKey("id", .text).notNull()
                t.column("type", .text).notNull()
                t.column("level", .text).notNull()
                t.column("timestamp", .datetime).notNull()
                t.column("toolName", .text)
                t.column("inputHash", .text)
                t.column("outputStatus", .boolean)
                t.column("durationMs", .double)
                t.column("tokensUsed", .integer)
                t.column("cost", .double)
                t.column("errorCode", .text)
                t.column("metadata", .text)   // JSON string
            }
            try db.create(index: "idx_events_type", on: "events", columns: ["type"])
            try db.create(index: "idx_events_timestamp", on: "events", columns: ["timestamp"])
            try db.create(index: "idx_events_toolName", on: "events", columns: ["toolName"])
        }

        // Phase 1: Key-value store
        migrator.registerMigration("createKVStore") { db in
            try db.create(table: "kv_store") { t in
                t.primaryKey("key", .text).notNull()
                t.column("namespace", .text).notNull()
                t.column("value", .text).notNull()   // JSON string
                t.column("updatedAt", .datetime).notNull()
            }
            try db.create(index: "idx_kv_namespace", on: "kv_store", columns: ["namespace"])
        }

        // Phase 3: Memory records
        migrator.registerMigration("createMemories") { db in
            try db.create(table: "memories") { t in
                t.primaryKey("id", .text).notNull()
                t.column("type", .text).notNull()
                t.column("content", .text).notNull()
                t.column("confidence", .double).notNull()
                t.column("source", .text).notNull()
                t.column("sensitivity", .text).notNull().defaults(to: "standard")
                t.column("decayRate", .double).notNull().defaults(to: 1.0)
                t.column("isPinned", .boolean).notNull().defaults(to: false)
                t.column("createdAt", .datetime).notNull()
                t.column("lastAccessed", .datetime).notNull()
                t.column("lastUpdated", .datetime).notNull()
                t.column("accessCount", .integer).notNull().defaults(to: 0)
                t.column("conversationID", .text)
                t.column("metadata", .text)
            }
            try db.create(index: "idx_memories_type", on: "memories", columns: ["type"])
            try db.create(index: "idx_memories_lastAccessed", on: "memories", columns: ["lastAccessed"])
            try db.create(index: "idx_memories_conversationID", on: "memories", columns: ["conversationID"])
        }

        // Phase 3: Knowledge graph — entities
        migrator.registerMigration("createEntities") { db in
            try db.create(table: "entities") { t in
                t.primaryKey("id", .text).notNull()
                t.column("type", .text).notNull()
                t.column("name", .text).notNull()
                t.column("attributes", .text)
                t.column("confidence", .double).notNull()
                t.column("source", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("lastAccessed", .datetime).notNull()
                t.column("lastUpdated", .datetime).notNull()
                t.column("clusterID", .text)
            }
            try db.create(index: "idx_entities_type", on: "entities", columns: ["type"])
            try db.create(index: "idx_entities_name", on: "entities", columns: ["name"])
            try db.create(index: "idx_entities_clusterID", on: "entities", columns: ["clusterID"])
        }

        // Phase 3: Knowledge graph — edges
        migrator.registerMigration("createEdges") { db in
            try db.create(table: "edges") { t in
                t.primaryKey("id", .text).notNull()
                t.column("fromEntityID", .text).notNull()
                    .references("entities", onDelete: .cascade)
                t.column("toEntityID", .text).notNull()
                    .references("entities", onDelete: .cascade)
                t.column("type", .text).notNull()
                t.column("strength", .double).notNull()
                t.column("decayRate", .double).notNull().defaults(to: 1.0)
                t.column("createdAt", .datetime).notNull()
                t.column("lastReinforced", .datetime).notNull()
            }
            try db.create(index: "idx_edges_from", on: "edges", columns: ["fromEntityID"])
            try db.create(index: "idx_edges_to", on: "edges", columns: ["toEntityID"])
        }

        // Phase 3: Knowledge graph — clusters
        migrator.registerMigration("createClusters") { db in
            try db.create(table: "clusters") { t in
                t.primaryKey("id", .text).notNull()
                t.column("name", .text).notNull()
                t.column("description", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("lastUpdated", .datetime).notNull()
            }
        }

        // Phase 3: Vector embeddings
        migrator.registerMigration("createVectors") { db in
            try db.create(table: "vectors") { t in
                t.primaryKey("id", .text).notNull()
                t.column("sourceID", .text).notNull()
                t.column("sourceType", .text).notNull()
                t.column("embedding", .blob).notNull()
                t.column("embeddingModel", .text).notNull()
                t.column("dimensions", .integer).notNull()
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(index: "idx_vectors_source", on: "vectors", columns: ["sourceID", "sourceType"])
        }

        // Phase 5+6: Skill metrics, healing patterns, triggers, workflows
        migrator.registerMigration("createPhase5_6Tables") { db in
            try db.create(table: "skill_metrics") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("skillID", .text).notNull()
                t.column("query", .text)
                t.column("success", .boolean).notNull()
                t.column("durationMs", .double)
                t.column("timestamp", .datetime).notNull()
            }
            try db.create(table: "healing_patterns") { t in
                t.primaryKey("id", .text).notNull()
                t.column("errorCode", .text).notNull()
                t.column("toolName", .text).notNull()
                t.column("strategy", .text).notNull()
                t.column("fix", .text)
                t.column("successCount", .integer).defaults(to: 0)
                t.column("failCount", .integer).defaults(to: 0)
                t.column("lastUsed", .datetime)
            }
            try db.create(table: "triggers") { t in
                t.primaryKey("id", .text).notNull()
                t.column("name", .text).notNull()
                t.column("enabled", .boolean).defaults(to: true)
                t.column("sourceType", .text).notNull()
                t.column("conditionJSON", .text).notNull()
                t.column("actionJSON", .text).notNull()
                t.column("cooldownSeconds", .integer).defaults(to: 300)
                t.column("lastFired", .datetime)
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(table: "workflows") { t in
                t.primaryKey("id", .text).notNull()
                t.column("name", .text).notNull()
                t.column("description", .text)
                t.column("stepsJSON", .text).notNull()
                t.column("enabled", .boolean).defaults(to: true)
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
        }

        // Edit History: snapshot table for replay/revert
        migrator.registerMigration("createEditSnapshots") { db in
            try db.create(table: "edit_snapshots") { t in
                t.primaryKey("id", .text).notNull()
                t.column("filePath", .text).notNull()
                t.column("operation", .text).notNull()
                t.column("toolName", .text).notNull()
                t.column("appID", .text).notNull()
                t.column("contentBefore", .text)
                t.column("contentAfter", .text)
                t.column("metadata", .text)          // JSON string
                t.column("timestamp", .datetime).notNull()
                t.column("conversationID", .text)
                t.column("sequenceNum", .integer).notNull()
            }
            try db.create(index: "idx_snapshots_filePath", on: "edit_snapshots", columns: ["filePath"])
            try db.create(index: "idx_snapshots_timestamp", on: "edit_snapshots", columns: ["timestamp"])
            try db.create(index: "idx_snapshots_sequenceNum", on: "edit_snapshots", columns: ["sequenceNum"])
        }

        // Activity panel: link events back to the conversation + message that produced them
        migrator.registerMigration("addEventConversationLink") { db in
            try db.alter(table: "events") { t in
                t.add(column: "conversationID", .text)
                t.add(column: "messageID", .text)
            }
            try db.create(
                index: "idx_events_conversationID",
                on: "events",
                columns: ["conversationID"]
            )
        }

        // Conversation branching: tag every snapshot with the fork branch it
        // belongs to so revert/replay can be scoped to the active branch.
        // Nil = main / parent branch.
        migrator.registerMigration("addBranchToSnapshots") { db in
            try db.alter(table: "edit_snapshots") { t in
                t.add(column: "branch", .text)
            }
            try db.create(
                index: "idx_snapshots_branch",
                on: "edit_snapshots",
                columns: ["branch"]
            )
        }

        // Phase 8: Platform gateway sessions
        migrator.registerMigration("createPlatformSessions") { db in
            try db.create(table: "platform_sessions") { t in
                t.column("platform", .text).notNull()
                t.column("platform_user_id", .text).notNull()
                t.column("conversation_id", .text).notNull()
                t.column("user_display_name", .text)
                t.column("created_at", .datetime).notNull()
                t.column("last_active", .datetime).notNull()
            }
            try db.create(
                index: "idx_platform_sessions_unique",
                on: "platform_sessions",
                columns: ["platform", "platform_user_id"],
                unique: true
            )
            try db.create(
                index: "idx_platform_sessions_conv",
                on: "platform_sessions",
                columns: ["conversation_id"]
            )
        }

        try migrator.migrate(dbPool)
    }
}
