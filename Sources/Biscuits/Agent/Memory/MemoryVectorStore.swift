import Foundation
import NaturalLanguage
import GRDB

// MARK: - Memory Vector Store
// Provides vector embeddings and similarity search for memories and entities.
// Hybrid approach: on-device Apple NLEmbedding for real-time, with optional
// API embeddings for higher quality background re-indexing.

enum VectorStoreError: Error {
    case dimensionMismatch(existing: Int, new: Int)
}

final class MemoryVectorStore {
    private let dbPool: DatabasePool
    private let onDeviceEmbedding: NLEmbedding?

    /// In-memory index for fast nearest-neighbor search. Rebuilt on launch.
    /// Protected by indexLock for thread safety.
    private var index: [String: [Float]] = [:]  // sourceID -> embedding
    private var indexSourceTypes: [String: String] = [:]  // sourceID -> sourceType
    private let indexLock = NSLock()

    init(database: AgentDatabase) {
        self.dbPool = database.dbPool
        self.onDeviceEmbedding = NLEmbedding.sentenceEmbedding(for: .english)
        if self.onDeviceEmbedding == nil {
            // Loud, one-line warning so the user knows their memory retrieval is silently
            // doing nothing. Without this it looks like memory storage works but searches
            // never return anything — and the agent still pays for the empty retrieval block.
            BiscuitsLog.memory.error("NLEmbedding.sentenceEmbedding(for: .english) returned nil — vector storage and similarity search will be no-ops. Memory retrieval will return empty results until embeddings are available.")
        }
        rebuildIndex()
    }

    // MARK: - Embedding Generation

    /// Generate an embedding using on-device NLEmbedding (fast, free, offline).
    func embedOnDevice(_ text: String) -> [Float]? {
        guard let embedding = onDeviceEmbedding else { return nil }
        guard let vector = embedding.vector(for: text) else { return nil }
        return vector.map(Float.init)
    }

