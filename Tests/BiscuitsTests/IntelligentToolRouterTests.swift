import XCTest
@testable import Biscuits

/// Tests for `IntelligentToolRouter`. The router was previously a plain
/// dictionary mutated from the main actor (`syncFromToolRouter`) and read from
/// background tasks (`SelfHealingExecutor.executeWithHealing` →
/// `findAlternativeTool` → `route(message:)`). Concurrent dictionary access
/// could tear or trap. The fix wraps `toolDescriptions` in an `NSLock` and
/// every read path snapshots under the lock before scoring.
///
/// These tests exercise the snapshot-then-score discipline by hammering
/// `route`, `bestTool`, and `toolSummaries` from background tasks while the
/// main actor registers new tools. Under TSan or stress, missing
/// synchronization would surface as a crash.
final class IntelligentToolRouterTests: XCTestCase {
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

    @MainActor
    private func makeRouter() -> IntelligentToolRouter {
        let store = BiscuitsSettingsStore(baseDirectory: tempDir)
        let toolRouter = AssistantToolRouter(settingsStore: store)
        return IntelligentToolRouter(toolRouter: toolRouter,
                                      memoryGraph: nil, eventStore: nil, vectorStore: nil)
    }

    private func entry(_ name: String, description: String? = nil,
                       keywords: Set<String> = [], entityTypes: [String] = [],
                       isSkill: Bool = false) -> ToolRouteEntry {
        ToolRouteEntry(
            name: name,
            description: description ?? name.replacingOccurrences(of: "_", with: " "),
            keywords: keywords,
            entityTypes: entityTypes,
            isSkill: isSkill
        )
    }

    // MARK: - Single-threaded behaviour

    @MainActor
    func testRouteReturnsRegisteredEntries() async {
        let router = makeRouter()
        router.registerTool(entry("files_read", keywords: ["read", "file"],
                                  entityTypes: ["file"]))
        router.registerTool(entry("web_search", keywords: ["search", "web"],
                                  entityTypes: ["web"]))

        let candidates = router.route(message: "please read the project file from disk")
        XCTAssertFalse(candidates.isEmpty)
        XCTAssertTrue(candidates.contains { $0.toolName == "files_read" })
    }

    @MainActor
    func testBestToolReturnsNilWhenNoStrongMatch() async {
        let router = makeRouter()
        // Empty registry → no candidates → bestTool nil.
        XCTAssertNil(router.bestTool(for: "anything"))
    }

    @MainActor
    func testBestToolReturnsHighestScoringCandidate() async {
        let router = makeRouter()
        router.registerTool(entry("calendar_create", keywords: ["meeting", "schedule", "calendar"],
                                  entityTypes: ["calendar"]))
        router.registerTool(entry("files_read", keywords: ["read", "file"],
                                  entityTypes: ["file"]))
        // The message is dripping with calendar terms — the calendar tool
        // must outscore the file tool.
        let best = router.bestTool(for:
            "schedule a meeting on my calendar for next tuesday afternoon please")
        XCTAssertEqual(best?.toolName, "calendar_create")
    }

    @MainActor
    func testToolSummariesEnumeratesRegisteredEntries() async {
        let router = makeRouter()
        router.registerTool(entry("alpha"))
        router.registerTool(entry("beta"))
        router.registerTool(entry("gamma"))

        let summaries = router.toolSummaries()
        let names = Set(summaries.map(\.name))
        XCTAssertEqual(names, Set(["alpha", "beta", "gamma"]))
    }

    @MainActor
    func testReadOnlyFlagDerivedFromEmptyEntityTypes() async {
        let router = makeRouter()
        // No entity types → marked read-only in the summary (consistent with
        // the heuristic in `toolSummaries`).
        router.registerTool(entry("status_query", entityTypes: []))
        router.registerTool(entry("file_writer", entityTypes: ["file"]))

        let byName = Dictionary(uniqueKeysWithValues:
            router.toolSummaries().map { ($0.name, $0) })
        XCTAssertEqual(byName["status_query"]?.isReadOnly, true)
        XCTAssertEqual(byName["file_writer"]?.isReadOnly, false)
    }

