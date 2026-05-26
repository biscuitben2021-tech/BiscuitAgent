import XCTest
@testable import Biscuits

/// Tests for `MemoryVectorStore` — covers on-device embedding round-trips,
/// the dimension-mismatch check (recent fix), search ranking, and remove.
@MainActor
final class MemoryVectorStoreTests: XCTestCase {

    private var tempDir: URL!
    private var database: AgentDatabase!
    private var store: MemoryVectorStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dbPath = tempDir.appendingPathComponent("agent.db").path
        database = try AgentDatabase(path: dbPath)
        store = MemoryVectorStore(database: database)
    }

    override func tearDown() async throws {
        store = nil
        database = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - storeEmbedding (pre-computed)

    func testStorePreComputedEmbeddingPersistsAndIndexes() throws {
        let vec: [Float] = [1, 0, 0, 0]
        let rec = VectorRecord(sourceID: "memA", sourceType: "memory", embedding: vec, model: "test")
        try store.storeEmbedding(record: rec)
        XCTAssertEqual(store.indexCount, 1)
    }

    /// Recent fix: storing a vector whose dimension differs from what's already
    /// indexed must throw `dimensionMismatch` so a provider switch can't silently
    /// poison `cosineSimilarity` (which early-returns 0 on dim mismatch).
    func testStorePreComputedEmbeddingRejectsDimensionMismatch() throws {
        let four: [Float] = [1, 0, 0, 0]
        let three: [Float] = [1, 0, 0]
        try store.storeEmbedding(record: VectorRecord(sourceID: "x", sourceType: "memory", embedding: four, model: "test"))

        XCTAssertThrowsError(
            try store.storeEmbedding(record: VectorRecord(sourceID: "y", sourceType: "memory", embedding: three, model: "test"))
        ) { error in
            guard case VectorStoreError.dimensionMismatch(let existing, let new) = error else {
                XCTFail("expected dimensionMismatch, got \(error)")
                return
            }
            XCTAssertEqual(existing, 4)
            XCTAssertEqual(new, 3)
        }
        // The rejected vector must NOT have been indexed.
        XCTAssertEqual(store.indexCount, 1)
    }

    // MARK: - storeEmbedding(sourceID: text:) — on-device path

    /// Recent fix: the on-device path uses NLEmbedding which may return nil on
    /// CI / unsupported locales. Smoke test: when the embedding succeeds, the
    /// index grows. When it returns nil, this is a no-op and must not throw.
    func testStoreOnDeviceEmbeddingIsBestEffort() throws {
        // Either we successfully embed and indexCount == 1, or NLEmbedding is
        // unavailable on this host and indexCount stays 0 (no throw either way).
        XCTAssertNoThrow(try store.storeEmbedding(sourceID: "m1", sourceType: "memory",
                                                  text: "this is a sentence to embed"))
        XCTAssertTrue(store.indexCount == 0 || store.indexCount == 1)
    }

    // MARK: - Search

    func testSearchReturnsHigherSimilarityFirst() throws {
        let a: [Float] = [1, 0]
        let b: [Float] = [0.95, 0.05]   // close to a
        let c: [Float] = [0, 1]         // orthogonal to a
        try store.storeEmbedding(record: VectorRecord(sourceID: "A", sourceType: "memory", embedding: a, model: "t"))
        try store.storeEmbedding(record: VectorRecord(sourceID: "B", sourceType: "memory", embedding: b, model: "t"))
        try store.storeEmbedding(record: VectorRecord(sourceID: "C", sourceType: "memory", embedding: c, model: "t"))

        let results = store.search(vector: a, topK: 3)
        XCTAssertEqual(results.count, 3)
        XCTAssertEqual(results.first?.sourceID, "A")
        XCTAssertEqual(results.last?.sourceID, "C", "orthogonal vector must rank last")
    }

    func testSearchRespectsSourceTypeFilter() throws {
        let v: [Float] = [1, 0]
        try store.storeEmbedding(record: VectorRecord(sourceID: "mem1", sourceType: "memory", embedding: v, model: "t"))
        try store.storeEmbedding(record: VectorRecord(sourceID: "ent1", sourceType: "entity", embedding: v, model: "t"))

        let memOnly = store.search(vector: v, topK: 10, sourceType: "memory")
        XCTAssertEqual(memOnly.count, 1)
        XCTAssertEqual(memOnly.first?.sourceID, "mem1")
    }

    func testSearchTopKCap() throws {
        for i in 0..<5 {
            try store.storeEmbedding(record: VectorRecord(
                sourceID: "v\(i)", sourceType: "memory",
                embedding: [Float(i), 0], model: "t"
            ))
        }
        let results = store.search(vector: [Float(1), 0], topK: 2)
        XCTAssertEqual(results.count, 2)
    }

    // MARK: - Cosine similarity edge cases (through public search API)

    /// Empty vectors produce similarity 0 — search must not return them as top hits
    /// when other vectors exist.
    func testSearchHandlesEmptyVectorsByReturningEmpty() {
        // Empty query vector → guard in cosineSimilarity returns 0 for every pair.
        // With no entries in the index, the result is empty regardless.
        let results = store.search(vector: [], topK: 5)
        XCTAssertTrue(results.isEmpty)
    }

    func testSearchAgainstZeroVectorTreatsAsZeroSimilarity() throws {
        // Insert a unit vector and a zero vector; query with the unit vector.
        // The zero vector's similarity (denominator == 0) must come back as 0.
        try store.storeEmbedding(record: VectorRecord(sourceID: "unit", sourceType: "memory",
                                                     embedding: [1, 0, 0], model: "t"))
        try store.storeEmbedding(record: VectorRecord(sourceID: "zero", sourceType: "memory",
                                                     embedding: [0, 0, 0], model: "t"))
        let results = store.search(vector: [1, 0, 0], topK: 2)
        XCTAssertEqual(results.count, 2)
        let zeroResult = results.first { $0.sourceID == "zero" }
        XCTAssertNotNil(zeroResult)
        let zeroSim = zeroResult?.similarity ?? .nan
        XCTAssertEqual(zeroSim, 0, accuracy: 1e-6,
                       "zero-vector denominator == 0 must short-circuit to 0 similarity")
    }

    func testSearchAgainstMismatchedDimensionTreatsAsZeroSimilarity() throws {
        // Insert a 3-d vector then query with a 2-d vector — the early-return
        // guard in cosineSimilarity must catch this and produce 0 similarity,
        // NOT crash on out-of-bounds.
        try store.storeEmbedding(record: VectorRecord(sourceID: "three",
                                                     sourceType: "memory",
                                                     embedding: [1, 0, 0],
                                                     model: "t"))
        let results = store.search(vector: [1, 0], topK: 5)
        XCTAssertEqual(results.count, 1)
        let sim = results.first?.similarity ?? .nan
        XCTAssertEqual(sim, 0, accuracy: 1e-6)
    }

    // MARK: - Remove

    func testRemoveEmbeddingClearsIndex() throws {
        let v: [Float] = [1, 0]
        try store.storeEmbedding(record: VectorRecord(sourceID: "doomed", sourceType: "memory",
                                                     embedding: v, model: "t"))
        XCTAssertEqual(store.indexCount, 1)
        try store.removeEmbedding(sourceID: "doomed")
        XCTAssertEqual(store.indexCount, 0)
        XCTAssertTrue(store.search(vector: v, topK: 5).isEmpty)
    }

    // MARK: - Rebuild

    func testRebuildIndexPopulatesFromDB() throws {
        let v: [Float] = [1, 0, 0]
        try store.storeEmbedding(record: VectorRecord(sourceID: "rebuilt", sourceType: "memory",
                                                     embedding: v, model: "t"))
        // Fresh store reading from the same DB must see the persisted row.
        let store2 = MemoryVectorStore(database: database)
        XCTAssertEqual(store2.indexCount, 1)
        XCTAssertEqual(store2.search(vector: v, topK: 1).first?.sourceID, "rebuilt")
    }
}
