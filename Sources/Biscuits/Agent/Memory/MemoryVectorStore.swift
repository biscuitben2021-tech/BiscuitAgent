import Foundation
import NaturalLanguage
import GRDB

// MARK: - Memory Vector Store
// Provides vector embeddings and similarity search for memories and entities.
// Hybrid approach: on-device Apple NLEmbedding for real-time, with optional
// API embeddings for higher quality background re-indexing.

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
    func storeEmbedding(sourceID: String, sourceType: String, text: String) throws {
        guard let vector = embedOnDevice(text) else { return }
        let record = VectorRecord(sourceID: sourceID, sourceType: sourceType, embedding: vector, model: "nl_embedding")
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM vectors WHERE sourceID = ? AND sourceType = ?", arguments: [sourceID, sourceType])
            try record.insert(db)
        }
        indexLock.lock()
        index[sourceID] = vector
        indexSourceTypes[sourceID] = sourceType
        indexLock.unlock()
    }

    /// Store a pre-computed embedding (e.g., from an API).
    func storeEmbedding(record: VectorRecord) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM vectors WHERE sourceID = ? AND sourceType = ?",
                          arguments: [record.sourceID, record.sourceType])
            try record.insert(db)
        }
        indexLock.lock()
        index[record.sourceID] = record.floatArray
        indexSourceTypes[record.sourceID] = record.sourceType
        indexLock.unlock()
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

        return results.prefix(topK).map { result in
            VectorSearchResult(
                sourceID: result.id,
                sourceType: indexSourceTypes[result.id] ?? "unknown",
                similarity: Double(result.similarity)
            )
        }
    }

    // MARK: - Index Management

    /// Rebuild the in-memory index from the database. Called on launch.
    func rebuildIndex() {
        do {
            let records = try dbPool.read { db in
                try VectorRecord.fetchAll(db)
            }
            indexLock.lock()
            index.removeAll(keepingCapacity: true)
            indexSourceTypes.removeAll(keepingCapacity: true)
            for record in records {
                index[record.sourceID] = record.floatArray
                indexSourceTypes[record.sourceID] = record.sourceType
            }
            indexLock.unlock()
            BiscuitsLog.storage.info("Vector index rebuilt with \(records.count) entries")
        } catch {
            BiscuitsLog.storage.error("Failed to rebuild vector index: \(error.localizedDescription)")
        }
    }

    /// Remove embeddings for a source.
    func removeEmbedding(sourceID: String) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM vectors WHERE sourceID = ?", arguments: [sourceID])
        }
        indexLock.lock()
        index.removeValue(forKey: sourceID)
        indexSourceTypes.removeValue(forKey: sourceID)
        indexLock.unlock()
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
        return dotProduct / denominator
    }
}

// MARK: - Search Result

struct VectorSearchResult: Equatable {
    let sourceID: String
    let sourceType: String
    let similarity: Double
}
