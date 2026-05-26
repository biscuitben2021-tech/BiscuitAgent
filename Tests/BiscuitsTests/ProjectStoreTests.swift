import XCTest
@testable import Biscuits

/// Tests for `ProjectStore` — the per-workspace persistence layer that owns
/// the list of projects, the current-selection pointer, and the on-disk
/// layout (`.biscuits/projects/<projectID>/project.json`).
///
/// Every test uses a fresh temp directory for the workspace so the real
/// user's `~/Library` is never touched.
@MainActor
final class ProjectStoreTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
    }

    override func tearDown() async throws {
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Bootstrap

    func testBindSeedsDefaultProjectWhenEmpty() {
        let store = ProjectStore()
        store.bind(to: workspace)
        XCTAssertEqual(store.projects.count, 1, "bind should seed default project on empty workspace")
        XCTAssertEqual(store.projects.first?.name, "Default")
        XCTAssertNotNil(store.currentProjectID)
        XCTAssertEqual(store.currentProjectID, store.projects.first?.id)
    }

    func testBindIsIdempotentOnSameWorkspace() {
        let store = ProjectStore()
        store.bind(to: workspace)
        let originalID = store.projects.first!.id

        store.bind(to: workspace)
        XCTAssertEqual(store.projects.count, 1, "rebinding the same workspace must not duplicate the default")
        XCTAssertEqual(store.projects.first!.id, originalID, "same default project ID across rebinds")
    }

    // MARK: - CRUD

    func testCreateProjectPersistsAndAppears() {
        let store = ProjectStore()
        store.bind(to: workspace)

        let created = store.create(name: "Side projects", folderPath: "Documents/side")
        XCTAssertNotNil(created)
        XCTAssertEqual(store.projects.count, 2)
        XCTAssertTrue(store.projects.contains { $0.name == "Side projects" })

        // Project file lives at the documented path.
        let dir = store.projectDirectory(for: created!.id, in: workspace)
        let projectFile = dir.appendingPathComponent("project.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: projectFile.path))
    }

    func testCreateProjectWithoutFolderGetsUniqueVisibleFolder() {
        let store = ProjectStore()
        store.bind(to: workspace)

        let first = store.create(name: "Side Project")!
        let second = store.create(name: "Side Project")!

        XCTAssertEqual(first.folderPath, "Projects/side-project")
        XCTAssertEqual(second.folderPath, "Projects/side-project-2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.projectsURL.appendingPathComponent("side-project").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.projectsURL.appendingPathComponent("side-project-2").path))
    }

    func testUpdatePersistsAndKeepsID() {
        let store = ProjectStore()
        store.bind(to: workspace)
        var project = store.create(name: "Foo")!
        project.summary = "Updated summary"
        XCTAssertTrue(store.update(project))

        // Round-trip through a fresh store reading from disk.
        let reload = ProjectStore()
        reload.bind(to: workspace)
        let reloaded = reload.projects.first(where: { $0.id == project.id })
        XCTAssertNotNil(reloaded)
        XCTAssertEqual(reloaded?.summary, "Updated summary")
    }

    func testDeleteRemovesFromDiskAndReassignsCurrent() {
        let store = ProjectStore()
        store.bind(to: workspace)

        let extra = store.create(name: "Extra")!
        store.selectProject(id: extra.id)
        XCTAssertEqual(store.currentProjectID, extra.id)

        XCTAssertTrue(store.delete(id: extra.id))
        XCTAssertFalse(store.projects.contains(where: { $0.id == extra.id }))
        XCTAssertNotNil(store.currentProjectID, "current must reassign to a remaining project, not nil")
        XCTAssertNotEqual(store.currentProjectID, extra.id)

        // The deleted project's directory is also gone.
        let dir = store.projectDirectory(for: extra.id, in: workspace)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testDeleteRemovesOnlyVisibleProjectContextFilesAndLeavesProjectFolder() throws {
        let store = ProjectStore()
        store.bind(to: workspace)

        let project = store.create(name: "Mirror lifecycle")!
        let brain = ProjectBrainStore(projectStore: store)
        brain.bind(to: workspace)
        try brain.saveBrain("# Project brain", for: project.id)
        try brain.saveHandoff("# Project handoff", for: project.id)

        let visibleDir = store.visibleDirectory(for: project.id, in: workspace)!
        let brainContext = visibleDir.appendingPathComponent("biscuit.md")
        let handoffContext = visibleDir.appendingPathComponent("handoff.md")
        let untouched = visibleDir.appendingPathComponent("notes.md")
        try "keep me".write(to: untouched, atomically: true, encoding: .utf8)

        let hiddenDir = store.projectDirectory(for: project.id, in: workspace)
        XCTAssertTrue(store.delete(id: project.id))

        XCTAssertFalse(FileManager.default.fileExists(atPath: hiddenDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: brainContext.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: handoffContext.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: visibleDir.path),
                      "delete must not remove the visible project folder")
        XCTAssertEqual(try String(contentsOf: untouched, encoding: .utf8), "keep me")
    }

    // MARK: - Selection persistence

    func testCurrentProjectSurvivesReload() {
        let store = ProjectStore()
        store.bind(to: workspace)
        let extra = store.create(name: "Pinned")!
        store.selectProject(id: extra.id)

        let reload = ProjectStore()
        reload.bind(to: workspace)
        XCTAssertEqual(reload.currentProjectID, extra.id)
    }

    // MARK: - Decoder defaults (forward-compat)

    func testProjectApprovalProfileDecodesWithMissingFields() throws {
        // Older JSON missing the `allowAutoRunReadOnly` field must default
        // to true so existing projects don't lose the auto-run-reads flag.
        let json = #"""
        {
            "requireApprovalForFileEdits": true,
            "requireApprovalForTerminal": true,
            "alwaysRequireApprovalForExternalSend": true
        }
        """#
        let profile = try JSONDecoder().decode(ProjectApprovalProfile.self,
                                               from: json.data(using: .utf8)!)
        XCTAssertTrue(profile.requireApprovalForFileEdits)
        XCTAssertTrue(profile.allowAutoRunReadOnly)
    }
}
