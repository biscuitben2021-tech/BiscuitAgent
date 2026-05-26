import XCTest
@testable import Biscuits

/// Tests for `MemoryGraphStore` — covers CRUD, traverse cycle protection,
/// hop / minStrength clamping, and per-entity dedup with MIN(depth) / MAX(pathStrength).
@MainActor
final class MemoryGraphStoreTests: XCTestCase {

    private var tempDir: URL!
    private var database: AgentDatabase!
    private var graph: MemoryGraphStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dbPath = tempDir.appendingPathComponent("agent.db").path
        database = try AgentDatabase(path: dbPath)
        graph = MemoryGraphStore(database: database)
    }

    override func tearDown() async throws {
        graph = nil
        database = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Memory CRUD

    func testSaveAndFetchMemoryRoundTrip() throws {
        let memory = MemoryRecord(
            type: .semantic,
            content: "User prefers spaces over tabs",
            confidence: 0.9,
            source: .explicitStatement
        )
        try graph.saveMemory(memory)
        let fetched = try graph.fetchMemory(id: memory.id)
        XCTAssertNotNil(fetched)
        XCTAssertEqual(fetched?.content, memory.content)
        XCTAssertEqual(fetched?.type, .semantic)
    }

    func testFetchMemoriesByType() throws {
        try graph.saveMemory(MemoryRecord(type: .semantic, content: "fact", confidence: 0.8, source: .explicitStatement))
        try graph.saveMemory(MemoryRecord(type: .episodic, content: "event", confidence: 0.7, source: .strongImplication))
        try graph.saveMemory(MemoryRecord(type: .episodic, content: "event 2", confidence: 0.7, source: .strongImplication))
        let semantic = try graph.fetchMemories(type: .semantic)
        let episodic = try graph.fetchMemories(type: .episodic)
        XCTAssertEqual(semantic.count, 1)
        XCTAssertEqual(episodic.count, 2)
    }

    func testReinforceMemoryBumpsAccessCount() throws {
        let memory = MemoryRecord(type: .semantic, content: "x", confidence: 0.8, source: .explicitStatement)
        try graph.saveMemory(memory)
        try graph.reinforceMemory(id: memory.id)
        try graph.reinforceMemory(id: memory.id)
        let fetched = try graph.fetchMemory(id: memory.id)
        XCTAssertEqual(fetched?.accessCount, 2)
    }

    func testDeleteMemoryRemovesRecord() throws {
        let memory = MemoryRecord(type: .semantic, content: "delete me", confidence: 0.8, source: .explicitStatement)
        try graph.saveMemory(memory)
        try graph.deleteMemory(id: memory.id)
        XCTAssertNil(try graph.fetchMemory(id: memory.id))
    }

    func testPinMemoryFreezesItForDecay() throws {
        var memory = MemoryRecord(type: .episodic, content: "pinned", confidence: 0.9, source: .explicitStatement)
        memory.lastAccessed = Date().addingTimeInterval(-86400 * 365)  // a year ago
        try graph.saveMemory(memory)
        try graph.pinMemory(id: memory.id, pinned: true)
        let fetched = try graph.fetchMemory(id: memory.id)!
        XCTAssertTrue(fetched.isPinned)
        // Pinned memories ignore decay entirely.
        XCTAssertEqual(fetched.effectiveConfidence(at: Date()), fetched.confidence, accuracy: 1e-9)
    }

    // MARK: - Entity CRUD

    func testSaveAndFetchEntityRoundTrip() throws {
        let entity = GraphEntity(type: .person, name: "Alice", confidence: 0.9, source: .explicitStatement,
                                 attributes: ["role": "engineer"])
        try graph.saveEntity(entity)
        let fetched = try graph.fetchEntity(id: entity.id)
        XCTAssertEqual(fetched?.name, "Alice")
        XCTAssertEqual(fetched?.decodedAttributes["role"], "engineer")
    }

    func testFindEntitiesMatchingIsCaseInsensitiveSubstring() throws {
        let alice = GraphEntity(type: .person, name: "Alice Smith", confidence: 0.9, source: .explicitStatement)
        let bob = GraphEntity(type: .person, name: "Bob", confidence: 0.9, source: .explicitStatement)
        try graph.saveEntity(alice)
        try graph.saveEntity(bob)

        let lower = try graph.findEntities(matching: "alice")
        XCTAssertTrue(lower.contains { $0.id == alice.id })
        XCTAssertFalse(lower.contains { $0.id == bob.id })
    }

    func testReinforceEntityMergesAttributes() throws {
        let entity = GraphEntity(type: .person, name: "Carol", confidence: 0.8, source: .explicitStatement,
                                 attributes: ["role": "designer"])
        try graph.saveEntity(entity)
        try graph.reinforceEntity(id: entity.id, mergeAttributes: ["city": "NYC"])
        let fetched = try graph.fetchEntity(id: entity.id)!
        XCTAssertEqual(fetched.decodedAttributes["role"], "designer")
        XCTAssertEqual(fetched.decodedAttributes["city"], "NYC")
    }

    func testDeleteEntityAlsoRemovesEdges() throws {
        let a = GraphEntity(type: .person, name: "A", confidence: 0.9, source: .explicitStatement)
        let b = GraphEntity(type: .person, name: "B", confidence: 0.9, source: .explicitStatement)
        try graph.saveEntity(a)
        try graph.saveEntity(b)
        try graph.ensureEdge(from: a.id, to: b.id, type: .knows, strength: 0.9)

        try graph.deleteEntity(id: a.id)
        XCTAssertNil(try graph.fetchEntity(id: a.id))
        XCTAssertEqual(try graph.findEdges(from: a.id).count, 0)
        XCTAssertEqual(try graph.findEdges(to: a.id).count, 0)
    }

    // MARK: - Edge CRUD

    func testEnsureEdgeReinforcesExistingEdge() throws {
        let a = GraphEntity(type: .person, name: "A", confidence: 0.9, source: .explicitStatement)
        let b = GraphEntity(type: .person, name: "B", confidence: 0.9, source: .explicitStatement)
        try graph.saveEntity(a)
        try graph.saveEntity(b)

        try graph.ensureEdge(from: a.id, to: b.id, type: .knows, strength: 0.5)
        try graph.ensureEdge(from: a.id, to: b.id, type: .knows, strength: 0.5)

        let edges = try graph.findEdges(from: a.id)
        XCTAssertEqual(edges.count, 1, "ensureEdge must not duplicate")
        XCTAssertGreaterThan(edges.first!.strength, 0.5,
                             "second ensureEdge must reinforce the existing edge")
    }

    func testReinforceEdgeCapsStrengthAtOne() throws {
        let a = GraphEntity(type: .person, name: "A", confidence: 0.9, source: .explicitStatement)
        let b = GraphEntity(type: .person, name: "B", confidence: 0.9, source: .explicitStatement)
        try graph.saveEntity(a); try graph.saveEntity(b)
        try graph.ensureEdge(from: a.id, to: b.id, type: .knows, strength: 0.98)
        let edge = try graph.findEdges(from: a.id).first!
        try graph.reinforceEdge(id: edge.id)
        try graph.reinforceEdge(id: edge.id)
        let after = try graph.findEdges(from: a.id).first!
        XCTAssertLessThanOrEqual(after.strength, 1.0)
    }

    // MARK: - Traversal — the load-bearing recent fixes

    /// Recent fix: a 2-node A↔B cycle with high edge strength used to expand
    /// the CTE working set exponentially. Traversal must terminate quickly and
    /// must not return the start entity itself.
    func testTraverseHandlesTwoNodeCycleWithoutBlowingUp() throws {
        let a = GraphEntity(type: .person, name: "A", confidence: 0.9, source: .explicitStatement)
        let b = GraphEntity(type: .person, name: "B", confidence: 0.9, source: .explicitStatement)
        try graph.saveEntity(a); try graph.saveEntity(b)
        // High-strength cycle that decays slowly. With 5 max hops the path
        // strength is still well above 0.01 so this exercises the hop clamp,
        // not the strength floor.
        try graph.ensureEdge(from: a.id, to: b.id, type: .knows, strength: 0.95)
        try graph.ensureEdge(from: b.id, to: a.id, type: .knows, strength: 0.95)

        let started = Date()
        let result = try graph.traverse(from: a.id, maxHops: 5, minStrength: 0.01)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0,
                          "traverse must terminate fast on a 2-node cycle (cycle protection)")

        // Start entity must NOT appear in results.
        XCTAssertFalse(result.contains { $0.entity.id == a.id })
        // Exactly one unique reachable entity (B), thanks to dedup.
        XCTAssertEqual(result.count, 1, "per-entity dedup must collapse cycle revisits")
        XCTAssertEqual(result.first?.entity.id, b.id)
    }

    /// Recent fix: per-entity dedup uses MIN(depth) and MAX(pathStrength).
    func testTraverseDedupsByEntityWithMinDepthAndMaxPathStrength() throws {
        // Diamond: A → B, A → C, B → D, C → D. D is reachable by two paths.
        let a = GraphEntity(type: .person, name: "A", confidence: 0.9, source: .explicitStatement)
        let b = GraphEntity(type: .person, name: "B", confidence: 0.9, source: .explicitStatement)
        let c = GraphEntity(type: .person, name: "C", confidence: 0.9, source: .explicitStatement)
        let d = GraphEntity(type: .person, name: "D", confidence: 0.9, source: .explicitStatement)
        for ent in [a, b, c, d] { try graph.saveEntity(ent) }
        try graph.ensureEdge(from: a.id, to: b.id, type: .knows, strength: 0.9)
        try graph.ensureEdge(from: a.id, to: c.id, type: .knows, strength: 0.9)
        try graph.ensureEdge(from: b.id, to: d.id, type: .knows, strength: 0.4)
        try graph.ensureEdge(from: c.id, to: d.id, type: .knows, strength: 0.9)

        let results = try graph.traverse(from: a.id, maxHops: 4, minStrength: 0.01)
        let dResults = results.filter { $0.entity.id == d.id }
        XCTAssertEqual(dResults.count, 1, "D must appear exactly once via dedup")
        // MAX(pathStrength): the A→C→D path is stronger than A→B→D,
        // so the chosen pathStrength must be the stronger one.
        let dRow = dResults.first!
        XCTAssertGreaterThan(dRow.pathStrength, 0.7,
                             "dedup must pick MAX pathStrength (A→C→D ≈ 0.81), not MIN")
    }

    /// Recent fix: maxHops clamped into [0, 5].
    func testTraverseClampsMaxHopsAtFive() throws {
        // Build a chain longer than the clamp: A → B → C → D → E → F → G (6 hops).
        var prev: GraphEntity?
        var entities: [GraphEntity] = []
        for name in ["A", "B", "C", "D", "E", "F", "G"] {
            let e = GraphEntity(type: .person, name: name, confidence: 0.9, source: .explicitStatement)
            try graph.saveEntity(e)
            entities.append(e)
            if let p = prev {
                try graph.ensureEdge(from: p.id, to: e.id, type: .knows, strength: 0.9)
            }
            prev = e
        }

        // Even with maxHops=999 the clamp must cap at 5 hops, so G (6 hops away) is unreachable.
        let result = try graph.traverse(from: entities[0].id, maxHops: 999, minStrength: 0.01)
        let names = Set(result.map(\.entity.name))
        XCTAssertTrue(names.contains("F"), "F is 5 hops away and must be reachable at the clamp")
        XCTAssertFalse(names.contains("G"), "G is 6 hops away; clamp must exclude it")
    }

    /// Recent fix: negative or zero `maxHops` clamps to 0, so traversal returns nothing.
    func testTraverseClampsNegativeMaxHopsToZero() throws {
        let a = GraphEntity(type: .person, name: "A", confidence: 0.9, source: .explicitStatement)
        let b = GraphEntity(type: .person, name: "B", confidence: 0.9, source: .explicitStatement)
        try graph.saveEntity(a); try graph.saveEntity(b)
        try graph.ensureEdge(from: a.id, to: b.id, type: .knows, strength: 0.9)

        let neg = try graph.traverse(from: a.id, maxHops: -5, minStrength: 0.2)
        XCTAssertTrue(neg.isEmpty, "maxHops < 0 must clamp to 0, no reachable entities")
    }

    /// Recent fix: minStrength <= 0 floors to 0.01 so the recursion always terminates.
    func testTraverseFloorsMinStrengthAtPointZeroOne() throws {
        let a = GraphEntity(type: .person, name: "A", confidence: 0.9, source: .explicitStatement)
        let b = GraphEntity(type: .person, name: "B", confidence: 0.9, source: .explicitStatement)
        try graph.saveEntity(a); try graph.saveEntity(b)
        try graph.ensureEdge(from: a.id, to: b.id, type: .knows, strength: 0.5)

        // 0 (or negative) would let degenerate paths recurse forever; floor must kick in.
        let started = Date()
        let result = try graph.traverse(from: a.id, maxHops: 5, minStrength: 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0, "minStrength floor must keep traversal bounded")
        XCTAssertEqual(result.count, 1)
    }

    // MARK: - Clusters

    func testAssignEntityToClusterPersists() throws {
        let cluster = GraphCluster(name: "Work")
        try graph.saveCluster(cluster)
        let entity = GraphEntity(type: .person, name: "Dana", confidence: 0.9, source: .explicitStatement)
        try graph.saveEntity(entity)
        try graph.assignEntityToCluster(entityID: entity.id, clusterID: cluster.id)
        let inCluster = try graph.fetchEntities(inCluster: cluster.id)
        XCTAssertEqual(inCluster.count, 1)
        XCTAssertEqual(inCluster.first?.id, entity.id)
    }

    // MARK: - Forgetting

    func testForgetMatchingDeletesMemoriesAndEntities() throws {
        try graph.saveMemory(MemoryRecord(type: .semantic, content: "remember coffee",
                                          confidence: 0.9, source: .explicitStatement))
        try graph.saveMemory(MemoryRecord(type: .semantic, content: "remember tea",
                                          confidence: 0.9, source: .explicitStatement))
        let coffeeEntity = GraphEntity(type: .topic, name: "coffee", confidence: 0.9, source: .explicitStatement)
        try graph.saveEntity(coffeeEntity)

        let count = try graph.forget(matching: "coffee")
        XCTAssertGreaterThanOrEqual(count, 2, "must delete at least the matching memory and entity")
        XCTAssertNil(try graph.fetchEntity(id: coffeeEntity.id))
    }
}
