import XCTest
@testable import Biscuits

/// Tests for MemoryTypes — decay math, confidence clamping, and data round-trips.
/// Priority: HIGH. Decay math drives memory retrieval quality.
final class MemoryTypesTests: XCTestCase {

    // MARK: - MemoryType Properties

    func testBaseHalfLifeDays() {
        XCTAssertEqual(MemoryType.episodic.baseHalfLifeDays, 7)
        XCTAssertEqual(MemoryType.procedural.baseHalfLifeDays, 90)
        XCTAssertEqual(MemoryType.semantic.baseHalfLifeDays, 180)
        XCTAssertEqual(MemoryType.relational.baseHalfLifeDays, 365)
    }

    func testBudgetPriorityOrdering() {
        XCTAssertGreaterThan(MemoryType.procedural.budgetPriority, MemoryType.relational.budgetPriority)
        XCTAssertGreaterThan(MemoryType.relational.budgetPriority, MemoryType.semantic.budgetPriority)
        XCTAssertGreaterThan(MemoryType.semantic.budgetPriority, MemoryType.episodic.budgetPriority)
    }

    // MARK: - MemoryRecord Confidence Clamping

    func testConfidenceClampedToFloor() {
        let record = MemoryRecord(type: .semantic, content: "test", confidence: -0.5, source: .explicitStatement)
        XCTAssertEqual(record.confidence, 0)
    }

    func testConfidenceClampedToCeiling() {
        let record = MemoryRecord(type: .semantic, content: "test", confidence: 1.5, source: .explicitStatement)
        XCTAssertEqual(record.confidence, 1)
    }

    func testConfidenceWithinRangeUnchanged() {
        let record = MemoryRecord(type: .semantic, content: "test", confidence: 0.75, source: .explicitStatement)
        XCTAssertEqual(record.confidence, 0.75)
    }

    // MARK: - effectiveConfidence Decay Math

    func testPinnedMemoryDoesNotDecay() {
        var record = MemoryRecord(type: .episodic, content: "test", confidence: 0.9, source: .explicitStatement)
        record.isPinned = true
        record.lastAccessed = Date().addingTimeInterval(-86400 * 365) // 1 year ago
        XCTAssertEqual(record.effectiveConfidence(), 0.9)
    }

    func testZeroDecayRateDoesNotDecay() {
        var record = MemoryRecord(type: .episodic, content: "test", confidence: 0.9, source: .explicitStatement)
        record.decayRate = 0
        record.lastAccessed = Date().addingTimeInterval(-86400 * 365)
        XCTAssertEqual(record.effectiveConfidence(), 0.9)
    }

    func testHalfConfidenceAfterOneHalfLife() {
        var record = MemoryRecord(type: .episodic, content: "test", confidence: 1.0, source: .explicitStatement)
        // Episodic half-life = 7 days, decayRate = 1.0
        let sevenDaysAgo = Date().addingTimeInterval(-86400 * 7)
        record.lastAccessed = sevenDaysAgo
        let effective = record.effectiveConfidence()
        // Should be ~0.5 (within floating point tolerance)
        XCTAssertEqual(effective, 0.5, accuracy: 0.01)
    }

    func testNearZeroAfterManyHalfLives() {
        var record = MemoryRecord(type: .episodic, content: "test", confidence: 1.0, source: .explicitStatement)
        // 70 days = 10 half-lives for episodic (7 days)
        record.lastAccessed = Date().addingTimeInterval(-86400 * 70)
        let effective = record.effectiveConfidence()
        // 0.5^10 = ~0.001
        XCTAssertLessThan(effective, 0.01)
    }

    func testRecentAccessNoDecay() {
        let record = MemoryRecord(type: .semantic, content: "test", confidence: 0.8, source: .explicitStatement)
        // Just created, lastAccessed = now
        let effective = record.effectiveConfidence()
        XCTAssertEqual(effective, 0.8, accuracy: 0.001)
    }

    // MARK: - GraphEdge effectiveStrength

    func testEdgeNoDecayWhenRateZero() {
        var edge = GraphEdge(from: "a", to: "b", type: .relatedTo, strength: 0.8)
        edge.decayRate = 0
        edge.lastReinforced = Date().addingTimeInterval(-86400 * 365)
        XCTAssertEqual(edge.effectiveStrength(), 0.8)
    }

    func testEdgeDecaysOverTime() {
        var edge = GraphEdge(from: "a", to: "b", type: .relatedTo, strength: 1.0)
        edge.lastReinforced = Date().addingTimeInterval(-86400 * 30) // 30 days ago
        let strength = edge.effectiveStrength()
        // pow(0.95, 30) ~= 0.214
        XCTAssertEqual(strength, pow(0.95, 30.0), accuracy: 0.01)
    }

    func testEdgeRecentlyReinforcedStaysStrong() {
        let edge = GraphEdge(from: "a", to: "b", type: .relatedTo, strength: 0.9)
        let strength = edge.effectiveStrength()
        XCTAssertEqual(strength, 0.9, accuracy: 0.001)
    }

    // MARK: - VectorRecord Float Array Round-Trip

    func testVectorRecordFloatArrayRoundTrip() {
        let original: [Float] = [0.1, 0.2, 0.3, -0.5, 1.0]
        let record = VectorRecord(sourceID: "test", sourceType: "memory", embedding: original, model: "nl_embedding")
        let decoded = record.floatArray
        XCTAssertEqual(decoded.count, original.count)
        for (a, b) in zip(original, decoded) {
            XCTAssertEqual(a, b, accuracy: 0.0001)
        }
    }

    func testVectorRecordDimensionsMatchCount() {
        let embedding: [Float] = [1, 2, 3, 4, 5]
        let record = VectorRecord(sourceID: "test", sourceType: "entity", embedding: embedding, model: "test")
        XCTAssertEqual(record.dimensions, 5)
    }

    // MARK: - GraphEntity Attributes

    func testEntityDecodedAttributesWithValidJSON() {
        var entity = GraphEntity(type: .person, name: "Alice", confidence: 0.9, source: .explicitStatement)
        entity.attributes = "{\"role\":\"engineer\",\"team\":\"backend\"}"
        let attrs = entity.decodedAttributes
        XCTAssertEqual(attrs["role"], "engineer")
        XCTAssertEqual(attrs["team"], "backend")
    }

    func testEntityDecodedAttributesWithNil() {
        let entity = GraphEntity(type: .person, name: "Bob", confidence: 0.8, source: .behaviorInference)
        XCTAssertTrue(entity.decodedAttributes.isEmpty)
    }

    func testEntityDecodedAttributesWithInvalidJSON() {
        var entity = GraphEntity(type: .person, name: "Charlie", confidence: 0.7, source: .thirdParty)
        entity.attributes = "not json"
        XCTAssertTrue(entity.decodedAttributes.isEmpty)
    }

    // MARK: - MemorySource Confidence Ranges

    func testSourceConfidenceRangesAreValid() {
        for source in [MemorySource.explicitStatement, .strongImplication, .behaviorInference, .documentExtraction, .thirdParty, .consolidation] {
            let range = source.baseConfidence
            XCTAssertGreaterThanOrEqual(range.lowerBound, 0)
            XCTAssertLessThanOrEqual(range.upperBound, 1)
            XCTAssertLessThanOrEqual(range.lowerBound, range.upperBound)
        }
    }

    func testExplicitStatementHasHighestConfidence() {
        XCTAssertGreaterThan(MemorySource.explicitStatement.baseConfidence.lowerBound,
                             MemorySource.thirdParty.baseConfidence.upperBound)
    }
}
