import XCTest
@testable import Biscuits

/// Regression tests for `IntelligenceBootstrap.build` — particularly the
/// nil-database / nil-event-store fallback path.
///
/// BACKGROUND
/// ----------
/// `IntelligenceBootstrap.build` is called during `AppCoordinator.init`.
/// It receives `database: AgentDatabase?` and `eventStore: AgentEventStore?`
/// (both may be nil when the agent DB failed to open during `init`).
///
/// A previous version of the bootstrap force-unwrapped `eventStore!` inside
/// the `if let db = database` branch, assuming "if DB exists, eventStore
/// must also exist." That assumption is fragile — future changes to
/// `AgentEventStore.init` could break it silently and crash on launch.
///
/// The fix (this file pins it down): `skillEngine` must be gated on BOTH
/// `database` AND `eventStore` being non-nil so a missing event store
/// simply disables the skill engine instead of trapping.
@MainActor
final class IntelligenceBootstrapTests: XCTestCase {

    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var chat: ChatViewModel!
    private var permissions: PermissionMatrix!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        permissions = PermissionMatrix()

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
        permissions = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    /// Both nil — the most defensive fallback path. `skillEngine` must be
    /// nil rather than trapping. Everything else (router, planner, engine,
    /// differentiators, collaboration manager) must still build.
    func testBuildWithNilDatabaseAndNilEventStoreDoesNotTrap() {
        let bundle = IntelligenceBootstrap.build(
            settingsStore: settingsStore,
            permissionMatrix: permissions,
            database: nil,
            eventStore: nil,
            memoryGraph: nil,
            vectorStore: nil,
            codebaseIndexer: nil,
            chat: chat
        )

        XCTAssertNil(bundle.skillEngine,
                     "skillEngine must be nil when database is nil")
        XCTAssertNotNil(bundle.intelligentRouter,
                        "intelligentRouter must still build without a DB")
        XCTAssertNotNil(bundle.taskPlanner,
                        "taskPlanner must still build without a DB")
        XCTAssertNotNil(bundle.planEngine,
                        "planEngine must still build without a DB")
        XCTAssertNotNil(bundle.differentiators,
                        "differentiators must still build without a DB")
        XCTAssertNotNil(bundle.agentCatalog,
                        "agentCatalog must still build without a DB")
        XCTAssertNotNil(bundle.collaborationManager,
                        "collaborationManager must still build without a DB")
        XCTAssertNotNil(bundle.skillStore,
                        "skillStore is unconditional — no DB dependency")
        XCTAssertNotNil(bundle.skillAuthor,
                        "skillAuthor is unconditional — no DB dependency")
    }

    /// THE BUG-HUNT FIX: DB present but event store nil. Pre-fix this would
    /// force-unwrap `eventStore!` and crash. Post-fix, `skillEngine` must
    /// gracefully degrade to nil instead of trapping.
    func testBuildWithDatabaseButNilEventStoreSkillEngineDegradesToNil() throws {
        // Real on-disk DB rooted in the temp dir so it doesn't collide with
        // the user's app-support folder.
        let dbPath = tempDir.appendingPathComponent("agent.db").path
        let database = try AgentDatabase(path: dbPath)

        let bundle = IntelligenceBootstrap.build(
            settingsStore: settingsStore,
            permissionMatrix: permissions,
            database: database,
            eventStore: nil, // <-- the regression input
            memoryGraph: nil,
            vectorStore: nil,
            codebaseIndexer: nil,
            chat: chat
        )

        XCTAssertNil(bundle.skillEngine,
                     "skillEngine must be nil when eventStore is nil — even with a live DB")
        XCTAssertNotNil(bundle.intelligentRouter)
        XCTAssertNotNil(bundle.taskPlanner)
        XCTAssertNotNil(bundle.differentiators)
    }

    /// Happy path: both DB and event store present — skillEngine MUST build
    /// and register with the chat router. This is the "everything works"
    /// reference for the negative tests above.
    func testBuildWithDatabaseAndEventStoreBuildsSkillEngine() throws {
        let dbPath = tempDir.appendingPathComponent("agent.db").path
        let database = try AgentDatabase(path: dbPath)
        let events = AgentEventStore(database: database)

        let bundle = IntelligenceBootstrap.build(
            settingsStore: settingsStore,
            permissionMatrix: permissions,
            database: database,
            eventStore: events,
            memoryGraph: nil,
            vectorStore: nil,
            codebaseIndexer: nil,
            chat: chat
        )

        XCTAssertNotNil(bundle.skillEngine,
                        "skillEngine must build when both DB and eventStore are present")
    }

    /// The bootstrap wires the workflow tracker into the assistant service's
    /// delegate set, and wires the planner into the autonomous loop. These
    /// are easy invariants to lose during a refactor, so guard them.
    func testBuildWiresWorkflowAndPlannerOntoChatViewModel() {
        let bundle = IntelligenceBootstrap.build(
            settingsStore: settingsStore,
            permissionMatrix: permissions,
            database: nil,
            eventStore: nil,
            memoryGraph: nil,
            vectorStore: nil,
            codebaseIndexer: nil,
            chat: chat
        )

        XCTAssertTrue(chat.workflowMatcher === bundle.workflowMatcher,
                      "chatVM.workflowMatcher must point at the bootstrap's matcher")
        XCTAssertTrue(chat.workflowTracker === bundle.workflowTracker,
                      "chatVM.workflowTracker must point at the bootstrap's tracker")
        XCTAssertTrue(chat.autonomousLoop.taskPlanner === bundle.taskPlanner,
                      "autonomousLoop.taskPlanner must point at the bootstrap's planner")
        XCTAssertTrue(chat.assistantService.collaborationManager === bundle.collaborationManager,
                      "assistantService.collaborationManager must point at the bootstrap's manager")
    }
}
