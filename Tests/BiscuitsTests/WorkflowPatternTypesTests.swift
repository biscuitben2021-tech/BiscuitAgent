import XCTest
@testable import Biscuits

/// Tests for WorkflowPatternTypes — hash computation and pattern data integrity.
final class WorkflowPatternTypesTests: XCTestCase {

    // MARK: - computeHash

    func testComputeHashSortsByToolName() {
        let steps = [
            WorkflowToolStep(toolName: "c_tool", description: "", order: 0),
            WorkflowToolStep(toolName: "a_tool", description: "", order: 1),
            WorkflowToolStep(toolName: "b_tool", description: "", order: 2),
        ]
        let hash = WorkflowPattern.computeHash(steps)
        XCTAssertEqual(hash, "a_tool|b_tool|c_tool")
    }

    func testComputeHashEmpty() {
        let hash = WorkflowPattern.computeHash([])
        XCTAssertEqual(hash, "")
    }

    func testComputeHashSingleStep() {
        let steps = [WorkflowToolStep(toolName: "web_search", description: "", order: 0)]
        let hash = WorkflowPattern.computeHash(steps)
        XCTAssertEqual(hash, "web_search")
    }

    func testComputeHashDeterministic() {
        let steps = [
            WorkflowToolStep(toolName: "search", description: "", order: 0),
            WorkflowToolStep(toolName: "summarize", description: "", order: 1),
        ]
        let hash1 = WorkflowPattern.computeHash(steps)
        let hash2 = WorkflowPattern.computeHash(steps)
        XCTAssertEqual(hash1, hash2)
    }

    // MARK: - Pattern Init

    func testPatternInitDefaults() {
        let steps = [WorkflowToolStep(toolName: "test", description: "desc", order: 0)]
        let pattern = WorkflowPattern(intentSummary: "Test", promptExemplar: "do test", toolSequence: steps)
        XCTAssertEqual(pattern.usageCount, 1)
        XCTAssertNil(pattern.promotedToSkillID)
        XCTAssertEqual(pattern.similarityHash, "test")
    }

    // MARK: - Codable

    func testPatternCodableRoundTrip() throws {
        let steps = [
            WorkflowToolStep(toolName: "search", description: "search web", order: 0),
            WorkflowToolStep(toolName: "summarize", description: "summarize results", order: 1),
        ]
        let pattern = WorkflowPattern(intentSummary: "Research", promptExemplar: "research topic", toolSequence: steps)
        let data = try JSONEncoder().encode(pattern)
        let decoded = try JSONDecoder().decode(WorkflowPattern.self, from: data)
        XCTAssertEqual(pattern, decoded)
    }
}
