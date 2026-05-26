import XCTest
import GRDB
@testable import Biscuits

/// Tests for `SubgraphMemoryStore` — covers the idempotent column-addition
/// migration, the scoped persistence round-trip, and the global/scoped
/// handle isolation (a scoped handle must not see global rows and vice
/// versa).
@MainActor
final class SubgraphMemoryStoreTests: XCTestCase {

    private var tempDir: URL!
    private var database: AgentDatabase!
    private var store: SubgraphMemoryStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dbPath = tempDir.appendingPathComponent("agent.db").path
        database = try AgentDatabase(path: dbPath)
        store = try await SubgraphMemoryStore(database: database)
    }

    override func tearDown() async throws {
        store = nil
        database = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Idempotent column-addition migration

    /// `ensureSchema` must add `subgraph_id` to both `entities` and `edges`
    /// without error, and re-instantiating the store must not duplicate
    /// the column (the PRAGMA-based "if not exists" guard).
    func testEnsureSchemaIsIdempotentAcrossInstances() async throws {
        // First instance already created in setUp. Verify column exists.
        try await database.dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: "PRAGMA table_info(entities)")
            let names = rows.compactMap { ($0["name"] as String?) }
            XCTAssertTrue(names.contains("subgraph_id"),
                          "entities table must gain subgraph_id column")
        }
        try await database.dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: "PRAGMA table_info(edges)")
            let names = rows.compactMap { ($0["name"] as String?) }
            XCTAssertTrue(names.contains("subgraph_id"),
                          "edges table must gain subgraph_id column")
        }

        // Second instance — must not crash or double-add the column.
        let second = try await SubgraphMemoryStore(database: database)
        let secondHandle = await second.globalHandle()
        XCTAssertNil(secondHandle.subgraphID)
    }

    // MARK: - Persistence round-trip

    /// Store an entity through a scoped handle and confirm it lands in the
    /// underlying `entities` table with the right `subgraph_id`.
    func testStoreNodePersistsScopedSubgraphID() async throws {
        let handle = await store.handle(for: "inv-42")
        try await handle.storeNode(
            entityID: "ent-1",
            type: "person",
            name: "Alice",
            attributes: nil,
            confidence: 0.9,
            source: "test"
        )

        try await database.dbPool.read { db in
            let row = try Row.fetchOne(
                db,
                sql: "SELECT id, name, subgraph_id FROM entities WHERE id = ?",
                arguments: ["ent-1"]
            )
            XCTAssertNotNil(row)
            XCTAssertEqual(row?["name"] as String?, "Alice")
            XCTAssertEqual(row?["subgraph_id"] as String?, "inv-42")
        }
    }

    /// A global handle (subgraphID == nil) must write rows with
    /// `subgraph_id IS NULL`, not the literal string "nil".
    func testGlobalHandleWritesNullSubgraphID() async throws {
        let handle = await store.globalHandle()
        try await handle.storeNode(
            entityID: "ent-global",
            type: "person",
            name: "Bob",
            confidence: 1.0,
            source: "test"
        )

        try await database.dbPool.read { db in
            let row = try Row.fetchOne(
                db,
                sql: "SELECT subgraph_id FROM entities WHERE id = ?",
                arguments: ["ent-global"]
            )
            XCTAssertNotNil(row)
            // Reading a NULL column as Optional<String> returns nil.
            let sid: String? = row?["subgraph_id"]
            XCTAssertNil(sid, "global-handle inserts must leave subgraph_id NULL")
        }
    }

    // MARK: - Scoped vs global isolation in queryRelated

    func testQueryRelatedScopesEdgesToOwnSubgraph() async throws {
        let scopedA = await store.handle(for: "subA")
        let scopedB = await store.handle(for: "subB")
        let globalH = await store.globalHandle()

        // Persist nodes (target ids only need to exist as strings — the
        // store's queryRelated doesn't FK-validate the targets, it filters
        // on subgraph_id).
        try await scopedA.storeNode(entityID: "a-from", type: "x", name: "A",
                                    confidence: 1, source: "t")
        try await scopedA.storeNode(entityID: "a-to-1", type: "x", name: "A1",
                                    confidence: 1, source: "t")
        try await scopedB.storeNode(entityID: "a-from", type: "x", name: "A",
                                    confidence: 1, source: "t")  // INSERT OR REPLACE overwrites
        // Restore subA's owning row.
        try await scopedA.storeNode(entityID: "a-from", type: "x", name: "A",
                                    confidence: 1, source: "t")
        try await scopedA.storeNode(entityID: "a-to-1", type: "x", name: "A1",
                                    confidence: 1, source: "t")

        // Edges:
        //   scopedA: a-from -> a-to-1
        //   scopedB: a-from -> b-to-1
        //   global:  a-from -> g-to-1
        try await scopedA.storeEdge(edgeID: "e-a", fromEntityID: "a-from",
                                    toEntityID: "a-to-1", type: "knows", strength: 1)
        try await scopedB.storeEdge(edgeID: "e-b", fromEntityID: "a-from",
                                    toEntityID: "b-to-1", type: "knows", strength: 1)
        try await globalH.storeEdge(edgeID: "e-g", fromEntityID: "a-from",
                                    toEntityID: "g-to-1", type: "knows", strength: 1)

        // Scoped query for subA must ONLY see a-to-1.
        let subARelated = try await scopedA.queryRelated(entityID: "a-from")
        XCTAssertEqual(Set(subARelated), Set(["a-to-1"]),
                       "scoped handle must see only its own subgraph's edges")

        // Scoped query for subB must ONLY see b-to-1.
        let subBRelated = try await scopedB.queryRelated(entityID: "a-from")
        XCTAssertEqual(Set(subBRelated), Set(["b-to-1"]))

        // Global handle must ONLY see g-to-1 (rows where subgraph_id IS NULL).
        let globalRelated = try await globalH.queryRelated(entityID: "a-from")
        XCTAssertEqual(Set(globalRelated), Set(["g-to-1"]),
                       "global handle must filter subgraph_id IS NULL")
    }

    // MARK: - queryRelated respects the limit

    func testQueryRelatedRespectsLimit() async throws {
        let scoped = await store.handle(for: "sub-limit")
        for i in 0..<5 {
            try await scoped.storeNode(entityID: "to-\(i)", type: "x", name: "n\(i)",
                                       confidence: 1, source: "t")
            try await scoped.storeEdge(
                edgeID: "e-\(i)",
                fromEntityID: "root",
                toEntityID: "to-\(i)",
                type: "knows",
                strength: 1.0
            )
        }
        let two = try await scoped.queryRelated(entityID: "root", limit: 2)
        XCTAssertEqual(two.count, 2, "queryRelated must apply the SQL LIMIT")
    }

    // MARK: - Embedding search namespacing

    /// `embeddingSimilaritySearch` is gated on a non-nil `vectorStore`; when
    /// the store is initialised without one, the method must return an
    /// empty array rather than crashing.
    func testEmbeddingSimilaritySearchReturnsEmptyWithoutVectorStore() async {
        let handle = await store.handle(for: "no-vectors")
        let results = await handle.embeddingSimilaritySearch(query: "anything", topK: 5)
        XCTAssertTrue(results.isEmpty,
                      "must safely no-op when no vector store is wired")
    }
}