    /// Store an embedding for a memory or entity.
    ///
    /// Holds `indexLock` across the DB write and the in-memory index update so
    /// a concurrent `removeEmbedding` cannot interleave and leave the two
    /// views of the store disagreeing (DB empty, index populated — or vice
    /// versa). Under the Self-Learning Loop's background post-turn writes,
    /// multiple writers can hit the same sourceID routinely.
    func storeEmbedding(sourceID: String, sourceType: String, text: String) throws {
        guard let vector = embedOnDevice(text) else { return }
        // BUG FIX: validate the on-device embedding dimension against what's
        // already indexed. NLEmbedding dimension is fixed per language but
        // can change across OS upgrades or if the system swaps to a different
        // language model — without this guard, mixed-dim vectors would slip
        // into the index, and `cosineSimilarity` would early-return 0 for
        // every cross-dim pair, silently returning empty retrievals.
        indexLock.lock()
        defer { indexLock.unlock() }
        if let existing = index.values.first, existing.count != vector.count {
            throw VectorStoreError.dimensionMismatch(existing: existing.count, new: vector.count)
        }
        let record = VectorRecord(sourceID: sourceID, sourceType: sourceType, embedding: vector, model: "nl_embedding")
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM vectors WHERE sourceID = ? AND sourceType = ?", arguments: [sourceID, sourceType])
            try record.insert(db)
        }
        index[sourceID] = vector
        indexSourceTypes[sourceID] = sourceType
    }

    /// Store a pre-computed embedding (e.g., from an API).
    ///
    /// Validates the embedding dimension against what's already indexed — if
    /// the user switches embedding providers mid-session, `cosineSimilarity`
    /// would otherwise early-return 0 for every cross-dimensional comparison
    /// and retrieval would silently return junk with no log trail.
    func storeEmbedding(record: VectorRecord) throws {
        indexLock.lock()
        defer { indexLock.unlock() }
        if let existing = index.values.first, existing.count != record.floatArray.count {
            throw VectorStoreError.dimensionMismatch(existing: existing.count, new: record.floatArray.count)
        }
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM vectors WHERE sourceID = ? AND sourceType = ?",
                          arguments: [record.sourceID, record.sourceType])
            try record.insert(db)
        }
        index[record.sourceID] = record.floatArray
        indexSourceTypes[record.sourceID] = record.sourceType
    }

    // MARK: - Similarity Search

    /// Find the K most similar items to the query text.
    func search(query: String, topK: Int = 10, sourceType: String? = nil) -> [VectorSearchResult] {
        guard let queryVector = embedOnDevice(query) else { return [] }
        return search(vector: queryVector, topK: topK, sourceType: sourceType)
    }

    /// Find the K most similar items to a query vector.
    func search(vector queryVector: [Float], topK: Int = 10, sourceType: String? = nil) -> [VectorSearchResult] {
        var results: [(id: String, similarity: Float)] = []

        indexLock.lock()
        let snapshot = index
        let typeSnapshot = indexSourceTypes
        indexLock.unlock()

        for (sourceID, embedding) in snapshot {
            if let type = sourceType, typeSnapshot[sourceID] != type { continue }
            let sim = cosineSimilarity(queryVector, embedding)
            results.append((sourceID, sim))
        }

        results.sort { $0.similarity > $1.similarity }

        // BUG FIX: Use `typeSnapshot` (captured under the lock) instead of
        // touching `indexSourceTypes` here without synchronization — the dict
        // can be mutated concurrently by storeEmbedding / removeEmbedding.
        return results.prefix(topK).map { result in
            VectorSearchResult(
                sourceID: result.id,
                sourceType: typeSnapshot[result.id] ?? "unknown",
                similarity: Double(result.similarity)
            )
        }
    }

    // MARK: - Index Management

    /// Rebuild the in-memory index from the database. Called on launch.
    ///
    /// BUG FIX (audit 15, HIGH): acquire `indexLock` BEFORE the DB read so a
    /// concurrent `storeEmbedding` (which acquires the lock and writes both
    /// DB and in-memory index atomically per fixes #71/#86) cannot land a
    /// write between our DB read and our in-memory rebuild. The previous
    /// ordering opened a lost-update window: storeEmbedding commits row X
    /// to DB, rebuildIndex reads DB (sees X, good), storeEmbedding updates
    /// in-memory index (sees X, good), rebuildIndex acquires lock and WIPES
    /// X from the in-memory dict, then repopulates from its pre-store snapshot
    /// which also has X — so the net result is correct ONLY because the DB
    /// snapshot happened to be taken after the store. If storeEmbedding's DB
    /// write lands AFTER our read but before our in-memory rebuild completes,
    /// the freshly-written row is silently dropped from the in-memory index
    /// until the next rebuild or store. Lock-first eliminates the window.
    func rebuildIndex() {
        do {
            indexLock.lock()
            defer { indexLock.unlock() }
            let records = try dbPool.read { db in
                try VectorRecord.fetchAll(db)
            }
            index.removeAll(keepingCapacity: true)
            indexSourceTypes.removeAll(keepingCapacity: true)
            for record in records {
                index[record.sourceID] = record.floatArray
                indexSourceTypes[record.sourceID] = record.sourceType
            }
            BiscuitsLog.storage.info("Vector index rebuilt with \(records.count) entries")
        } catch {
            BiscuitsLog.storage.error("Failed to rebuild vector index: \(error.localizedDescription)")
        }
    }

    /// Remove embeddings for a source.
    ///
    /// Holds `indexLock` across the DB write AND the in-memory index update —
    /// matches the ordering in `storeEmbedding` so a concurrent store+remove
    /// cannot interleave and leave DB/index disagreeing. Audit #71 already
    /// fixed this on the store side; the remove side had inverted ordering
    /// (DB-first, lock-after) which re-introduced the exact race.
    func removeEmbedding(sourceID: String) throws {
        indexLock.lock()
        defer { indexLock.unlock() }
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM vectors WHERE sourceID = ?", arguments: [sourceID])
        }
        index.removeValue(forKey: sourceID)
        indexSourceTypes.removeValue(forKey: sourceID)
    }

    /// Current index size.
    var indexCount: Int {
        indexLock.lock()
        defer { indexLock.unlock() }
        return index.count
    }

    // MARK: - Cosine Similarity

    private func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }

        var dotProduct: Float = 0
        var normA: Float = 0
        var normB: Float = 0

        for i in 0..<a.count {
            dotProduct += a[i] * b[i]
            normA += a[i] * a[i]
            normB += b[i] * b[i]
        }

        let denominator = sqrt(normA) * sqrt(normB)
        guard denominator > 0 else { return 0 }
        let sim = dotProduct / denominator
        // BUG FIX (HIGH-5): if any embedding contained NaN (NLEmbedding has
        // produced NaN for degenerate inputs in production) or overflowed to
        // infinity on long vectors, the result propagates and breaks the
        // strict-weak-ordering invariant the `results.sort` predicate
        // requires — Float NaN comparisons all return false, so sorted order
        // becomes undefined. Coerce non-finite values to 0 so the sort sees
        // only well-ordered floats.
        guard sim.isFinite else { return 0 }
        return sim
    }
}

// MARK: - Search Result

struct VectorSearchResult: Equatable {
    let sourceID: String
    let sourceType: String
    let similarity: Double
}
