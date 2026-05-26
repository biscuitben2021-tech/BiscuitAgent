import XCTest
@testable import Biscuits

/// Tests for the recent `ApprovalInbox.submit` fix:
/// duplicate submit of a request with the same ID must resume the stale
/// continuation with `.cancelRun` (so the prior caller doesn't hang forever),
/// then replace the pending row in place (no duplicate inbox cards).
@MainActor
final class ApprovalInboxDuplicateSubmitTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var projectStore: ProjectStore!
    private var inbox: ApprovalInbox!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
        projectStore = ProjectStore()
        projectStore.bind(to: workspace)
        inbox = ApprovalInbox(projectStore: projectStore)
        inbox.bind(to: workspace)
    }

    override func tearDown() async throws {
        inbox = nil
        projectStore = nil
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Duplicate submit cancels stale continuation

    func testDuplicateSubmitResumesStaleContinuationWithCancelRun() async {
        let projectID = projectStore.currentProjectID!
        let requestID = UUID()
        let first = ApprovalRequest(
            id: requestID,
            runID: UUID(),
            routineID: UUID(),
            projectID: projectID,
            summary: "Edit /tmp/a",
            risk: .fileEdit,
            trigger: .manual
        )
        let second = ApprovalRequest(
            id: requestID, // same ID — this is what triggers the dedupe path
            runID: UUID(),
            routineID: UUID(),
            projectID: projectID,
            summary: "Edit /tmp/b",
            risk: .fileEdit,
            trigger: .manual
        )

        // Park the first submit. We expect it to be resumed with .cancelRun
        // when the duplicate submit fires.
        let firstDecisionTask = Task<RoutineApprovalDecision, Never> {
            await self.inbox.submit(first)
        }

        // Yield so the first submit registers its continuation. The submit
        // path persists to disk + appends to `pending` before awaiting the
        // continuation; one MainActor reschedule cycle is enough.
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(inbox.pending.count, 1, "first submit must enqueue its row")
        XCTAssertEqual(inbox.pending.first?.summary, "Edit /tmp/a")

        // Submit a second request with the SAME id from a different task.
        // The fix path inside `submit` should:
        //   1) resume the first continuation with `.cancelRun`,
        //   2) replace the pending row in place (not append).
        let secondDecisionTask = Task<RoutineApprovalDecision, Never> {
            await self.inbox.submit(second)
        }

        // Wait for the first continuation to be resumed by the dedupe path.
        let firstDecision = await firstDecisionTask.value
        XCTAssertEqual(firstDecision, .cancelRun,
                       "stale continuation must be resumed with .cancelRun so caller doesn't hang")

        // The inbox must contain exactly one row keyed by the shared id,
        // and it must reflect the SECOND request's payload (replaced in place).
        XCTAssertEqual(inbox.pending.count, 1,
                       "duplicate id submit must REPLACE, not append a second row")
        XCTAssertEqual(inbox.pending.first?.id, requestID)
        XCTAssertEqual(inbox.pending.first?.summary, "Edit /tmp/b",
                       "replacement row carries the new request payload")

        // Resolve the live (second) request so secondDecisionTask completes
        // and we don't leak a continuation across the test boundary.
        inbox.resolve(requestID: requestID, decision: .deny)
        let secondDecision = await secondDecisionTask.value
        XCTAssertEqual(secondDecision, .deny)
        XCTAssertTrue(inbox.pending.isEmpty)
    }

    // MARK: - Unbound workspace returns cancelRun immediately

    func testSubmitReturnsCancelRunWhenWorkspaceUnbound() async {
        let unboundInbox = ApprovalInbox(projectStore: projectStore)
        let request = ApprovalRequest(
            runID: UUID(),
            routineID: UUID(),
            projectID: UUID(),
            summary: "Anything",
            risk: .other,
            trigger: .manual
        )
        let decision = await unboundInbox.submit(request)
        XCTAssertEqual(decision, .cancelRun,
                       "unbound workspace must fail safely so the run cannot hang forever")
    }
}
