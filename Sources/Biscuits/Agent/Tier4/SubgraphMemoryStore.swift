// SubgraphMemoryStore.swift — scope MemoryGraphStore + MemoryVectorStore
// queries to a named subgraph (Tier 4 substrate per
// tooladd4-22-4:16plan.md §"Cross-cutting infrastructure").
//
// Why:
//   Each Tier 4 investigation / watcher / scrape campaign accumulates
//   findings in the existing memory graph. Without scoping, one noisy
//   long-running job can pollute the global retrieval space for every
//   other turn. Scoping lets the retrieval layer say "pull from the
//   global nodes UNION the investigation-X subgraph" and never see
//   unrelated jobs' rows.
//
// How:
//   1. The `entities` and `edges` tables get a `subgraph_id TEXT` column
//      (NULL == global). SQLite doesn't support `ALTER TABLE ADD COLUMN
//      IF NOT EXISTS` natively, so we sniff `PRAGMA table_info` and add
//      the column only if it's missing — idempotent across restarts.
//   2. `SubgraphHandle` is a value type bound to a specific subgraph ID.
//      It exposes scoped `storeNode` / `storeEdge` / `queryRelated` /
//      `embeddingSimilaritySearch(within:)` that all filter by
//      `subgraph_id`.
//   3. Vector search: the `vectors` table doesn't need a new column.
//      Instead, the vector store is called with a `sourceType` of
//      `"subgraph:\(id)"` so entries are naturally namespaced.
//
// This file is a shim on top of existing stores — it doesn't replace
// them, and global-scope code paths still work unchanged.

import Foundation
import GRDB

