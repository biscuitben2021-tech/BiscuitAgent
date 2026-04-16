import Foundation
import GRDB

// MARK: - Memory Graph Store
// Manages the knowledge graph (entities, edges, clusters) and memory records
// in SQLite via GRDB. Provides graph traversal via recursive CTEs.

final class MemoryGraphStore {
    private let dbPool: DatabasePool

    init(database: AgentDatabase) {
        self.dbPool = database.dbPool
    }

    /// Escape special LIKE characters to prevent injection.
    private func escapeLike(_ s: String) -> String {
        s.replacingOccurrences(of: "%", with: "\\%")
         .replacingOccurrences(of: "_", with: "\\_")
    }

    // MARK: - Memory CRUD

    func saveMemory(_ memory: MemoryRecord) throws {
        try dbPool.write { db in
            try memory.save(db)
        }
    }

    func saveMemories(_ memories: [MemoryRecord]) throws {
        try dbPool.write { db in
            for memory in memories {
                try memory.save(db)
            }
        }
    }

    func fetchMemory(id: String) throws -> MemoryRecord? {
        try dbPool.read { db in
            try MemoryRecord.fetchOne(db, key: id)
        }
    }

    func fetchMemories(type: MemoryType? = nil, limit: Int = 50) throws -> [MemoryRecord] {
        try dbPool.read { db in
            var query = MemoryRecord.all()
            if let type { query = query.filter(Column("type") == type.rawValue) }
            return try query
                .order(Column("lastAccessed").desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    func deleteMemory(id: String) throws {
        try dbPool.write { db in
            _ = try MemoryRecord.deleteOne(db, key: id)
            // Also delete associated vectors
            try db.execute(sql: "DELETE FROM vectors WHERE sourceID = ? AND sourceType = 'memory'", arguments: [id])
        }
    }

    /// Reinforce a memory on successful retrieval — reset decay timer, boost access count.
    func reinforceMemory(id: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE memories SET lastAccessed = ?, accessCount = accessCount + 1 WHERE id = ?",
                arguments: [Date(), id]
            )
        }
    }

    /// Update a memory's content when new information contradicts or supplements it.
    func updateMemory(id: String, content: String, confidence: Double) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE memories SET content = ?, confidence = ?, lastUpdated = ? WHERE id = ?",
                arguments: [content, confidence, Date(), id]
            )
        }
    }

    /// Pin/unpin a memory (pinned = immune to decay).
    func pinMemory(id: String, pinned: Bool) throws {
        try dbPool.write { db in
            try db.execute(sql: "UPDATE memories SET isPinned = ? WHERE id = ?", arguments: [pinned, id])
        }
    }

    /// Archive memories that have decayed below a threshold.
    func archiveDecayedMemories(threshold: Double = 0.1) throws -> Int {
        let now = Date()
        let memories = try fetchMemories(limit: 10000)
        var archived = 0
        try dbPool.write { db in
            for memory in memories where !memory.isPinned {
                if memory.effectiveConfidence(at: now) < threshold {
                    try db.execute(
                        sql: "UPDATE memories SET sensitivity = 'restricted' WHERE id = ?",
                        arguments: [memory.id]
                    )
                    archived += 1
                }
            }
        }
        return archived
    }

    // MARK: - Entity CRUD

    func saveEntity(_ entity: GraphEntity) throws {
        try dbPool.write { db in try entity.save(db) }
    }

    func fetchEntity(id: String) throws -> GraphEntity? {
        try dbPool.read { db in try GraphEntity.fetchOne(db, key: id) }
    }

    /// Fuzzy match entities by name (case-insensitive, substring).
    func findEntities(matching name: String, type: EntityType? = nil) throws -> [GraphEntity] {
        try dbPool.read { db in
            var query = GraphEntity.filter(Column("name").collating(.localizedCaseInsensitiveCompare).like("%\(escapeLike(name))%"))
            if let type { query = query.filter(Column("type") == type.rawValue) }
            return try query.limit(20).fetchAll(db)
        }
    }

    func fetchEntities(inCluster clusterID: String) throws -> [GraphEntity] {
        try dbPool.read { db in
            try GraphEntity.filter(Column("clusterID") == clusterID).fetchAll(db)
        }
    }

    /// Touch an entity's access timestamp and optionally merge new attributes.
    func reinforceEntity(id: String, mergeAttributes: [String: String]? = nil) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE entities SET lastAccessed = ?, lastUpdated = ? WHERE id = ?",
                arguments: [Date(), Date(), id]
            )
            if let attrs = mergeAttributes {
                // Fetch current attributes, merge, write back
                if let row = try Row.fetchOne(db, sql: "SELECT attributes FROM entities WHERE id = ?", arguments: [id]) {
                    let currentJSON: String? = row["attributes"]
                    var current: [String: String] = [:]
                    if let data = currentJSON?.data(using: .utf8) {
                        current = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
                    }
                    for (k, v) in attrs { current[k] = v }
                    let merged = try? String(data: JSONEncoder().encode(current), encoding: .utf8)
                    try db.execute(sql: "UPDATE entities SET attributes = ? WHERE id = ?", arguments: [merged, id])
                }
            }
        }
    }

    func deleteEntity(id: String) throws {
        try dbPool.write { db in
            _ = try GraphEntity.deleteOne(db, key: id)
            // Delete associated edges and vectors
            try db.execute(sql: "DELETE FROM edges WHERE fromEntityID = ? OR toEntityID = ?", arguments: [id, id])
            try db.execute(sql: "DELETE FROM vectors WHERE sourceID = ? AND sourceType = 'entity'", arguments: [id])
        }
    }

    // MARK: - Edge CRUD

    func saveEdge(_ edge: GraphEdge) throws {
        try dbPool.write { db in try edge.save(db) }
    }

    func findEdges(from entityID: String) throws -> [GraphEdge] {
        try dbPool.read { db in
            try GraphEdge.filter(Column("fromEntityID") == entityID).fetchAll(db)
        }
    }

    func findEdges(to entityID: String) throws -> [GraphEdge] {
        try dbPool.read { db in
            try GraphEdge.filter(Column("toEntityID") == entityID).fetchAll(db)
        }
    }

    /// Find or create an edge between two entities.
    func ensureEdge(from: String, to: String, type: EdgeType, strength: Double = 0.8) throws {
        try dbPool.write { db in
            let existing = try GraphEdge
                .filter(Column("fromEntityID") == from)
                .filter(Column("toEntityID") == to)
                .filter(Column("type") == type.rawValue)
                .fetchOne(db)

            if var edge = existing {
                // Reinforce existing edge
                edge.strength = min(1.0, edge.strength + 0.1)
                edge.lastReinforced = Date()
                try edge.update(db)
            } else {
                let edge = GraphEdge(from: from, to: to, type: type, strength: strength)
                try edge.insert(db)
            }
        }
    }

    func reinforceEdge(id: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE edges SET lastReinforced = ?, strength = CASE WHEN strength + 0.05 > 1.0 THEN 1.0 ELSE strength + 0.05 END WHERE id = ?",
                arguments: [Date(), id]
            )
        }
    }

    // MARK: - Cluster CRUD

    func saveCluster(_ cluster: GraphCluster) throws {
        try dbPool.write { db in try cluster.save(db) }
    }

    func fetchAllClusters() throws -> [GraphCluster] {
        try dbPool.read { db in try GraphCluster.fetchAll(db) }
    }

    func assignEntityToCluster(entityID: String, clusterID: String) throws {
        try dbPool.write { db in
            try db.execute(sql: "UPDATE entities SET clusterID = ? WHERE id = ?", arguments: [clusterID, entityID])
        }
    }

    // MARK: - Graph Traversal

    /// Walk the graph from a starting entity, following edges up to `maxHops` deep.
    /// Returns entities reachable within the hop limit, ordered by path strength.
    func traverse(from entityID: String, maxHops: Int = 3, minStrength: Double = 0.2) throws -> [TraversalResult] {
        try dbPool.read { db in
            // Recursive CTE for multi-hop graph traversal
            let rows = try Row.fetchAll(db, sql: """
                WITH RECURSIVE reachable(entityID, depth, pathStrength) AS (
                    -- Base: starting entity
                    SELECT ?, 0, 1.0

                    UNION ALL

                    -- Recursive: follow outgoing edges
                    SELECT e.toEntityID, r.depth + 1, r.pathStrength * e.strength
                    FROM reachable r
                    JOIN edges e ON e.fromEntityID = r.entityID
                    WHERE r.depth < ?
                      AND r.pathStrength * e.strength >= ?

                    UNION ALL

                    -- Also follow incoming edges (graph is bidirectional for traversal)
                    SELECT e.fromEntityID, r.depth + 1, r.pathStrength * e.strength
                    FROM reachable r
                    JOIN edges e ON e.toEntityID = r.entityID
                    WHERE r.depth < ?
                      AND r.pathStrength * e.strength >= ?
                )
                SELECT DISTINCT ent.*, r.depth, r.pathStrength
                FROM reachable r
                JOIN entities ent ON ent.id = r.entityID
                WHERE r.entityID != ?
                ORDER BY r.pathStrength DESC
                LIMIT 50
                """, arguments: [entityID, maxHops, minStrength, maxHops, minStrength, entityID])

            return rows.compactMap { row -> TraversalResult? in
                guard let entity = try? GraphEntity(row: row) else { return nil }
                return TraversalResult(
                    entity: entity,
                    depth: row["depth"] ?? 0,
                    pathStrength: row["pathStrength"] ?? 0
                )
            }
        }
    }

    /// Find memories linked to a specific entity (via the entity name appearing in memory content).
    func memoriesRelatedTo(entityName: String, limit: Int = 20) throws -> [MemoryRecord] {
        try dbPool.read { db in
            try MemoryRecord
                .filter(Column("content").like("%\(escapeLike(entityName))%"))
                .order(Column("lastAccessed").desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    // MARK: - Consolidation (episodic → semantic)

    /// Find episodic memories that share patterns and could be consolidated.
    func findConsolidationCandidates(minOccurrences: Int = 3) throws -> [[MemoryRecord]] {
        // Group episodic memories by similarity in content (simple keyword overlap)
        let episodes = try fetchMemories(type: .episodic, limit: 500)
        var groups: [String: [MemoryRecord]] = [:]

        for memory in episodes {
            // Extract key nouns (simple heuristic: words > 4 chars, not stopwords)
            let words = Set(memory.content.lowercased().split(separator: " ")
                .map(String.init)
                .filter { $0.count > 4 })
            let key = words.sorted().prefix(3).joined(separator: "+")
            if !key.isEmpty {
                groups[key, default: []].append(memory)
            }
        }

        return groups.values.filter { $0.count >= minOccurrences }
    }

    // MARK: - Forgetting

    /// Delete all memories matching a topic or entity name.
    func forget(matching query: String) throws -> Int {
        try dbPool.write { db in
            let count = try MemoryRecord
                .filter(Column("content").like("%\(escapeLike(query))%"))
                .deleteAll(db)
            // Also delete matching entities
            let entityCount = try GraphEntity
                .filter(Column("name").like("%\(escapeLike(query))%"))
                .deleteAll(db)
            // Clean up orphaned edges
            try db.execute(sql: """
                DELETE FROM edges WHERE fromEntityID NOT IN (SELECT id FROM entities)
                   OR toEntityID NOT IN (SELECT id FROM entities)
                """)
            // Clean up orphaned vectors
            try db.execute(sql: """
                DELETE FROM vectors WHERE sourceID NOT IN (SELECT id FROM memories)
                   AND sourceID NOT IN (SELECT id FROM entities)
                """)
            return count + entityCount
        }
    }

    /// Delete all memories from a specific time range.
    func forget(from startDate: Date, to endDate: Date) throws -> Int {
        try dbPool.write { db in
            try MemoryRecord
                .filter(Column("createdAt") >= startDate)
                .filter(Column("createdAt") <= endDate)
                .deleteAll(db)
        }
    }
}

// MARK: - Traversal Result

struct TraversalResult {
    let entity: GraphEntity
    let depth: Int
    let pathStrength: Double
}
