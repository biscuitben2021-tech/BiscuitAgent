import XCTest
@testable import Biscuits

@MainActor
final class ChangeControlTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    func testSnapshotStoreFiltersByConversationID() throws {
        let store = try makeStore()
        let conversationA = UUID().uuidString
        let conversationB = UUID().uuidString

        store.record(snapshot(path: "/Documents/a.md", conversationID: conversationA, sequence: 1))
        store.record(snapshot(path: "/Documents/b.md", conversationID: conversationB, sequence: 2))

        let aSnapshots = store.snapshots(forConversation: conversationA)
        XCTAssertEqual(aSnapshots.map(\.filePath), ["/Documents/a.md"])
        XCTAssertEqual(aSnapshots.first?.conversationID, conversationA)
    }

    func testSnapshotCaptureDefaultsToActiveConversation() throws {
        let store = try makeStore()
        let bridge = AgentOSBridge()
        let capture = EditSnapshotCapture(store: store, bridge: bridge)
        let conversationID = UUID().uuidString

        capture.currentConversationID = conversationID
        capture.record(
            filePath: "/Documents/report.md",
            operation: "write",
            toolName: "files_write",
            appID: "files",
            contentBefore: "old",
            contentAfter: "new"
        )

        let snapshots = store.snapshots(forConversation: conversationID)
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots.first?.filePath, "/Documents/report.md")
    }

    func testBuildChangeControlStagesGroupsSnapshotsUnderTriggeringUserTurn() {
        let conversationID = UUID()
        let base = Date(timeIntervalSince1970: 1_000)
        let user1 = AssistantMessage(
            role: .user,
            text: "Create landing page",
            timestamp: base
        )
        let user2 = AssistantMessage(
            role: .user,
            text: "Update the copy",
            timestamp: base.addingTimeInterval(120)
        )
        let conversation = Conversation(
            id: conversationID,
            messages: [
                user1,
                AssistantMessage(role: .assistant, text: "Done", timestamp: base.addingTimeInterval(80)),
                user2
            ]
        )

        let first = snapshot(
            path: "/Documents/index.html",
            operation: "create",
            after: "<h1>Hello</h1>",
            conversationID: conversationID.uuidString,
            sequence: 1,
            timestamp: base.addingTimeInterval(10)
        )
        let second = snapshot(
            path: "/Documents/styles.css",
            operation: "create",
            after: "body { color: black; }",
            conversationID: conversationID.uuidString,
            sequence: 2,
            timestamp: base.addingTimeInterval(12)
        )
        let third = snapshot(
            path: "/Documents/index.html",
            operation: "write",
            before: "<h1>Hello</h1>",
            after: "<h1>Welcome</h1>",
            conversationID: conversationID.uuidString,
            sequence: 3,
            timestamp: base.addingTimeInterval(130)
        )

        let stages = ChatViewModel.buildChangeControlStages(
            conversation: conversation,
            snapshots: [first, second, third]
        )

        XCTAssertEqual(stages.count, 2)
        XCTAssertEqual(stages[0].title, "Create landing page")
        XCTAssertEqual(stages[0].changeCount, 2)
        XCTAssertEqual(stages[0].fileCount, 2)
        XCTAssertEqual(stages[1].title, "Update the copy")
        XCTAssertEqual(stages[1].snapshots.map(\.sequenceNum), [3])
        XCTAssertGreaterThan(stages[0].lineStats.added, 0)
    }

    private func makeStore() throws -> EditSnapshotStore {
        let dbURL = tempDir.appendingPathComponent("agent.db")
        return EditSnapshotStore(database: try AgentDatabase(path: dbURL.path))
    }

    private func snapshot(
        path: String,
        operation: String = "write",
        before: String? = "before",
        after: String? = "after",
        conversationID: String,
        sequence: Int,
        timestamp: Date = Date()
    ) -> EditSnapshot {
        EditSnapshot(
            filePath: path,
            operation: operation,
            toolName: "files_write",
            appID: "files",
            contentBefore: before,
            contentAfter: after,
            conversationID: conversationID,
            sequenceNum: sequence,
            timestamp: timestamp
        )
    }
}
