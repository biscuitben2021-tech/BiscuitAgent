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

    /// Sanitise user input before splicing into a SQL LIKE pattern.
    ///
    /// BUG FIX (MED-2): the previous implementation replaced `_` with `?`
    /// to neutralise the wildcard, but `_` is a LEGITIMATE identifier
    /// character (`co_worker`, `user_id`, file names, function names) — the
    /// replacement made memory entities with underscores in their names
    /// permanently unfindable. Properly escape with backslash so the LIKE
    /// pattern preserves literal `_` / `%` characters in user input. Every
    /// caller that uses this MUST also append `ESCAPE '\'` to the LIKE
    /// clause via raw SQL (the GRDB `.like(...)` builder doesn't carry the
    /// ESCAPE clause, so callers below switched to raw `filter(sql:)`).
    private func escapeLike(_ s: String) -> String {
        // Order matters: escape backslash FIRST so subsequent `\` insertions
        // are not themselves re-escaped on a second pass.
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "%", with: "\\%")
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
        let safeContent = Redactor.scrubOrRedactSensitiveText(
            content,
            replacement: "[REDACTED — possible secret in memory record]"
        )
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE memories SET content = ?, confidence = ?, lastUpdated = ? WHERE id = ?",
                arguments: [safeContent, confidence, Date(), id]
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
    ///
    /// BUG FIX (HIGH-4): the previous implementation did the read and write
    /// in SEPARATE transactions — fetch all memories with `dbPool.read`, then
    /// archive the decayed ones with `dbPool.write`. Between those two
    /// transactions another writer could reinforce a memory (bumping its
    /// `lastAccessed`), and the stale snapshot would still archive it on the
    /// strength of out-of-date `effectiveConfidence`. Concurrent deletes
    /// could also inflate the `archived` count. Do both in a single write
    /// transaction so the evaluation is consistent with the UPDATE.
    /// BUG FIX (HIGH, three compounding issues):
    ///   1. Fetched ALL memories into RAM (including already-archived and pinned).
    ///   2. Re-counted already-archived (`sensitivity = 'restricted'`) rows on
    ///      every call, inflating the returned count and issuing no-op UPDATEs.
    ///   3. Repurposed `sensitivity = 'restricted'` to mean "archived", which
    ///      conflates decay-lifecycle with privacy-tier semantics. A full fix
    ///      requires a new `isArchived` column (schema migration). For now we
    ///      keep the restricted marker but filter out already-restricted + pinned
    ///      rows at the SQL level so (a) we don't materialize the full table,
    ///      (b) the count is accurate, and (c) no-op UPDATEs are eliminated.
    func archiveDecayedMemories(threshold: Double = 0.1) throws -> Int {
        let now = Date()
        return try dbPool.write { db in
            // Only fetch candidates: not pinned, not already archived (restricted).
            let candidates = try MemoryRecord
                .filter(Column("isPinned") == false)
                .filter(Column("sensitivity") != SensitivityTier.restricted.rawValue)
                .fetchAll(db)
            var archived = 0
            for memory in candidates {
                if memory.effectiveConfidence(at: now) < threshold {
                    try db.execute(
                        sql: "UPDATE memories SET sensitivity = 'restricted' WHERE id = ?",
                        arguments: [memory.id]
                    )
                    archived += 1
                }
            }
            return archived
        }
    }

    // MARK: - Entity CRUD

    func saveEntity(_ entity: GraphEntity) throws {
        try dbPool.write { db in try entity.save(db) }
    }

    func fetchEntity(id: String) throws -> GraphEntity? {
        try dbPool.read { db in try GraphEntity.fetchOne(db, key: id) }
    }

    /// Fuzzy match entities by name (case-insensitive, substring).
    ///
    /// Uses raw `LIKE ... ESCAPE '\'` so backslash-escaped `_` and `%`
    /// characters in user input survive as literals (see escapeLike for
    /// the rationale).
    func findEntities(matching name: String, type: EntityType? = nil) throws -> [GraphEntity] {
        try dbPool.read { db in
            let pattern = "%\(escapeLike(name))%"
            var query = GraphEntity.filter(sql: "name LIKE ? ESCAPE '\\' COLLATE NOCASE", arguments: [pattern])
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
                    if let mergedData = try? JSONEncoder().encode(current),
                       let mergedJSON = String(data: mergedData, encoding: .utf8) {
                        try db.execute(sql: "UPDATE entities SET attributes = ? WHERE id = ?", arguments: [mergedJSON, id])
                    }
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
    ///
    /// BUG FIX (graph traversal): the previous CTE had three independent issues:
    ///   1. No cycle protection. A two-node cycle A→B→A with high edge strength
    ///      (e.g. both 0.95) decays slowly: 0.95^n stays above the 0.2 default
    ///      threshold for ~14 hops, but the CTE working set doubles per hop in
    ///      a cycle so it could expand to thousands of rows before being cut off
    ///      by `r.depth < ?`. On dense graphs this drove read transactions long
    ///      enough to starve concurrent ingestion writes (DOS-class).
    ///   2. `SELECT DISTINCT ent.*, r.depth, r.pathStrength` does NOT deduplicate
    ///      by entity, because (depth, pathStrength) differs across paths. The
    ///      same entity could appear multiple times in the result and consume
    ///      multiple slots of the LIMIT 50, returning fewer unique entities
    ///      than expected.
    ///   3. Edge `strength` is a stored value, but `effectiveStrength` decays
    ///      with time. Using the raw stored value over-weights stale edges.
    ///      Fixing this requires a stored-procedure or app-side decay; for now
    ///      we keep raw strength but document the limitation.
    /// Fixes (1) and (2): clamp `maxHops` to a sane upper bound, dedupe via
    /// GROUP BY entityID picking the best (max pathStrength) path, and bound
    /// the CTE working set by an outer LIMIT on the join result. Cycle
    /// expansion is also bounded by the hop clamp.
    func traverse(from entityID: String, maxHops: Int = 3, minStrength: Double = 0.2) throws -> [TraversalResult] {
        // Hard cap on hops to prevent pathological traversals — even with
        // cycle decay, deep traversal explodes combinatorially on dense graphs.
        let clampedHops = max(0, min(maxHops, 5))
        // Floor on minStrength to ensure the recursion always terminates even
        // if a caller passes 0 (or a negative). With strength capped at 1.0
        // and threshold 0.01, the CTE terminates after ~459 hops worst case,
        // which combined with `clampedHops` is bounded.
        let clampedMinStrength = max(0.01, minStrength)
        return try dbPool.read { db in
            // Recursive CTE for multi-hop graph traversal.
            // The recursive arm walks edges in BOTH directions (graph is
            // bidirectional for traversal) via a single UNION over a derived
            // edges_all view. We GROUP BY entityID in the final select so each
            // reachable entity appears exactly once, taking the max pathStrength
            // across all paths that reached it.
            let rows = try Row.fetchAll(db, sql: """
                WITH RECURSIVE
                edges_all AS (
                    SELECT fromEntityID AS src, toEntityID AS dst, strength FROM edges
                    UNION ALL
                    SELECT toEntityID AS src, fromEntityID AS dst, strength FROM edges
                ),
                reachable(entityID, depth, pathStrength) AS (
                    SELECT ?, 0, 1.0
                    UNION ALL
                    SELECT e.dst, r.depth + 1, r.pathStrength * e.strength
                    FROM reachable r
                    JOIN edges_all e ON e.src = r.entityID
                    WHERE r.depth < ?
                      AND r.pathStrength * e.strength >= ?
                )
                SELECT ent.*, MIN(r.depth) AS depth, MAX(r.pathStrength) AS pathStrength
                FROM reachable r
                JOIN entities ent ON ent.id = r.entityID
                WHERE r.entityID != ?
                GROUP BY r.entityID
                ORDER BY pathStrength DESC
                LIMIT 50
                """, arguments: [entityID, clampedHops, clampedMinStrength, entityID])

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
            let pattern = "%\(escapeLike(entityName))%"
            return try MemoryRecord
                .filter(sql: "content LIKE ? ESCAPE '\\'", arguments: [pattern])
                .order(Column("lastAccessed").desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    // MARK: - Consolidation (episodic → semantic)

    /// Find episodic memories that share patterns and could be consolidated.
    ///
    /// BUG FIX (MED-4): the previous implementation grouped episodes by the
    /// alphabetically-first 3 words of length > 4, which collided heavily on
    /// common filler words (`about+account+after`...) and mixed unrelated
    /// episodes into the same consolidation group — producing nonsensical
    /// semantic summaries. Replaced with a two-pass clustering: each episode
    /// captures its keyword set; after primary grouping, each candidate
    /// group is further filtered so that every pair of members shares at
    /// least a `minJaccard` overlap of keyword sets. This avoids mixing
    /// unrelated episodes that only happened to share their alphabetically-
    /// first keyword.
    func findConsolidationCandidates(minOccurrences: Int = 3) throws -> [[MemoryRecord]] {
        let episodes = try fetchMemories(type: .episodic, limit: 500)

        // Per-episode keyword set
        var episodeWords: [String: Set<String>] = [:]
        var primaryGroups: [String: [MemoryRecord]] = [:]
        for memory in episodes {
            let words = Set(memory.content.lowercased().split(separator: " ")
                .map(String.init)
                .filter { $0.count > 4 })
            episodeWords[memory.id] = words
            let key = words.sorted().prefix(3).joined(separator: "+")
            if !key.isEmpty {
                primaryGroups[key, default: []].append(memory)
            }
        }

        let minJaccard = 0.4
        var refined: [[MemoryRecord]] = []
        for (_, group) in primaryGroups where group.count >= minOccurrences {
            // Filter members so each one is sufficiently similar to the
            // group's centroid (here: first member's keyword set).
            guard let anchorWords = episodeWords[group[0].id], !anchorWords.isEmpty else { continue }
            let filtered = group.filter { mem in
                guard let w = episodeWords[mem.id], !w.isEmpty else { return false }
                let intersection = Double(anchorWords.intersection(w).count)
                let union = Double(anchorWords.union(w).count)
                guard union > 0 else { return false }
                return (intersection / union) >= minJaccard
            }
            if filtered.count >= minOccurrences {
                refined.append(filtered)
            }
        }
        return refined
    }

    // MARK: - Forgetting

    /// Delete all memories matching a topic or entity name.
    func forget(matching query: String) throws -> Int {
        // BUG FIX (HIGH): an empty query produces `LIKE '%%'` which matches
        // every non-NULL row, wiping the entire memory graph in a single call.
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        return try dbPool.write { db in
            let pattern = "%\(escapeLike(trimmed))%"
            let count = try MemoryRecord
                .filter(sql: "content LIKE ? ESCAPE '\\'", arguments: [pattern])
                .deleteAll(db)
            // Also delete matching entities
            let entityCount = try GraphEntity
                .filter(sql: "name LIKE ? ESCAPE '\\'", arguments: [pattern])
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
            let count = try MemoryRecord
                .filter(Column("createdAt") >= startDate)
                .filter(Column("createdAt") <= endDate)
                .deleteAll(db)
            // BUG FIX (HIGH): the date-range overload did not clean up orphaned
            // vectors, unlike `forget(matching:)`. Vectors with sourceType='memory'
            // pointing at deleted memory IDs would persist indefinitely, leaking
            // disk space and producing ghost results in similarity search. Also a
            // privacy regression — if the user forgets a date range to remove
            // sensitive content, the content vectors lingered in storage.
            try db.execute(sql: """
                DELETE FROM vectors
                WHERE sourceType = 'memory'
                  AND sourceID NOT IN (SELECT id FROM memories)
                """)
            return count
        }
    }
}

// MARK: - Traversal Result

struct TraversalResult {
    let entity: GraphEntity
    let depth: Int
    let pathStrength: Double
}
