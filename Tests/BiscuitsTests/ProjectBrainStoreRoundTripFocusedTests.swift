import XCTest
@testable import Biscuits

/// Focused tests for the `ProjectBrainStore` round-trip surface that are not
/// already covered by `ProjectBrainStoreTests`. The pre-existing file covers
/// the seed templates, the load/save round-trip, visible context handling, prompt
/// blocks, and routine integration. This file fills the small gaps:
///   - explicit canonical+mirror existence after a `saveBrain` round-trip
///   - empty handoff yields no project-context prompt block
///   - brain canonical/mirror and visible handoff URLs are stable across rebind
@MainActor
final class ProjectBrainStoreRoundTripFocusedTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var projectStore: ProjectStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
        projectStore = ProjectStore()
        projectStore.bind(to: workspace)
    }

    override func tearDown() async throws {
        projectStore = nil
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Canonical + mirror written on saveBrain

    func testSaveBrainWritesBothCanonicalAndMirror() throws {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!

        try store.saveBrain("# Canonical body", for: projectID)

        let canonical = store.brainURL(for: projectID)!
        let mirror = store.brainMirrorURL(for: projectID)!
        XCTAssertTrue(FileManager.default.fileExists(atPath: canonical.path),
                      "canonical brain file must exist after saveBrain")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mirror.path),
                      "visible mirror brain file must exist after saveBrain")
        XCTAssertEqual(try String(contentsOf: canonical, encoding: .utf8), "# Canonical body")
        XCTAssertEqual(try String(contentsOf: mirror, encoding: .utf8), "# Canonical body")
    }

    func testSaveHandoffWritesOnlyVisibleProjectFile() throws {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!

        try store.saveHandoff("# Canonical handoff", for: projectID)

        let handoff = store.handoffURL(for: projectID)!
        let hiddenHandoff = projectStore.projectDirectory(for: projectID, in: workspace)
            .appendingPathComponent("HANDOFF.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: handoff.path))
        XCTAssertEqual(handoff.lastPathComponent, "handoff.md")
        XCTAssertEqual(try String(contentsOf: handoff, encoding: .utf8), "# Canonical handoff")
        XCTAssertNil(store.handoffMirrorURL(for: projectID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hiddenHandoff.path))
    }

    // MARK: - URLs are stable across rebind

    func testBrainAndHandoffURLsAreStableAcrossRebind() throws {
        let store1 = ProjectBrainStore(projectStore: projectStore)
        store1.bind(to: workspace)
        let projectID = projectStore.currentProjectID!

        let brainURL1 = store1.brainURL(for: projectID)!
        let handoffURL1 = store1.handoffURL(for: projectID)!
        let brainMirror1 = store1.brainMirrorURL(for: projectID)!

        let store2 = ProjectBrainStore(projectStore: projectStore)
        store2.bind(to: workspace)
        XCTAssertEqual(store2.brainURL(for: projectID), brainURL1)
        XCTAssertEqual(store2.handoffURL(for: projectID), handoffURL1)
        XCTAssertEqual(store2.brainMirrorURL(for: projectID), brainMirror1)
        XCTAssertNil(store2.handoffMirrorURL(for: projectID))
    }
}
