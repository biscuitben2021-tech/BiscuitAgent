import XCTest
@testable import Biscuits

@MainActor
final class ProjectDeletePreviewTests: XCTestCase {
    private var tempDir: URL!
    private var workspace: WorkspaceHandle!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
    }

    override func tearDown() async throws {
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    func testDeletePreviewCountsProjectScopedSurfaceAndContextFiles() throws {
        let settings = BiscuitsSettingsStore()
        let router = AssistantToolRouter(settingsStore: settings)
        let service = AssistantService(settingsStore: settings, toolRouter: router)
        let coordinator = ProjectsCoordinator(assistantService: service, toolRouter: router)
        coordinator.bind(to: workspace)

        let project = coordinator.projectStore.create(name: "Delete Preview")!
        let routineA = coordinator.routineStore.create(projectID: project.id, title: "Morning", prompt: "Run")!
        let routineB = coordinator.routineStore.create(projectID: project.id, title: "Evening", prompt: "Run")!
        _ = coordinator.scheduler.create(
            routineID: routineA.id,
            projectID: project.id,
            cadence: .daily(hour: 9, minute: 0)
        )
        _ = coordinator.runStore.enqueue(routineID: routineB.id, projectID: project.id, trigger: .manual)

        let brainBody = String(repeating: "A", count: 2_048)
        try coordinator.brainStore.saveBrain(brainBody, for: project.id)
        try coordinator.brainStore.saveHandoff("handoff", for: project.id)
        try writePersistedApproval(projectID: project.id, routineID: routineA.id)

        let preview = try XCTUnwrap(coordinator.deletePreview(for: project.id))
        XCTAssertEqual(preview.scheduleCount, 1)
        XCTAssertEqual(preview.routineCount, 2)
        XCTAssertEqual(preview.pendingApprovalCount, 1)
        XCTAssertEqual(preview.runCount, 1)

        let filesByName = Dictionary(uniqueKeysWithValues: preview.contextFiles.map { ($0.displayName, $0) })
        XCTAssertNotNil(filesByName["BISCUITS.md"])
        XCTAssertNotNil(filesByName["biscuit.md"])
        XCTAssertNotNil(filesByName["handoff.md"])
        XCTAssertEqual(filesByName["BISCUITS.md"]?.sizeBytes, 2_048)
    }

    private func writePersistedApproval(projectID: UUID, routineID: UUID) throws {
        let request = ApprovalRequest(
            runID: UUID(),
            routineID: routineID,
            projectID: projectID,
            summary: "Approve file edit",
            risk: .fileEdit,
            trigger: .manual
        )
        let projectDir = workspace.metadataURL
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(projectID.uuidString, isDirectory: true)
        let approvalsDir = projectDir.appendingPathComponent("approvals", isDirectory: true)
        try FileManager.default.createDirectory(at: approvalsDir, withIntermediateDirectories: true)
        let data = try BiscuitsStorage.makeEncoder(prettyPrinted: true).encode(request)
        try data.write(to: approvalsDir.appendingPathComponent("\(request.id.uuidString).json"))
    }
}
