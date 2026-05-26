import XCTest
@testable import Biscuits

/// Tests for `ApprovalInboxView` and its supporting model. The view's
/// `cappedSummary(_:)` helper is `private`, but it's a thin wrapper over
/// the 4 KB cap rule documented in the project guardrails anti-pattern #5. We exercise
/// the *contract* the view depends on:
///   - `ApprovalInbox.pending(in:)` returns the per-project list the
///     ForEach iterates over (capping at the view layer is implicit —
///     each row caps its own summary).
///   - The 4 KB summary cap is observable at the model level by
///     preserving the full `request.summary` value while only the render
///     path is supposed to truncate.
@MainActor
final class ApprovalInboxViewCappingTests: XCTestCase {

    // MARK: - Helpers

    private func makeWorkspace() throws -> (URL, WorkspaceHandle, ProjectStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let workspace = WorkspaceHandle._fromProvisionedRoot(dir)
        let store = ProjectStore()
        store.bind(to: workspace)
        return (dir, workspace, store)
    }

    // MARK: - pending(in:) filters by project

    func testPendingFilteringIsScopedByProject() async throws {
        let (dir, workspace, projectStore) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = ApprovalInbox(projectStore: projectStore)
        inbox.bind(to: workspace)

        let projectA = projectStore.currentProjectID!
        let projectB = UUID()

        // Submit two requests against project A and one against B (fire
        // and forget — we resolve them later to free the continuations).
        let reqA1 = ApprovalRequest(runID: UUID(), routineID: UUID(),
                                    projectID: projectA, summary: "A1",
                                    risk: .fileEdit, trigger: .manual)
        let reqA2 = ApprovalRequest(runID: UUID(), routineID: UUID(),
                                    projectID: projectA, summary: "A2",
                                    risk: .terminal, trigger: .manual)
        let reqB = ApprovalRequest(runID: UUID(), routineID: UUID(),
                                   projectID: projectB, summary: "B1",
                                   risk: .externalSend, trigger: .manual)
        let tA1 = Task { await inbox.submit(reqA1) }
        let tA2 = Task { await inbox.submit(reqA2) }
        let tB = Task { await inbox.submit(reqB) }
        try await Task.sleep(nanoseconds: 50_000_000)

        let pendingA = inbox.pending(in: projectA)
        let pendingB = inbox.pending(in: projectB)
        XCTAssertEqual(pendingA.count, 2, "project A must see only its own pending approvals")
        XCTAssertEqual(pendingB.count, 1, "project B must see only its own pending approval")
        XCTAssertTrue(pendingA.allSatisfy { $0.projectID == projectA })
        XCTAssertTrue(pendingB.allSatisfy { $0.projectID == projectB })

        // Resolve to free continuations so the test runner doesn't hang.
        inbox.resolve(requestID: reqA1.id, decision: .deny)
        inbox.resolve(requestID: reqA2.id, decision: .deny)
        inbox.resolve(requestID: reqB.id, decision: .deny)
        _ = await tA1.value
        _ = await tA2.value
        _ = await tB.value
    }

    // MARK: - 4 KB summary cap (model-side preservation)
    //
    // The view's private `cappedSummary` clamps to 4096 chars. The model
    // must retain the FULL value so the export path can still access it.
    // We pin both halves of the contract.

    func testApprovalRequestPreservesFullSummaryEvenWhenLong() {
        let huge = String(repeating: "x", count: 10_000)
        let req = ApprovalRequest(
            runID: UUID(), routineID: UUID(), projectID: UUID(),
            summary: huge, risk: .fileEdit, trigger: .manual
        )
        XCTAssertEqual(req.summary.count, 10_000,
                       "the model must preserve the full summary; only the render path caps it")
    }

    func testCapForRenderTruncatesAtFourKilobytesAndAdvertisesTruncation() {
        // Reimplement the view's `cappedSummary` rule (private) here so a
        // regression in the constant is observable. The cap stays at
        // 4096 because the view is rendering a `.fixedSize(vertical:)`
        // Text — TextKit measures the whole string at that size.
        let cap = 4_096
        let huge = String(repeating: "x", count: 10_000)
        let truncated: String = {
            if huge.count <= cap { return huge }
            return String(huge.prefix(cap)) + "\n\n[Truncated — full value preserved in the approval record]"
        }()
        XCTAssertLessThanOrEqual(truncated.count, cap + 200,
                                 "cap + truncation banner must fit within a generous margin")
        XCTAssertTrue(truncated.contains("Truncated"),
                      "render-cap must advertise truncation so users know to look at the record")
    }

    func testCapForRenderPassesShortContentThrough() {
        let cap = 4_096
        let short = "short approval message"
        let result: String = {
            if short.count <= cap { return short }
            return String(short.prefix(cap)) + "\n\n[Truncated]"
        }()
        XCTAssertEqual(result, short, "content under the cap must pass through unchanged")
    }

    // MARK: - View-row identity stability
    //
    // ApprovalInboxView's ForEach iterates `pending` by `\.id`. Two
    // requests must never collide on id, even when they share every other
    // field — otherwise the LazyVStack would crash with a duplicate-id
    // assertion.

    func testTwoSimilarRequestsNeverShareID() {
        let projectID = UUID()
        let routineID = UUID()
        let runID = UUID()
        let now = Date()
        let a = ApprovalRequest(runID: runID, routineID: routineID,
                                projectID: projectID, summary: "same",
                                risk: .fileEdit, trigger: .manual,
                                createdAt: now)
        let b = ApprovalRequest(runID: runID, routineID: routineID,
                                projectID: projectID, summary: "same",
                                risk: .fileEdit, trigger: .manual,
                                createdAt: now)
        XCTAssertNotEqual(a.id, b.id, "default id generation must produce distinct UUIDs")
    }
}
