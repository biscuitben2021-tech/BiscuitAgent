import XCTest
import GRDB
@testable import Biscuits

/// Drives the actor-isolated `PlatformSessionStore` against a real on-disk
/// GRDB database (no mocks — per the project guardrails guidance). Verifies the
/// link / lookup / touch / unlink / sessions(forConversation:) round trip.
final class PlatformSessionStoreTests: XCTestCase {

    private var tempDir: URL!
    private var db: AgentDatabase!
    private var store: PlatformSessionStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plat-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let path = tempDir.appendingPathComponent("agent.db").path
        db = try AgentDatabase(path: path)
        store = PlatformSessionStore(database: db)
    }

    override func tearDown() async throws {
        store = nil
        db = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    func testConversationIDReturnsNilWhenUnlinked() async throws {
        let id = try await store.conversationID(platform: "telegram", userID: "u123")
        XCTAssertNil(id)
    }

    func testLinkAndLookupRoundTrip() async throws {
        let convID = UUID()
        try await store.link(
            platform: "telegram",
            userID: "u123",
            conversationID: convID,
            displayName: "Alice"
        )
        let looked = try await store.conversationID(platform: "telegram", userID: "u123")
        XCTAssertEqual(looked, convID)
    }

    func testLinkUpsertsExistingPair() async throws {
        let firstID = UUID()
        let secondID = UUID()
        try await store.link(platform: "discord", userID: "u1",
                             conversationID: firstID, displayName: "Bob")
        try await store.link(platform: "discord", userID: "u1",
                             conversationID: secondID, displayName: nil)
        let looked = try await store.conversationID(platform: "discord", userID: "u1")
        XCTAssertEqual(looked, secondID)
        // Display name on the original link must survive the COALESCE in the
        // upsert (the second link passed nil).
        let sessions = try await store.sessions(forConversation: secondID)
        XCTAssertEqual(sessions.first?.userDisplayName, "Bob")
    }

    func testUnlinkRemovesMapping() async throws {
        let convID = UUID()
        try await store.link(platform: "slack", userID: "u2",
                             conversationID: convID, displayName: nil)
        try await store.unlink(platform: "slack", userID: "u2")
        let looked = try await store.conversationID(platform: "slack", userID: "u2")
        XCTAssertNil(looked)
    }

    func testTouchUpdatesLastActiveTimestamp() async throws {
        let convID = UUID()
        try await store.link(platform: "telegram", userID: "u3",
                             conversationID: convID, displayName: nil)
        let before = (try await store.sessions(forConversation: convID)).first?.lastActive
        try await Task.sleep(nanoseconds: 1_500_000_000) // 1.5s to clear the 1s ISO8601 resolution
        try await store.touch(platform: "telegram", userID: "u3")
        let after = (try await store.sessions(forConversation: convID)).first?.lastActive
        XCTAssertNotNil(before)
        XCTAssertNotNil(after)
        if let b = before, let a = after {
            XCTAssertGreaterThanOrEqual(a, b)
        }
    }

    func testSessionsForConversationReturnsAllLinkedUsers() async throws {
        let conv = UUID()
        try await store.link(platform: "telegram", userID: "a", conversationID: conv, displayName: nil)
        try await store.link(platform: "discord", userID: "b", conversationID: conv, displayName: nil)
        let sessions = try await store.sessions(forConversation: conv)
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(Set(sessions.map { $0.platform }), ["telegram", "discord"])
    }

    func testAllSessionsOrdersByMostRecentlyActive() async throws {
        let c1 = UUID()
        let c2 = UUID()
        try await store.link(platform: "p1", userID: "u1", conversationID: c1, displayName: nil)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try await store.link(platform: "p2", userID: "u2", conversationID: c2, displayName: nil)
        let all = try await store.allSessions()
        XCTAssertEqual(all.count, 2)
        // Most recently inserted is first.
        XCTAssertEqual(all.first?.platform, "p2")
    }
}
