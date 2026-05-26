import XCTest
@testable import Biscuits

/// Tests for two recent `ProjectStore` fixes:
///   1. `ensureVisibleFolderExists`, `visibleDirectory`, and `visibleFolderExists`
///      all resolve project folder paths through `.workspaceExcludingCreds`
///      so a project pointing at `<workspace>/Credentials/` cannot reach the
///      credentials vault for mirror writes.
///   2. `delete(id:)` refuses to delete the seeded Default project so the
///      app is never left without it.
@MainActor
final class ProjectStoreVisibilityAndDefaultDeleteTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var store: ProjectStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
        store = ProjectStore()
        store.bind(to: workspace)
    }

    override func tearDown() async throws {
        store = nil
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Default project delete refusal

    func testDeleteRefusesSeededDefaultProject() {
        let defaultID = store.currentProjectID!
        XCTAssertEqual(defaultID, Project.defaultProjectID,
                       "fresh workspace's current project must be the seeded Default")
        XCTAssertTrue(store.projects.first?.isDefaultProject ?? false)

        let didDelete = store.delete(id: defaultID)
        XCTAssertFalse(didDelete, "delete must refuse the seeded Default project")
        XCTAssertEqual(store.projects.count, 1)
        XCTAssertEqual(store.currentProjectID, defaultID,
                       "current project must remain pointed at Default")
        // The hidden metadata dir + project.json must still exist on disk.
        let dir = store.projectDirectory(for: defaultID, in: workspace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("project.json").path))
    }

    func testDeleteAllowsNonDefaultProject() {
        let project = store.create(name: "Side")!
        XCTAssertFalse(project.isDefaultProject)
        XCTAssertTrue(store.delete(id: project.id), "non-Default project deletes normally")
        XCTAssertFalse(store.projects.contains(where: { $0.id == project.id }))
    }

    // MARK: - Visible directory excludes Credentials/

    func testVisibleDirectoryIsNilForCredentialsScopedProject() throws {
        // Forge an on-disk project record pointing at `Credentials/exfil`.
        // This is the "legacy project.json predates the guard" scenario the
        // fix calls out — we exercise it by writing the JSON directly,
        // bypassing `create()` (which also runs the same guard).
        let forgedID = UUID()
        let forgedDir = store.projectDirectory(for: forgedID, in: workspace)
        try FileManager.default.createDirectory(at: forgedDir,
                                                withIntermediateDirectories: true)
        let project = Project(id: forgedID,
                              name: "Forged",
                              folderPath: "Credentials/exfil",
                              summary: "tries to read credentials")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(project)
        try data.write(to: forgedDir.appendingPathComponent("project.json"),
                       options: [.atomic])

        // Rebind to pick up the forged project from disk.
        let reload = ProjectStore()
        reload.bind(to: workspace)
        XCTAssertTrue(reload.projects.contains(where: { $0.id == forgedID }),
                      "forged project record must be visible — we're testing the credentials guard, not the loader")

        let visibleDir = reload.visibleDirectory(for: forgedID, in: workspace)
        XCTAssertNil(visibleDir,
                     "visibleDirectory must refuse a project whose folderPath points inside Credentials/")
    }

    func testVisibleDirectoryForDefaultProjectIsWorkspaceRoot() {
        let defaultID = store.currentProjectID!
        let visible = store.visibleDirectory(for: defaultID, in: workspace)
        XCTAssertEqual(visible, workspace.rootURL,
                       "default project (empty folderPath) maps to workspace root")
    }

    func testVisibleDirectoryForRegularProjectResolvesUnderProjectsFolder() {
        let project = store.create(name: "Regular project")!
        let visible = store.visibleDirectory(for: project.id, in: workspace)
        XCTAssertNotNil(visible)
        XCTAssertTrue(visible!.path.hasSuffix("Projects/regular-project"),
                      "visible folder for a non-Default project lands under Projects/<slug>")
        XCTAssertTrue(FileManager.default.fileExists(atPath: visible!.path),
                      "ensureVisibleFolderExists must have created the folder")
    }
}
