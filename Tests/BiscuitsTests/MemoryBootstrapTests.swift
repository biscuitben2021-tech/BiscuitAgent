import XCTest
@testable import Biscuits

/// Tests for `MemoryBootstrap.build` — the memory subsystem must degrade
/// gracefully when the agent database failed to open (every per-store
/// initializer takes the DB as a non-optional, so the gate is "wrap every
/// store in `if let db = database`").
///
/// The bug-class to guard against: a future refactor that constructs a
/// memory store outside the `if let db` branch would silently use a fresh
/// in-memory database (or trap). Both stores would be live but disconnected
/// from the rest of the agent's state.
@MainActor
final class MemoryBootstrapTests: XCTestCase {

    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var chat: ChatViewModel!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)

        let tracker = SharedProgressTracker(workspaceRoot: tempDir)
        let stub = settingsStore!
        let multiSession = MultiSessionManager(
            settingsStore: stub,
            progressTracker: tracker,
            makeRouter: { AssistantToolRouter(settingsStore: stub) },
            makeService: { router in
                AssistantService(settingsStore: stub, toolRouter: router)
            }
        )
        chat = ChatViewModel(
            settingsStore: settingsStore,
            conversationStore: ConversationStore(
                base: tempDir.appendingPathComponent("Conversations", isDirectory: true)
            ),
            goalStack: GoalStack(),
            multiSessionManager: multiSession
        )
    }

    override func tearDown() async throws {
        chat = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    /// Both DB and eventStore nil — every DB-dependent store must be nil.
    /// The user profile store and tool/extractor must still build (they
    /// don't require a DB).
    func testBuildWithNilDatabaseLeavesGraphVectorKVNil() {
        let bundle = MemoryBootstrap.build(
            database: nil,
            eventStore: nil,
            settingsStore: settingsStore,
            chat: chat
        )

        XCTAssertNil(bundle.memoryGraph, "memoryGraph must be nil without a DB")
        XCTAssertNil(bundle.vectorStore, "vectorStore must be nil without a DB")
        XCTAssertNil(bundle.kvStore, "kvStore must be nil without a DB")
        XCTAssertNil(bundle.ingestionPipeline,
                     "ingestionPipeline must be nil without a DB")
        XCTAssertNil(bundle.retrievalEngine,
                     "retrievalEngine must be nil without a DB")

        XCTAssertNotNil(bundle.userProfileStore,
                        "userProfileStore must still build — file-backed, no DB")
        XCTAssertNotNil(bundle.userProfileTool,
                        "userProfileTool must still build — wraps the profile store")
        XCTAssertNotNil(bundle.memoryExtractor,
                        "memoryExtractor must still build — uses LLM, not the DB")
    }

    /// Live DB → every store must build. The retrieval engine on the
    /// assistant service must point at the bootstrap's engine, and the
    /// ingestion pipeline on the chat view-model must match.
    func testBuildWithDatabaseBuildsEveryStoreAndWiresChat() throws {
        let dbPath = tempDir.appendingPathComponent("agent.db").path
        let database = try AgentDatabase(path: dbPath)
        let events = AgentEventStore(database: database)

        let bundle = MemoryBootstrap.build(
            database: database,
            eventStore: events,
            settingsStore: settingsStore,
            chat: chat
        )

        XCTAssertNotNil(bundle.memoryGraph)
        XCTAssertNotNil(bundle.vectorStore)
        XCTAssertNotNil(bundle.kvStore)
        XCTAssertNotNil(bundle.ingestionPipeline)
        XCTAssertNotNil(bundle.retrievalEngine)

        XCTAssertTrue(
            chat.assistantService.retrievalEngine === bundle.retrievalEngine,
            "assistantService.retrievalEngine must point at the bootstrap's engine"
        )
        XCTAssertTrue(
            chat.ingestionPipeline === bundle.ingestionPipeline,
            "chatVM.ingestionPipeline must point at the bootstrap's pipeline"
        )
        XCTAssertTrue(
            chat.assistantService.userProfileStore === bundle.userProfileStore,
            "assistantService.userProfileStore must point at the bootstrap's store"
        )
    }

    /// The user profile tool must be registered with the chat tool router
    /// no matter what — it's the agent's mid-conversation memory-write
    /// surface and doesn't depend on the DB.
    func testBuildRegistersUserProfileToolWithChatRouter() {
        _ = MemoryBootstrap.build(
            database: nil,
            eventStore: nil,
            settingsStore: settingsStore,
            chat: chat
        )

        // The tool router exposes registered providers via `providers`.
        // The user-profile tool's appID is "user_profile".
        let appIDs = Set(chat.toolRouter.providers.keys)
        XCTAssertTrue(appIDs.contains("user_profile"),
                      "user_profile tool must be registered on the chat router after MemoryBootstrap. Got: \(appIDs)")
    }
}