    @MainActor
    func testIDETurnHeuristic() async {
        let router = makeRouter()
        XCTAssertTrue(router.looksLikeIDETurn("how does the parser function handle this"))
        XCTAssertTrue(router.looksLikeIDETurn("show me the swift class for routing"))
        XCTAssertFalse(router.looksLikeIDETurn("what is the weather in tokyo today"))
    }

    @MainActor
    func testWeightsRoundTrip() async {
        // The weights accessor enters the lock too — exercise the get/set path
        // so a regression introducing a deadlock surfaces here.
        let router = makeRouter()
        var weights = router.weights
        weights.descriptionRelevance = 0.5
        weights.entityMatch = 0.25
        weights.contextMatch = 0.15
        weights.historicalSuccess = 0.1
        router.weights = weights

        let read = router.weights
        XCTAssertEqual(read.descriptionRelevance, 0.5, accuracy: 1e-9)
        XCTAssertEqual(read.entityMatch, 0.25, accuracy: 1e-9)
        XCTAssertEqual(read.contextMatch, 0.15, accuracy: 1e-9)
        XCTAssertEqual(read.historicalSuccess, 0.1, accuracy: 1e-9)
    }

    // MARK: - Concurrency / snapshot semantics

    /// Hammer the router from multiple background tasks while another thread
    /// registers tools. The router must never crash and `route` must return a
    /// snapshot taken under the lock (no torn dictionary reads).
    func testConcurrentRegisterAndRouteIsSafe() async throws {
        let router = await makeRouter()

        // Seed the registry so route() has something to score against on the
        // very first call.
        await MainActor.run {
            for i in 0..<8 {
                router.registerTool(self.entry("seed_\(i)",
                                               keywords: ["read", "file", "seed"],
                                               entityTypes: ["file"]))
            }
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            // Writers: keep registering fresh entries from concurrent tasks.
            for w in 0..<4 {
                group.addTask {
                    for i in 0..<100 {
                        router.registerTool(self.entry("worker\(w)_tool_\(i)",
                                                       keywords: ["read", "file"],
                                                       entityTypes: ["file"]))
                    }
                }
            }
            // Readers: scoring runs from background tasks (matches the
            // SelfHealingExecutor call-site).
            for _ in 0..<4 {
                group.addTask {
                    for _ in 0..<200 {
                        _ = router.route(message: "read a file from the workspace")
                        _ = router.bestTool(for: "search the web for something")
                        _ = router.toolSummaries()
                    }
                }
            }
            try await group.waitForAll()
        }

        // After the storm, the registry contents are still well-formed and
        // route returns deterministic results — i.e. the lock kept the
        // dictionary internally consistent.
        let names = Set(await MainActor.run { router.toolSummaries() }.map(\.name))
        XCTAssertTrue(names.contains("seed_0"))
        // At least one of the worker-registered entries survived.
        XCTAssertTrue(names.contains { $0.hasPrefix("worker0_tool_") })
    }

    /// Ensure that `route(message:)` operates on a stable snapshot — a writer
    /// landing AFTER the snapshot was taken must not appear in that call's
    /// candidate list. We can't observe the snapshot directly, but we can
    /// verify the safety property by issuing many concurrent calls and
    /// confirming none crash and each returns a self-consistent list.
    func testRouteResultsAreInternallyConsistentUnderContention() async throws {
        let router = await MainActor.run { makeRouter() }
        await MainActor.run {
            router.registerTool(self.entry("steady_tool",
                                           keywords: ["read", "file", "steady"],
                                           entityTypes: ["file"]))
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for i in 0..<500 {
                    router.registerTool(self.entry("flux_\(i)",
                                                   keywords: ["read", "file"],
                                                   entityTypes: ["file"]))
                }
            }
            group.addTask {
                for _ in 0..<500 {
                    let candidates = router.route(message: "read the steady file please")
                    // Every candidate name must be a non-empty string — if the
                    // snapshot were torn we could see garbage strings or
                    // duplicate empty keys.
                    for c in candidates {
                        XCTAssertFalse(c.toolName.isEmpty)
                    }
                }
            }
            try await group.waitForAll()
        }
    }
}
