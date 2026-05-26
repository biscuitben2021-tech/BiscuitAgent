import XCTest
@testable import Biscuits

/// Tests for the approval-side of the Projects feature:
///   - `ApprovalRiskClassifier` — pure mapping from tool name to risk tier.
///   - `ApprovalInbox` — submit/resolve flow + persistence so a parked
///     scheduled run can be resumed across launches.
@MainActor
final class ApprovalRiskAndInboxTests: XCTestCase {

    // MARK: - Risk classifier

    func testFileEditClassification() {
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "files_write"), .fileEdit)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "files_delete"), .fileEdit)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "notes_create"), .fileEdit)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "code_edit"), .fileEdit)
    }

    func testTerminalClassification() {
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "terminal_run"), .terminal)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "ssh_run"), .terminal)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "python_act"), .terminal)
    }

    func testExternalSendClassification() {
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "email_send"), .externalSend)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "slack_send"), .externalSend)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "place_order"), .externalSend)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "ide_git_push"), .externalSend)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "network_send_message"), .externalSend)
    }

    func testCredentialClassification() {
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "credentials_read"), .credential)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "credentials_write"), .credential)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "history_read"), .credential)
    }

    func testOtherFallback() {
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "lsp_rename"), .other)
        XCTAssertEqual(ApprovalRiskClassifier.risk(for: "audio_transcribe"), .other)
    }

    func testSummarizeIncludesPathOrCommand() {
        let summary1 = ApprovalRiskClassifier.summarize(
            toolName: "files_write",
            arguments: ["path": .string("Documents/foo.md")]
        )
        XCTAssertTrue(summary1.contains("files_write"))
        XCTAssertTrue(summary1.contains("Documents/foo.md"))

        let summary2 = ApprovalRiskClassifier.summarize(
            toolName: "terminal_run",
            arguments: ["command": .string("rm -rf /")]
        )
        XCTAssertTrue(summary2.contains("rm -rf /"))
    }

    func testSummarizeFallsBackWhenNoUsefulArguments() {
        let summary = ApprovalRiskClassifier.summarize(
            toolName: "audio_transcribe",
            arguments: [:]
        )
        XCTAssertEqual(summary, "Run audio_transcribe")
    }

    // MARK: - ApprovalInbox

    private func makeWorkspace() throws -> (URL, WorkspaceHandle, ProjectStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let workspace = WorkspaceHandle._fromProvisionedRoot(dir)
        let store = ProjectStore()
        store.bind(to: workspace)
        return (dir, workspace, store)
    }

    func testInboxResolveAfterSubmitResumesContinuation() async throws {
        let (dir, workspace, projectStore) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = ApprovalInbox(projectStore: projectStore)
        inbox.bind(to: workspace)

        let projectID = projectStore.currentProjectID!
        let request = ApprovalRequest(
            runID: UUID(),
            routineID: UUID(),
            projectID: projectID,
            summary: "Edit foo",
            risk: .fileEdit,
            trigger: .manual
        )
        // Kick off the submit; resolve will resume the continuation. Use
        // a short timeout so a regression doesn't hang the test runner.
        let resultTask = Task { await inbox.submit(request) }
        try await Task.sleep(nanoseconds: 50_000_000) // 50ms — let submit register
        XCTAssertEqual(inbox.pending.count, 1)

        inbox.resolve(requestID: request.id, decision: .approve)
        let decision = await resultTask.value
        XCTAssertEqual(decision, .approve)
        XCTAssertEqual(inbox.pending.count, 0, "resolve must remove from pending list")
    }

    func testInboxPersistenceAcrossReload() async throws {
        let (dir, workspace, projectStore) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox1 = ApprovalInbox(projectStore: projectStore)
        inbox1.bind(to: workspace)
        let projectID = projectStore.currentProjectID!
        let request = ApprovalRequest(
            runID: UUID(),
            routineID: UUID(),
            projectID: projectID,
            summary: "Persist test",
            risk: .terminal,
            trigger: .schedule(id: UUID())
        )
        // Submit the request without awaiting — we just want the on-disk
        // record to materialize. Capture the task so it doesn't leak past
        // the test scope.
        let pending = Task { await inbox1.submit(request) }
        // Give submit() a chance to write the disk record before reload.
        let waitStart = Date()
        while inbox1.pending.isEmpty && Date().timeIntervalSince(waitStart) < 1.0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(inbox1.pending.count, 1)

        // New inbox reads from disk — request should reappear (without a
        // live continuation).
        let inbox2 = ApprovalInbox(projectStore: projectStore)
        inbox2.bind(to: workspace)
        XCTAssertEqual(inbox2.pending.count, 1)
        XCTAssertEqual(inbox2.pending.first?.summary, "Persist test")

        // Cancel the parked submit on the original inbox so the test
        // doesn't deadlock.
        inbox1.resolve(requestID: request.id, decision: .deny)
        _ = await pending.value
    }

    // MARK: - Run trigger encoding

    func testRunTriggerCodableRoundTrip() throws {
        let scheduleID = UUID()
        let triggers: [RunTrigger] = [.manual, .schedule(id: scheduleID)]
        for original in triggers {
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(RunTrigger.self, from: data)
            XCTAssertEqual(decoded, original)
        }
    }
}
