import XCTest
@testable import Biscuits

final class SharedProgressTrackerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    func testAnnounceSnapshotOrderingAndConflicts() async {
        let tracker = SharedProgressTracker(workspaceRoot: tempDir)
        let olderID = UUID()
        let newerID = UUID()
        let now = Date()

        await tracker.announce(
            sessionID: olderID,
            block: makeBlock(
                sessionID: olderID,
                title: "Older",
                files: [
                    .init(path: "Sources/Shared.swift", intent: "edit", task: "touch shared file")
                ],
                lastUpdate: now.addingTimeInterval(-10)
            )
        )
        await tracker.announce(
            sessionID: newerID,
            block: makeBlock(
                sessionID: newerID,
                title: "Newer",
                files: [
                    .init(path: "Sources/Other.swift", intent: "edit", task: "touch other file")
                ],
                lastUpdate: now
            )
        )

        let snapshot = await tracker.snapshot()
        XCTAssertEqual(snapshot.map(\.sessionID), [newerID, olderID])

        let conflicts = await tracker.conflictingClaims(for: "Sources/Shared.swift", excluding: newerID)
        XCTAssertEqual(conflicts.map(\.sessionID), [olderID])
        let selfConflicts = await tracker.conflictingClaims(for: "Sources/Shared.swift", excluding: olderID)
        XCTAssertTrue(selfConflicts.isEmpty)
    }

    func testMarkCompleteIsIdempotentAndCapsAppendedNotes() async {
        let tracker = SharedProgressTracker(workspaceRoot: tempDir)
        let sessionID = UUID()
        await tracker.announce(
            sessionID: sessionID,
            block: makeBlock(
                sessionID: sessionID,
                files: [
                    .init(path: "Tests/FooTests.swift", intent: "create", task: "add tests", summary: "initial")
                ]
            )
        )

        let firstCompletion = await tracker.markComplete(sessionID: sessionID, path: "Tests/FooTests.swift", note: "done")
        XCTAssertTrue(firstCompletion)
        let firstClaim = await tracker.snapshot().first!.files.first!
        XCTAssertNotNil(firstClaim.completedAt)
        XCTAssertTrue(firstClaim.summary.contains("initial"))
        XCTAssertTrue(firstClaim.summary.contains("done"))

        let longNote = String(repeating: "x", count: SharedProgressTracker.claimSummaryCap) + "latest-note"
        let repeatedCompletion = await tracker.markComplete(sessionID: sessionID, path: "Tests/FooTests.swift", note: longNote)
        XCTAssertTrue(repeatedCompletion)
        let updatedClaim = await tracker.snapshot().first!.files.first!
        XCTAssertEqual(updatedClaim.completedAt, firstClaim.completedAt, "repeated completion should not rewrite the timestamp")
        XCTAssertLessThanOrEqual(updatedClaim.summary.count, SharedProgressTracker.claimSummaryCap)
        XCTAssertTrue(updatedClaim.summary.contains("latest-note"))
    }

    func testMarkAllClaimsCompleteOnlyBackfillsSelectedOpenPaths() async {
        let tracker = SharedProgressTracker(workspaceRoot: tempDir)
        let sessionID = UUID()
        let existingCompletion = Date(timeIntervalSince1970: 1_700_000_000)

        await tracker.announce(
            sessionID: sessionID,
            block: makeBlock(
                sessionID: sessionID,
                files: [
                    .init(path: "Sources/A.swift", intent: "edit", task: "finish A"),
                    .init(path: "Sources/B.swift", intent: "edit", task: "finish B"),
                    .init(path: "Sources/C.swift", intent: "edit", task: "already done", completedAt: existingCompletion)
                ]
            )
        )

        let openPaths = await tracker.openClaimPaths(sessionID: sessionID)
        XCTAssertEqual(openPaths, ["Sources/A.swift", "Sources/B.swift"])

        let updated = await tracker.markAllClaimsComplete(sessionID: sessionID, onlyPaths: ["Sources/A.swift"])
        XCTAssertEqual(updated, 1)

        let claimsByPath = Dictionary(
            uniqueKeysWithValues: await tracker.snapshot().first!.files.map { ($0.path, $0) }
        )
        XCTAssertNotNil(claimsByPath["Sources/A.swift"]?.completedAt)
        XCTAssertNil(claimsByPath["Sources/B.swift"]?.completedAt)
        XCTAssertEqual(claimsByPath["Sources/C.swift"]?.completedAt, existingCompletion)
    }

    func testDebouncedFlushRendersProgressMarkdown() async throws {
        let tracker = SharedProgressTracker(workspaceRoot: tempDir)
        let sessionID = UUID()
        await tracker.announce(
            sessionID: sessionID,
            block: makeBlock(
                sessionID: sessionID,
                title: "",
                status: .running,
                files: [
                    .init(path: "Sources/Tracked.swift", intent: "edit", task: "", summary: "fallback summary")
                ],
                currentTask: "Review progress",
                progressFraction: 1.25,
                progressLabel: "Almost there"
            )
        )

        let progressURL = tempDir
            .appendingPathComponent(".biscuits", isDirectory: true)
            .appendingPathComponent("multi-session", isDirectory: true)
            .appendingPathComponent("progress.md", isDirectory: false)
        let markdown = try await waitForTextFile(at: progressURL)

        XCTAssertTrue(markdown.contains("# Multi-Session Progress"))
        XCTAssertTrue(markdown.contains("## Session \(String(sessionID.uuidString.prefix(6)))"))
        XCTAssertTrue(markdown.contains("(untitled)"))
        XCTAssertTrue(markdown.contains("progress: Almost there (100%)"))
        XCTAssertTrue(markdown.contains("_current task: Review progress_"))
        XCTAssertTrue(markdown.contains("- Working on: fallback summary"))
        XCTAssertTrue(markdown.contains("  - File: Sources/Tracked.swift"))
        XCTAssertTrue(markdown.contains("  - Completed: (in progress)"))
        XCTAssertTrue(markdown.contains("  - Intent: edit"))
    }

    private func makeBlock(
        sessionID: UUID,
        title: String = "Session",
        status: MultiSessionStatus = .running,
        files: [SharedProgressTracker.Claim],
        currentTask: String? = nil,
        progressFraction: Double = 0.25,
        progressLabel: String = "Working",
        lastUpdate: Date = Date()
    ) -> SharedProgressTracker.SessionProgressBlock {
        SharedProgressTracker.SessionProgressBlock(
            sessionID: sessionID,
            title: title,
            status: status,
            files: files,
            currentTask: currentTask,
            progressFraction: progressFraction,
            progressLabel: progressLabel,
            lastUpdate: lastUpdate
        )
    }

    private func waitForTextFile(at url: URL) async throws -> String {
        for _ in 0..<20 {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                return text
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Timed out waiting for \(url.path)")
        return ""
    }
}
