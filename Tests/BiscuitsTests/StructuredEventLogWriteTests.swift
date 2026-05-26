import XCTest
@testable import Biscuits

/// Tests for `AgentEventStore` GRDB write/read ordering and PrivacyRegistry
/// gating. The store is the audit-trail backbone — every tool call, every
/// model call, every prompt-injection warning lands here. Regressions in
/// write ordering or in the incognito gate would silently lose audit data.
final class StructuredEventLogWriteTests: XCTestCase {

    private var tempDir: URL!
    private var dbPath: String!
    private var db: AgentDatabase!
    private var store: AgentEventStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdb-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        dbPath = tempDir.appendingPathComponent("agent.db").path
        db = try AgentDatabase(path: dbPath)
        store = AgentEventStore(database: db)
    }

    override func tearDown() async throws {
        store = nil
        db = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        dbPath = nil
        try await super.tearDown()
    }

    // MARK: - Basic write/read

    func testLogPersistsEventAndQueryRoundTrips() {
        let evt = AgentEvent(
            type: .toolCall,
            level: .audit,
            toolName: "files_read",
            outputStatus: true,
            durationMs: 12.5
        )
        store.log(evt)

        let rows = store.query(type: .toolCall, limit: 10)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].toolName, "files_read")
        XCTAssertEqual(rows[0].level, .audit)
        XCTAssertEqual(rows[0].outputStatus, true)
        XCTAssertEqual(rows[0].durationMs, 12.5)
    }

    func testMultipleEventsOrderedByTimestampDesc() {
        // Spread three events out by a few ms each so SQLite's `ORDER BY
        // timestamp DESC` gives a stable order.
        for i in 0..<3 {
            let evt = AgentEvent(
                type: .toolCall,
                toolName: "tool_\(i)"
            )
            store.log(evt)
            // Brief sleep so timestamps differ by at least a tick.
            Thread.sleep(forTimeInterval: 0.005)
        }
        let rows = store.query(type: .toolCall, limit: 10)
        XCTAssertEqual(rows.count, 3)
        // Newest first.
        XCTAssertEqual(rows[0].toolName, "tool_2")
        XCTAssertEqual(rows[1].toolName, "tool_1")
        XCTAssertEqual(rows[2].toolName, "tool_0")
    }

    func testFilterByType() {
        store.log(AgentEvent(type: .toolCall, toolName: "files_read"))
        store.log(AgentEvent(type: .apiCall, toolName: nil))
        store.log(AgentEvent(type: .toolResult, toolName: "files_read"))

        let toolCalls = store.query(type: .toolCall, limit: 50)
        XCTAssertEqual(toolCalls.count, 1)
        XCTAssertEqual(toolCalls[0].type, .toolCall)
    }

    func testFilterByLevel() {
        store.log(AgentEvent(type: .toolCall, level: .userFacing, toolName: "a"))
        store.log(AgentEvent(type: .toolCall, level: .debug, toolName: "b"))
        store.log(AgentEvent(type: .toolCall, level: .audit, toolName: "c"))

        let userFacing = store.query(level: .userFacing, limit: 50)
        XCTAssertEqual(userFacing.count, 1)
        XCTAssertEqual(userFacing[0].toolName, "a")
    }

    func testFilterByConversationID() {
        let convA = UUID().uuidString
        let convB = UUID().uuidString
        store.log(AgentEvent(type: .toolCall, toolName: "a", conversationID: convA))
        store.log(AgentEvent(type: .toolCall, toolName: "b", conversationID: convB))
        store.log(AgentEvent(type: .toolCall, toolName: "c", conversationID: convA))

        let rows = store.query(conversationID: convA, limit: 50)
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.conversationID == convA })
    }

    func testFilterBySince() {
        // Insert one row, then mark a cutoff, then insert another.
        store.log(AgentEvent(type: .toolCall, toolName: "old"))
        Thread.sleep(forTimeInterval: 0.05)
        let cutoff = Date()
        Thread.sleep(forTimeInterval: 0.05)
        store.log(AgentEvent(type: .toolCall, toolName: "new"))

        let recent = store.query(since: cutoff, limit: 50)
        XCTAssertEqual(recent.count, 1)
        XCTAssertEqual(recent[0].toolName, "new")
    }

    // MARK: - logToolCall convenience

    func testLogToolCallEmitsStructuredEvent() {
        let output = AgentToolOutput.success(
            .text("ok"),
            metadata: AgentToolMetadata(
                tokensUsed: 100,
                durationMs: 15,
                toolVersion: "1.0.0",
                costEstimate: 0.001
            )
        )
        store.logToolCall(toolName: "web_search", output: output,
                          level: .audit, conversationID: "conv-1", messageID: "msg-1")

        let rows = store.query(type: .toolCall, limit: 10)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].toolName, "web_search")
        XCTAssertEqual(rows[0].outputStatus, true)
        XCTAssertEqual(rows[0].tokensUsed, 100)
        XCTAssertEqual(rows[0].conversationID, "conv-1")
        XCTAssertEqual(rows[0].messageID, "msg-1")
    }

    func testLogToolCallEmitsErrorCode() {
        let metadata = AgentToolMetadata(
            tokensUsed: 0, durationMs: 5,
            toolVersion: "1.0.0", costEstimate: nil
        )
        let failure = AgentToolOutput.failure(.transient("oops"), metadata: metadata)
        store.logToolCall(toolName: "files_read", output: failure)

        let rows = store.query(type: .toolCall, limit: 10)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].errorCode, "TRANSIENT")
        XCTAssertEqual(rows[0].outputStatus, false)
    }

    // MARK: - PrivacyRegistry incognito gate

    func testIncognitoConversationDoesNotPersistOrPublish() {
        let incognitoID = UUID()
        PrivacyRegistry.shared.register(incognitoID, privacy: .incognito)
        defer { PrivacyRegistry.shared.register(incognitoID, privacy: .normal) }

        store.log(AgentEvent(type: .toolCall, toolName: "x",
                             conversationID: incognitoID.uuidString))
        store.log(AgentEvent(type: .toolCall, toolName: "y", conversationID: nil))

        // Nil-conversation event still lands; incognito one was dropped.
        let all = store.query(type: .toolCall, limit: 50)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].toolName, "y")
    }

    // MARK: - Pruning

    func testPruneOldEventsDeletesRowsBelowCutoff() {
        store.log(AgentEvent(type: .toolCall, toolName: "old"))
        Thread.sleep(forTimeInterval: 0.05)
        let cutoff = Date()
        Thread.sleep(forTimeInterval: 0.05)
        store.log(AgentEvent(type: .toolCall, toolName: "new"))

        XCTAssertEqual(store.query(type: .toolCall, limit: 50).count, 2)

        store.pruneEvents(olderThan: cutoff)

        let surviving = store.query(type: .toolCall, limit: 50)
        XCTAssertEqual(surviving.count, 1)
        XCTAssertEqual(surviving[0].toolName, "new")
    }

    // MARK: - toolCallStats aggregation

    func testToolCallStatsAggregates() {
        let before = Date(timeIntervalSinceNow: -10)
        // 3 successes for tool_a, 1 failure for tool_a, 2 successes for tool_b
        for _ in 0..<3 {
            store.log(AgentEvent(type: .toolCall, toolName: "tool_a",
                                 outputStatus: true, durationMs: 10))
        }
        store.log(AgentEvent(type: .toolCall, toolName: "tool_a",
                             outputStatus: false, durationMs: 50))
        for _ in 0..<2 {
            store.log(AgentEvent(type: .toolCall, toolName: "tool_b",
                                 outputStatus: true, durationMs: 20))
        }

        let stats = store.toolCallStats(since: before)
        XCTAssertEqual(stats["tool_a"]?.callCount, 4)
        XCTAssertEqual(stats["tool_a"]?.successCount, 3)
        XCTAssertEqual(stats["tool_b"]?.callCount, 2)
        XCTAssertEqual(stats["tool_b"]?.successCount, 2)
        XCTAssertEqual(stats["tool_b"]?.successRate, 1.0)
    }

    // MARK: - eventPublisher fanout

    func testEventPublisherFires() {
        let exp = expectation(description: "publisher fires")
        let token = store.eventPublisher.sink { event in
            if event.toolName == "publisher_probe" {
                exp.fulfill()
            }
        }
        store.log(AgentEvent(type: .toolCall, toolName: "publisher_probe"))
        wait(for: [exp], timeout: 2.0)
        _ = token // retain
    }
}
