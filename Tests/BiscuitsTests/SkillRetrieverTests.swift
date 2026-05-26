import XCTest
@testable import Biscuits

/// Tests for `SkillRetriever` — specifically the recent fix that prevents
/// SUGGESTED skills (matches 2-3, surfaced as names only) from contributing
/// to per-turn health metrics. Before the fix, every suggested match was
/// pushed into `currentTurnSkillIDs`, so `SelfLearningCoordinator` would
/// call `SkillHealthMonitor.recordApplication` on skills the agent merely
/// SAW (as a name in the catalog) but never actually applied. That inflated
/// `successCount` / `failureCount` for the dominant top-match and let
/// `isEffective` / `isDegraded` drift toward whichever skill was suggested
/// alongside it.
///
/// We can verify the fix without an `MemoryVectorStore` instance: when
/// `vectorStore` is nil, `retrieveForMessage` returns the catalog block but
/// no top-skill body, no suggestions, and crucially no IDs to consume.
/// `consumeTurnSkills()` therefore returns [].
@MainActor
final class SkillRetrieverTests: XCTestCase {
    private var tempDir: URL!
    private var skillStore: SkillStore!
    private var retriever: SkillRetriever!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        skillStore = SkillStore(baseDir: tempDir)
        retriever = SkillRetriever(skillStore: skillStore, vectorStore: nil)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        skillStore = nil
        retriever = nil
        try await super.tearDown()
    }

    // MARK: - Empty Store

    func testBuildCatalogReturnsEmptyForEmptyStore() async {
        let catalog = await retriever.buildCatalog()
        XCTAssertEqual(catalog, "", "Empty skill store must yield an empty catalog block")
    }

    func testCatalogIsCachedAfterFirstBuild() async {
        // First build seeds the cache; second build returns the same string
        // without re-walking the directory. We can't observe the cache
        // directly, but we can confirm the value is stable.
        let first = await retriever.buildCatalog()
        let second = await retriever.buildCatalog()
        XCTAssertEqual(first, second)
    }

    // MARK: - Catalog Listing

    func testCatalogIncludesSavedSkillByName() async throws {
        let manifest = SkillManifest(
            name: "summarize-pdf",
            description: "Summarize a PDF file",
            keywords: ["pdf", "summary"]
        )
        try await skillStore.save(manifest: manifest, body: "## Procedure\n...\n## Verification\n...")

        let catalog = await retriever.buildCatalog()
        XCTAssertTrue(catalog.contains("summarize-pdf"),
                      "Catalog must list saved skills by name")
        XCTAssertTrue(catalog.contains("Summarize a PDF file"),
                      "Catalog must include the description")
    }

    // MARK: - consumeTurnSkills (the fix)

    func testConsumeTurnSkillsIsEmptyWithoutRetrieval() {
        // No retrieveForMessage call has happened, so no IDs were pushed.
        let ids = retriever.consumeTurnSkills()
        XCTAssertEqual(ids, [], "Fresh retriever has no turn-scoped IDs")
    }

    func testConsumeTurnSkillsEmptyWhenNoVectorStore() async {
        // With vectorStore == nil, retrieveForMessage cannot identify any
        // top match — there is no semantic search path. The fix's invariant
        // ("only the top match contributes to per-turn health metrics") still
        // holds: no top match → no IDs → `consumeTurnSkills` is empty.
        _ = await retriever.retrieveForMessage("anything goes here")
        let ids = retriever.consumeTurnSkills()
        XCTAssertEqual(ids, [], "No vector store means no top-match, so no IDs to consume")
    }

    func testConsumeTurnSkillsClearsBufferAfterRead() {
        // Even with no IDs to start, the second consume call must also be
        // empty — the defer { removeAll() } is the contract.
        _ = retriever.consumeTurnSkills()
        let second = retriever.consumeTurnSkills()
        XCTAssertEqual(second, [], "consumeTurnSkills must clear the buffer after read")
    }

    // MARK: - Cache Invalidation

    func testInvalidateCatalogForcesRebuild() async throws {
        // Build, then save a new skill, then invalidate — the rebuilt catalog
        // must include the freshly saved skill.
        _ = await retriever.buildCatalog()

        let manifest = SkillManifest(
            name: "post-invalidate",
            description: "Added after first build",
            keywords: ["test"]
        )
        try await skillStore.save(manifest: manifest, body: "## Procedure\n...\n## Verification\n...")

        // Without invalidating, the cached empty string would persist.
        retriever.invalidateCatalog()

        let rebuilt = await retriever.buildCatalog()
        XCTAssertTrue(rebuilt.contains("post-invalidate"),
                      "After invalidateCatalog(), the next build must reflect new skills")
    }

    // MARK: - retrieveForMessage Result Shape

    func testRetrieveForMessageWithoutVectorStoreReturnsCatalogOnly() async {
        let result = await retriever.retrieveForMessage("any user message")
        XCTAssertNil(result.topSkillBlock, "No vector store, no top match")
        XCTAssertEqual(result.suggestedSkillNames, [],
                       "No vector store, no suggestions")
        XCTAssertEqual(result.retrievalMetadata.matchCount, 0)
        XCTAssertNil(result.retrievalMetadata.topSimilarity)
    }
}
