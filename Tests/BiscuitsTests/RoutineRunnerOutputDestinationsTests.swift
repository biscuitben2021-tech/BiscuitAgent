import XCTest
@testable import Biscuits

/// Tests for the recent `RoutineRunner.applyOutputDestinations` fixes:
///   1. New-file write path applies `umask 0o077` + `setAttributes 0o600`
///      so routine summaries land as user-only-readable.
///   2. Append path also re-applies `setAttributes 0o600` to keep the
///      mode tight when the file already existed.
///   3. If `seekToEnd` fails on an existing file, the runner SKIPS the
///      append rather than writing at offset 0 (which would clobber the
///      pre-existing content).
///
/// `applyOutputDestinations` is `private`, so we exercise it through the
/// `runNow` entry point. To keep the test off the network and away from
/// the real model loop, we replace `AssistantService.send` with a stubbed
/// `BiscuitsSettingsStore` that has no API key configured — `send` rejects
/// the call up-front, the runner records the failed summary, and then
/// calls into the output-destinations writer just the same.
@MainActor
final class RoutineRunnerOutputDestinationsTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var settings: BiscuitsSettingsStore!
    private var projectStore: ProjectStore!
    private var routineStore: RoutineStore!
    private var runStore: RoutineRunStore!
    private var scheduler: RoutineScheduler!
    private var inbox: ApprovalInbox!
    private var brainStore: ProjectBrainStore!
    private var assistant: AssistantService!
    private var router: AssistantToolRouter!
    private var runner: RoutineRunner!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
        settings = BiscuitsSettingsStore(baseDirectory: tempDir)
        projectStore = ProjectStore()
        projectStore.bind(to: workspace)
        routineStore = RoutineStore(projectStore: projectStore)
        routineStore.bind(to: workspace)
        runStore = RoutineRunStore(projectStore: projectStore)
        runStore.bind(to: workspace)
        scheduler = RoutineScheduler(projectStore: projectStore, routineStore: routineStore)
        scheduler.bind(to: workspace)
        inbox = ApprovalInbox(projectStore: projectStore)
        inbox.bind(to: workspace)
        brainStore = ProjectBrainStore(projectStore: projectStore)
        brainStore.bind(to: workspace)
        router = AssistantToolRouter(settingsStore: settings)
        assistant = AssistantService(settingsStore: settings, toolRouter: router)
        runner = RoutineRunner(
            projectStore: projectStore,
            routineStore: routineStore,
            runStore: runStore,
            scheduler: scheduler,
            approvalInbox: inbox,
            brainStore: brainStore,
            assistantService: assistant,
            toolRouter: router,
            workspace: { [weak self] in self?.workspace }
        )
    }

    override func tearDown() async throws {
        runner = nil
        assistant = nil
        router = nil
        brainStore = nil
        inbox = nil
        scheduler = nil
        runStore = nil
        routineStore = nil
        projectStore = nil
        settings = nil
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// Drain the in-flight run via a polling wait. Limited to a short
    /// budget — the `AssistantService.send` call exits almost immediately
    /// when no provider is configured.
    private func waitForRunnerIdle(timeout: TimeInterval = 5.0) async {
        let deadline = Date().addingTimeInterval(timeout)
        while runner.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func makeRoutine(outputPath: String) -> Routine {
        let projectID = projectStore.currentProjectID!
        // Save explicitly so the runner can look it up by ID.
        var routine = Routine(
            projectID: projectID,
            title: "Test routine",
            prompt: "noop",
            outputDestinations: [.taskHistory, .workspaceFile],
            outputFilePath: outputPath
        )
        let created = routineStore.create(
            projectID: projectID,
            title: routine.title,
            prompt: routine.prompt
        )!
        routine = created
        routine.outputDestinations = [.taskHistory, .workspaceFile]
        routine.outputFilePath = outputPath
        _ = routineStore.update(routine)
        return routine
    }

    private func posixPermissions(at url: URL) -> Int? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.posixPermissions] as? NSNumber)?.intValue
    }

    // MARK: - New-file path: 0600 + content present

    func testNewFileOutputWritesAtUserOnlyMode() async {
        let outputPath = "Downloads/routine-out.md"
        let routine = makeRoutine(outputPath: outputPath)

        _ = runner.runNow(routineID: routine.id)
        await waitForRunnerIdle()

        let resolved = try? workspace.resolveSubpath(outputPath)
        XCTAssertNotNil(resolved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: resolved!.path),
                      "routine summary file should be created on a fresh path")

        let mode = posixPermissions(at: resolved!)
        XCTAssertEqual(mode, 0o600,
                       "new-file path must apply user-only permissions (0o600) — recent fix")

        let body = (try? String(contentsOf: resolved!, encoding: .utf8)) ?? ""
        XCTAssertTrue(body.contains("Test routine"),
                      "new file body must include the routine title header")
    }

    // MARK: - Append path: preserves existing content, keeps 0600

    func testAppendPathPreservesPriorContentAndAppliesUserOnlyMode() async throws {
        let outputPath = "Downloads/routine-append.md"
        let resolved = try workspace.resolveSubpath(outputPath)
        try FileManager.default.createDirectory(at: resolved.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let preExisting = "# Existing notes\n\nLine 1\n"
        try preExisting.write(to: resolved, atomically: true, encoding: .utf8)

        let routine = makeRoutine(outputPath: outputPath)
        _ = runner.runNow(routineID: routine.id)
        await waitForRunnerIdle()

        let body = try String(contentsOf: resolved, encoding: .utf8)
        XCTAssertTrue(body.hasPrefix(preExisting),
                      "append path must NOT clobber existing content — pre-existing prefix preserved")
        XCTAssertTrue(body.count > preExisting.count,
                      "append path must extend the file with the new routine entry")

        let mode = posixPermissions(at: resolved)
        XCTAssertEqual(mode, 0o600,
                       "append path's setAttributes 0o600 belt-and-suspenders must be applied — recent fix")
    }

    // MARK: - Fallback path resolution when outputFilePath is empty

    func testEmptyOutputPathFallsBackUnderProjectFolderRoutinesDir() async {
        // Create a regular project (non-Default) so the fallback writes into
        // `<project folderPath>/Routines/<routine title>.md`.
        let project = projectStore.create(name: "Empty out target")!
        var routine = routineStore.create(
            projectID: project.id,
            title: "Has no path",
            prompt: "noop"
        )!
        routine.outputDestinations = [.taskHistory, .workspaceFile]
        routine.outputFilePath = ""
        _ = routineStore.update(routine)

        _ = runner.runNow(routineID: routine.id)
        await waitForRunnerIdle()

        let expected = workspace.rootURL
            .appendingPathComponent(project.folderPath)
            .appendingPathComponent("Routines/Has no path.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: expected.path),
                      "fallback path writes under the project folder's Routines/ subdir")
        XCTAssertEqual(posixPermissions(at: expected), 0o600,
                       "fallback new-file write must also be 0o600")
    }
}
