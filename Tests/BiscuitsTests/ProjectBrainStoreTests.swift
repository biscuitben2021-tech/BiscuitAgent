import XCTest
@testable import Biscuits

/// Tests for `ProjectBrainStore` — per-project brain + handoff persistence,
/// visible project files, and prompt-injection blocks.
@MainActor
final class ProjectBrainStoreTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var projectStore: ProjectStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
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

    // MARK: - Empty / unbound

    func testLoadBrainReturnsEmptyForUnknownProject() {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        XCTAssertEqual(store.loadBrain(for: UUID()), "",
                       "missing project should return empty, not crash")
    }

    func testPromptBlockIsNilForEmptyBrain() {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        XCTAssertNil(store.promptBlock(for: projectStore.currentProjectID!),
                     "empty brain must not inject anything")
    }

    // MARK: - Seed + read/write

    func testSeedIfMissingWritesBrainMirrorAndVisibleHandoffTemplate() throws {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!

        store.seedIfMissing(for: projectID)

        let brainURL = store.brainURL(for: projectID)!
        let brainMirrorURL = store.brainMirrorURL(for: projectID)!
        let handoffURL = store.handoffURL(for: projectID)!
        let hiddenHandoffURL = projectStore.projectDirectory(for: projectID, in: workspace)
            .appendingPathComponent("HANDOFF.md")
        for url in [brainURL, brainMirrorURL, handoffURL] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "missing \(url.lastPathComponent)")
        }

        XCTAssertEqual(try String(contentsOf: brainURL, encoding: .utf8), ProjectBrainStore.starterTemplate)
        XCTAssertEqual(try String(contentsOf: brainMirrorURL, encoding: .utf8), ProjectBrainStore.starterTemplate)
        XCTAssertEqual(try String(contentsOf: handoffURL, encoding: .utf8), ProjectBrainStore.handoffTemplate)
        XCTAssertNil(store.handoffMirrorURL(for: projectID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hiddenHandoffURL.path),
                       "handoff.md must live only in the visible project folder")

        // Second seed must NOT overwrite edited content.
        try store.saveBrain("# My edits", for: projectID)
        try store.saveHandoff("# Handoff edits", for: projectID)
        store.seedIfMissing(for: projectID)
        XCTAssertEqual(store.loadBrain(for: projectID), "# My edits")
        XCTAssertEqual(store.loadHandoff(for: projectID), "# Handoff edits")
    }

    func testSaveAndReloadRoundTrip() throws {
        let store1 = ProjectBrainStore(projectStore: projectStore)
        store1.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let body = "# Brain\n\nDo not delete /etc.\n"
        try store1.saveBrain(body, for: projectID)

        let store2 = ProjectBrainStore(projectStore: projectStore)
        store2.bind(to: workspace)
        XCTAssertEqual(store2.loadBrain(for: projectID), body)
        XCTAssertEqual(try String(contentsOf: store2.brainMirrorURL(for: projectID)!, encoding: .utf8), body)
    }

    func testHandoffSaveAndReloadRoundTrip() throws {
        let store1 = ProjectBrainStore(projectStore: projectStore)
        store1.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let body = "# Handoff\n\n- Next: run tests.\n"
        try store1.saveHandoff(body, for: projectID)

        let store2 = ProjectBrainStore(projectStore: projectStore)
        store2.bind(to: workspace)
        XCTAssertEqual(store2.loadHandoff(for: projectID), body)
        XCTAssertEqual(try String(contentsOf: store2.handoffURL(for: projectID)!, encoding: .utf8), body)
        XCTAssertNil(store2.handoffMirrorURL(for: projectID))
    }

    func testAppendHandoffUpdatesSectionAndLastUpdatedMarker() throws {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        store.seedIfMissing(for: projectID)
        let now = ISO8601DateFormatter().date(from: "2026-05-17T12:00:00Z")!

        let result = try store.appendHandoff(
            section: "changes",
            entry: "Added handoff_append for project checkpoints.",
            for: projectID,
            now: now
        )

        XCTAssertEqual(result.section, "Changes made")
        let body = store.loadHandoff(for: projectID)
        XCTAssertTrue(body.contains("- Last updated: 2026-05-17"))
        XCTAssertTrue(body.contains("## Changes made"))
        XCTAssertTrue(body.contains("- Added handoff_append for project checkpoints."))
        XCTAssertFalse(body.contains("- (Files, features, fixes, or decisions completed)"))
        XCTAssertEqual(try String(contentsOf: store.handoffURL(for: projectID)!, encoding: .utf8), body)
    }

    func testLegacyHiddenHandoffMigratesToVisibleProjectFileAndIsRemoved() throws {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let hiddenHandoffURL = projectStore.projectDirectory(for: projectID, in: workspace)
            .appendingPathComponent("HANDOFF.md")
        try FileManager.default.createDirectory(
            at: hiddenHandoffURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "# Legacy handoff\n\n- Keep this checkpoint.\n".write(
            to: hiddenHandoffURL,
            atomically: true,
            encoding: .utf8
        )

        let body = store.loadHandoff(for: projectID)

        XCTAssertEqual(body, "# Legacy handoff\n\n- Keep this checkpoint.\n")
        XCTAssertEqual(try String(contentsOf: store.handoffURL(for: projectID)!, encoding: .utf8), body)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hiddenHandoffURL.path))
    }

    func testAppendHandoffCreatesMissingSectionStructurally() throws {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        try store.saveHandoff("# Handoff\n\n## Current state\n\n- Status: Draft\n", for: projectID)

        try store.appendHandoff(
            section: "Risks",
            entry: "Need to re-run focused project tests.",
            for: projectID,
            now: ISO8601DateFormatter().date(from: "2026-05-17T12:00:00Z")!
        )

        let body = store.loadHandoff(for: projectID)
        XCTAssertTrue(body.contains("## Risks\n\n- Need to re-run focused project tests."))
        XCTAssertTrue(body.contains("- Last updated: 2026-05-17"))
    }

    func testNewestMirrorWinsAndSyncsCanonical() throws {
        let store1 = ProjectBrainStore(projectStore: projectStore)
        store1.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        try store1.saveBrain("# Canonical", for: projectID)

        let mirror = store1.brainMirrorURL(for: projectID)!
        let mirrorBody = "# Mirror edit"
        try mirrorBody.write(to: mirror, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(120)],
            ofItemAtPath: mirror.path
        )

        let store2 = ProjectBrainStore(projectStore: projectStore)
        store2.bind(to: workspace)
        XCTAssertEqual(store2.loadBrain(for: projectID), mirrorBody)
        XCTAssertEqual(try String(contentsOf: store2.brainURL(for: projectID)!, encoding: .utf8), mirrorBody)
    }

    // MARK: - Prompt blocks

    func testPromptBlockWrapsBodyAndIsCapped() throws {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!

        try store.saveBrain("hello world", for: projectID)
        let block = store.promptBlock(for: projectID)
        XCTAssertNotNil(block)
        XCTAssertTrue(block!.contains("[BISCUITS.md]"))
        XCTAssertTrue(block!.contains("[End BISCUITS.md]"))
        XCTAssertTrue(block!.contains("hello world"))

        let huge = String(repeating: "A", count: ProjectBrainStore.promptInjectionCap + 100)
        try store.saveBrain(huge, for: projectID)
        let bigBlock = store.promptBlock(for: projectID)!
        XCTAssertTrue(bigBlock.contains("[Truncated"),
                      "block must include truncation marker when body exceeds cap")
        XCTAssertEqual(store.loadBrain(for: projectID).count, huge.count,
                       "on-disk content must NOT be truncated")
    }

    func testProjectContextPromptIncludesBrainAndHandoff() throws {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        try store.saveBrain("# Conventions\n\n- Use spaces, not tabs.", for: projectID)
        try store.saveHandoff("# Handoff\n\n- Next: run tests.", for: projectID)

        let block = store.projectContextPromptBlock(for: projectID)!
        XCTAssertTrue(block.contains("biscuit.md"))
        XCTAssertTrue(block.contains("handoff.md"))
        XCTAssertTrue(block.contains("Use spaces, not tabs."))
        XCTAssertTrue(block.contains("Next: run tests."))
        XCTAssertTrue(block.contains("Never write secrets"))
    }

    func testPromptBlockTrimsWhitespaceOnlyBrain() throws {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        try store.saveBrain("   \n\n\t  \n", for: projectID)
        XCTAssertNil(store.promptBlock(for: projectID),
                     "whitespace-only brain must not inject a block")
    }

    // MARK: - Coordinator + routine integration

    func testCoordinatorBindSeedsDefaultProjectDocs() {
        let coordinator = makeCoordinator()
        coordinator.bind(to: workspace)
        let defaultID = coordinator.projectStore.currentProjectID!
        let store = coordinator.brainStore

        XCTAssertTrue(FileManager.default.fileExists(atPath: store.brainURL(for: defaultID)!.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.brainMirrorURL(for: defaultID)!.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.handoffURL(for: defaultID)!.path))
        XCTAssertNil(store.handoffMirrorURL(for: defaultID))
        let hiddenHandoffURL = coordinator.projectStore.projectDirectory(for: defaultID, in: workspace)
            .appendingPathComponent("HANDOFF.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: hiddenHandoffURL.path))
    }

    func testRoutineRunnerPromptIncludesCombinedProjectContext() throws {
        let coordinator = makeCoordinator()
        coordinator.bind(to: workspace)
        let project = coordinator.projectStore.currentProject!
        try coordinator.brainStore.saveBrain("# Brain\n\n- Prefer focused tests.", for: project.id)
        try coordinator.brainStore.saveHandoff("# Handoff\n\n- Next: verify prompt wiring.", for: project.id)
        let routine = coordinator.routineStore.create(
            projectID: project.id,
            title: "Daily check",
            prompt: "Summarize project status."
        )!

        let prompt = coordinator.runner.buildPrompt(routine: routine, project: project)
        XCTAssertTrue(prompt.contains("Project context - biscuit.md + handoff.md"))
        XCTAssertTrue(prompt.contains("Prefer focused tests."))
        XCTAssertTrue(prompt.contains("Next: verify prompt wiring."))
        XCTAssertTrue(prompt.contains("Summarize project status."))
    }

    func testHandoffAppendToolTargetsActiveProject() async throws {
        let settings = BiscuitsSettingsStore()
        let router = AssistantToolRouter(settingsStore: settings)
        let service = AssistantService(settingsStore: settings, toolRouter: router)
        let coordinator = ProjectsCoordinator(assistantService: service, toolRouter: router)
        coordinator.bind(to: workspace)
        let projectID = coordinator.projectStore.currentProjectID!

        XCTAssertTrue(router.allToolNames().contains("handoff_append"))

        router.beginTurnProject(projectID)
        defer { router.endTurnProject() }
        let result = await router.execute(ToolCall(
            name: "handoff_append",
            arguments: [
                "section": .string("what to do next"),
                "entry": .string("Run ProjectBrainStoreTests after the checkpoint API lands.")
            ]
        ))

        XCTAssertFalse(result.isError, result.content)
        let body = coordinator.brainStore.loadHandoff(for: projectID)
        XCTAssertTrue(body.contains("## What to do next"))
        XCTAssertTrue(body.contains("- Run ProjectBrainStoreTests after the checkpoint API lands."))
    }

    func testCoordinatorAutoRecordsProjectToolActivityToHandoff() throws {
        let settings = BiscuitsSettingsStore()
        let router = AssistantToolRouter(settingsStore: settings)
        let service = AssistantService(settingsStore: settings, toolRouter: router)
        let coordinator = ProjectsCoordinator(assistantService: service, toolRouter: router)
        coordinator.bind(to: workspace)
        let projectID = coordinator.projectStore.currentProjectID!

        service.projectHandoffActivityRecorder?(
            projectID,
            ToolCall(id: "tool-1", name: "files_write", arguments: ["path": .string("secret-ish-path.txt")]),
            ToolResultPayload(toolCallID: "tool-1", content: "raw tool output should not be copied")
        )

        let body = coordinator.brainStore.loadHandoff(for: projectID)
        XCTAssertTrue(body.contains("## Session log"))
        XCTAssertTrue(body.contains("`files_write` completed."))
        XCTAssertFalse(body.contains("raw tool output should not be copied"))
        XCTAssertFalse(body.contains("secret-ish-path.txt"))
    }

    func testCoordinatorAutoRecorderSkipsExplicitHandoffAppendTool() throws {
        let settings = BiscuitsSettingsStore()
        let router = AssistantToolRouter(settingsStore: settings)
        let service = AssistantService(settingsStore: settings, toolRouter: router)
        let coordinator = ProjectsCoordinator(assistantService: service, toolRouter: router)
        coordinator.bind(to: workspace)
        let projectID = coordinator.projectStore.currentProjectID!

        service.projectHandoffActivityRecorder?(
            projectID,
            ToolCall(id: "tool-2", name: "handoff_append", arguments: [:]),
            ToolResultPayload(toolCallID: "tool-2", content: "ok")
        )

        let body = coordinator.brainStore.loadHandoff(for: projectID)
        XCTAssertFalse(body.contains("handoff_append"))
    }

    // MARK: - Workspace re-bind

    func testRebindClearsCacheAcrossWorkspaces() throws {
        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        try store.saveBrain("workspace A brain", for: projectID)
        try store.saveHandoff("workspace A handoff", for: projectID)

        let dirB = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dirB) }
        let workspaceB = WorkspaceHandle._fromProvisionedRoot(dirB)

        store.bind(to: workspaceB)
        XCTAssertEqual(store.loadBrain(for: projectID), "",
                       "rebinding must clear the brain cache for the new workspace")
        XCTAssertEqual(store.loadHandoff(for: projectID), "",
                       "rebinding must clear the handoff cache for the new workspace")
    }

    private func makeCoordinator() -> ProjectsCoordinator {
        let settings = BiscuitsSettingsStore()
        let tracker = SharedProgressTracker(workspaceRoot: workspace.rootURL)
        let multiSession = MultiSessionManager(
            settingsStore: settings,
            progressTracker: tracker,
            makeRouter: { AssistantToolRouter(settingsStore: settings) },
            makeService: { router in
                AssistantService(settingsStore: settings, toolRouter: router)
            }
        )
        let chatVM = ChatViewModel(
            settingsStore: settings,
            eventStore: nil,
            permissionMatrix: PermissionMatrix(),
            goalStack: GoalStack(),
            multiSessionManager: multiSession
        )
        return ProjectsCoordinator(
            assistantService: chatVM.assistantService,
            toolRouter: chatVM.toolRouter
        )
    }
}