actor SubgraphMemoryStore {
    private let dbPool: DatabasePool
    private weak var graphStore: MemoryGraphStore?
    private weak var vectorStore: MemoryVectorStore?

    init(database: AgentDatabase,
         graphStore: MemoryGraphStore? = nil,
         vectorStore: MemoryVectorStore? = nil) async throws {
        self.dbPool = database.dbPool
        self.graphStore = graphStore
        self.vectorStore = vectorStore
        try await ensureSchema()
    }

    /// Idempotent migration: add `subgraph_id TEXT` to `entities` and
    /// `edges` if missing. We check existence via `PRAGMA table_info`
    /// because SQLite's `ALTER TABLE` has no `IF NOT EXISTS` modifier.
    private func ensureSchema() async throws {
        try await dbPool.write { db in
            try Self.addColumnIfMissing(db: db, table: "entities",
                                        column: "subgraph_id", type: "TEXT")
            try Self.addColumnIfMissing(db: db, table: "edges",
                                        column: "subgraph_id", type: "TEXT")
            // Index to keep subgraph-scoped lookups cheap.
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS idx_entities_subgraph ON entities(subgraph_id)")
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS idx_edges_subgraph ON edges(subgraph_id)")
        }
    }

    // BUG FIX (HIGH-7): `table`, `column`, and `type` are interpolated raw
    // into SQL. Today every caller passes hardcoded strings so this is safe,
    // but the function signature accepts `String` and a future caller could
    // pass a user-controlled value, turning the PRAGMA/ALTER path into a
    // SQL-injection bomb. Whitelist the inputs against a fixed set of known-
    // good identifiers so any future drift fails fast.
    private static let allowedTables: Set<String> = ["entities", "edges"]
    private static let allowedColumns: Set<String> = ["subgraph_id"]
    private static let allowedTypes: Set<String> = ["TEXT", "INTEGER"]

    private static func addColumnIfMissing(db: Database,
                                           table: String,
                                           column: String,
                                           type: String) throws {
        guard allowedTables.contains(table) else {
            throw NSError(domain: "SubgraphMemoryStore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Table '\(table)' not in allowlist"])
        }
        guard allowedColumns.contains(column) else {
            throw NSError(domain: "SubgraphMemoryStore", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Column '\(column)' not in allowlist"])
        }
        guard allowedTypes.contains(type) else {
            throw NSError(domain: "SubgraphMemoryStore", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Type '\(type)' not in allowlist"])
        }
        let rows = try Row.fetchAll(db, sql: "PRAGMA table_info(\(table))")
        let existing = rows.compactMap { ($0["name"] as String?) }
        if existing.contains(column) { return }
        // Identifiers validated against the allowlists above — safe to
        // interpolate. ALTER is irreversible so the whitelist is the gate.
        try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
    }

    /// Return a handle bound to a specific subgraph ID. IDs are opaque
    /// strings — Tier 4 tools typically use the owning investigation's
    /// UUID string.
    func handle(for subgraphID: String) -> SubgraphHandle {
        SubgraphHandle(subgraphID: subgraphID, store: self)
    }

    /// Global-scope handle (subgraph_id IS NULL). Useful for code that
    /// wants to go through the same API surface without actually scoping.
    func globalHandle() -> SubgraphHandle {
        SubgraphHandle(subgraphID: nil, store: self)
    }

    // MARK: - Scoped operations (called by SubgraphHandle)

    fileprivate func storeNode(subgraphID: String?,
                               entityID: String,
                               type: String,
                               name: String,
                               attributes: String?,
                               confidence: Double,
                               source: String) throws {
        let now = Date()
        try dbPool.write { db in
            // BUG FIX (CRITICAL): INSERT OR REPLACE deletes the existing row
            // before inserting, which fires ON DELETE CASCADE on the edges
            // table — silently wiping every edge referencing this entity
            // across ALL subgraphs. It also nukes the clusterID column
            // (not listed in the INSERT) because the delete-then-insert
            // starts from scratch. Use ON CONFLICT DO UPDATE to update
            // in-place, preserving FK references and unlisted columns.
            try db.execute(sql: """
                INSERT INTO entities
                (id, type, name, attributes, confidence, source,
                 createdAt, lastAccessed, lastUpdated, subgraph_id)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    type = excluded.type,
                    name = excluded.name,
                    attributes = excluded.attributes,
                    confidence = excluded.confidence,
                    source = excluded.source,
                    lastAccessed = excluded.lastAccessed,
                    lastUpdated = excluded.lastUpdated,
                    subgraph_id = excluded.subgraph_id
            """, arguments: [
                entityID, type, name, attributes, confidence, source,
                now, now, now, subgraphID
            ])
        }
    }

    fileprivate func storeEdge(subgraphID: String?,
                               edgeID: String,
                               fromEntityID: String,
                               toEntityID: String,
                               type: String,
                               strength: Double) throws {
        let now = Date()
        try dbPool.write { db in
            // BUG FIX (CRITICAL): INSERT OR REPLACE silently resets
            // decayRate to its DEFAULT (1.0) because it deletes-then-
            // inserts and decayRate is not in the column list. Use
            // ON CONFLICT DO UPDATE to preserve decayRate and other
            // unlisted columns on re-store.
            try db.execute(sql: """
                INSERT INTO edges
                (id, fromEntityID, toEntityID, type, strength,
                 createdAt, lastReinforced, subgraph_id)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    fromEntityID = excluded.fromEntityID,
                    toEntityID = excluded.toEntityID,
                    type = excluded.type,
                    strength = excluded.strength,
                    lastReinforced = excluded.lastReinforced,
                    subgraph_id = excluded.subgraph_id
            """, arguments: [
                edgeID, fromEntityID, toEntityID, type, strength,
                now, now, subgraphID
            ])
        }
    }

    fileprivate func queryRelated(subgraphID: String?,
                                  entityID: String,
                                  limit: Int = 20) throws -> [String] {
        try dbPool.read { db in
            // Both in-scope and null-subgraph rows are visible to a
            // null handle; a scoped handle only sees its own subgraph.
            let sql: String
            let args: StatementArguments
            if let sid = subgraphID {
                sql = """
                    SELECT toEntityID FROM edges
                    WHERE fromEntityID = ? AND subgraph_id = ?
                    LIMIT ?
                """
                args = [entityID, sid, limit]
            } else {
                sql = """
                    SELECT toEntityID FROM edges
                    WHERE fromEntityID = ? AND subgraph_id IS NULL
                    LIMIT ?
                """
                args = [entityID, limit]
            }
            return try String.fetchAll(db, sql: sql, arguments: args)
        }
    }

    fileprivate func embeddingSimilaritySearch(subgraphID: String?,
                                               query: String,
                                               topK: Int) -> [VectorSearchResult] {
        guard let vectorStore else { return [] }
        let type = subgraphID.map { "subgraph:\($0)" } ?? "subgraph:_global"
        return vectorStore.search(query: query, topK: topK, sourceType: type)
    }

    fileprivate func storeEmbedding(subgraphID: String?,
                                    sourceID: String,
                                    text: String) throws {
        guard let vectorStore else { return }
        let type = subgraphID.map { "subgraph:\($0)" } ?? "subgraph:_global"
        try vectorStore.storeEmbedding(sourceID: sourceID, sourceType: type, text: text)
    }
}

// MARK: - SubgraphHandle

/// Value-type handle for operations scoped to a single subgraph. Pass
/// this around instead of the store actor — methods are still async
/// because they bottom out in actor calls.
struct SubgraphHandle {
    /// nil → global scope (operates on rows where `subgraph_id IS NULL`).
    let subgraphID: String?
    fileprivate let store: SubgraphMemoryStore

    func storeNode(entityID: String,
                   type: String,
                   name: String,
                   attributes: String? = nil,
                   confidence: Double = 1.0,
                   source: String) async throws {
        try await store.storeNode(
            subgraphID: subgraphID, entityID: entityID, type: type,
            name: name, attributes: attributes, confidence: confidence,
            source: source
        )
    }

    func storeEdge(edgeID: String = UUID().uuidString,
                   fromEntityID: String,
                   toEntityID: String,
                   type: String,
                   strength: Double = 1.0) async throws {
        try await store.storeEdge(
            subgraphID: subgraphID, edgeID: edgeID,
            fromEntityID: fromEntityID, toEntityID: toEntityID,
            type: type, strength: strength
        )
    }

    func queryRelated(entityID: String, limit: Int = 20) async throws -> [String] {
        try await store.queryRelated(
            subgraphID: subgraphID, entityID: entityID, limit: limit
        )
    }

    func storeEmbedding(sourceID: String, text: String) async throws {
        try await store.storeEmbedding(
            subgraphID: subgraphID, sourceID: sourceID, text: text
        )
    }

    func embeddingSimilaritySearch(query: String, topK: Int = 10) async -> [VectorSearchResult] {
        await store.embeddingSimilaritySearch(
            subgraphID: subgraphID, query: query, topK: topK
        )
    }
}
