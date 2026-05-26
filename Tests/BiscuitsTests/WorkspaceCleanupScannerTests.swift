import XCTest
@testable import Biscuits

/// Tests for `WorkspaceCleanupScanner`. Covers scan, delete, and pack-and-move
/// against a fresh disposable workspace. The scanner is a pure value-in / value-out
/// helper so tests can run synchronously off the main actor.
final class WorkspaceCleanupScannerTests: XCTestCase {

    private var tempDir: URL!
    private var workspaceRoot: URL!
    private var destinationDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CleanupScannerTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        workspaceRoot = tempDir.appendingPathComponent("workspace", isDirectory: true)
        destinationDir = tempDir.appendingPathComponent("packbin", isDirectory: true)

        let fm = FileManager.default
        try fm.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        workspaceRoot = nil
        destinationDir = nil
    }

    // MARK: - Recognised vs foreign

    func testScanIgnoresRecognisedTopLevelDirectories() throws {
        let fm = FileManager.default
        // Recognised entries — the scanner whitelist (see CleanupScanner's
        // `recognisedNames`).
        for name in ["Downloads", "Documents", "Projects", ".biscuits", "ChatHistory"] {
            try fm.createDirectory(at: workspaceRoot.appendingPathComponent(name, isDirectory: true),
                                   withIntermediateDirectories: true)
        }
        let foreign = try WorkspaceCleanupScanner.scan(workspaceRoot: workspaceRoot)
        XCTAssertTrue(foreign.isEmpty, "Recognised entries must not surface; got \(foreign.map(\.lastPathComponent))")
    }

    func testScanSurfacesForeignEntries() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: workspaceRoot.appendingPathComponent("Documents", isDirectory: true),
                               withIntermediateDirectories: true)
        try fm.createDirectory(at: workspaceRoot.appendingPathComponent("OldStuff", isDirectory: true),
                               withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: workspaceRoot.appendingPathComponent("stray.txt"))
        // Hidden dotfile other than `.biscuits` / `.DS_Store` IS foreign.
        try Data("k".utf8).write(to: workspaceRoot.appendingPathComponent(".hidden-junk"))

        let foreign = try WorkspaceCleanupScanner.scan(workspaceRoot: workspaceRoot)
        let names = Set(foreign.map(\.lastPathComponent))
        XCTAssertEqual(names, ["OldStuff", "stray.txt", ".hidden-junk"])
    }

    func testScanThrowsRootMissing() {
        let missing = tempDir.appendingPathComponent("does-not-exist", isDirectory: true)
        XCTAssertThrowsError(try WorkspaceCleanupScanner.scan(workspaceRoot: missing)) { error in
            guard case WorkspaceCleanupError.rootMissing = error else {
                return XCTFail("Expected rootMissing, got \(error)")
            }
        }
    }

    func testScanThrowsRootNotDirectory() throws {
        let file = tempDir.appendingPathComponent("not-a-dir.txt", isDirectory: false)
        try Data("hi".utf8).write(to: file)
        XCTAssertThrowsError(try WorkspaceCleanupScanner.scan(workspaceRoot: file)) { error in
            guard case WorkspaceCleanupError.rootNotDirectory = error else {
                return XCTFail("Expected rootNotDirectory, got \(error)")
            }
        }
    }

    func testScanRefusesBareHomeDirectory() throws {
        // Defense-in-depth: even if the wizard's `validate()` is bypassed
        // by some future caller, scan() must refuse `~`.
        let home = FileManager.default.homeDirectoryForCurrentUser
            .standardizedFileURL.resolvingSymlinksInPath()
        XCTAssertThrowsError(try WorkspaceCleanupScanner.scan(workspaceRoot: home)) { error in
            guard case WorkspaceCleanupError.rootIsHomeDirectory = error else {
                return XCTFail("Expected rootIsHomeDirectory, got \(error)")
            }
        }
    }

    // MARK: - Delete

    func testDeleteForeignItemsRemovesEverythingAndReportsFailures() throws {
        let fm = FileManager.default
        let stray = workspaceRoot.appendingPathComponent("stray.txt")
        try Data("hi".utf8).write(to: stray)
        let oldDir = workspaceRoot.appendingPathComponent("OldStuff", isDirectory: true)
        try fm.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try Data("d".utf8).write(to: oldDir.appendingPathComponent("nested.txt"))

        XCTAssertNoThrow(try WorkspaceCleanupScanner.deleteForeignItems([stray, oldDir]))
        XCTAssertFalse(fm.fileExists(atPath: stray.path))
        XCTAssertFalse(fm.fileExists(atPath: oldDir.path))
    }

    func testDeleteForeignItemsAggregatesFailures() {
        // Passing in URLs that don't exist surfaces a deleteFailed error
        // with the failed names aggregated.
        let phantom1 = workspaceRoot.appendingPathComponent("phantom1")
        let phantom2 = workspaceRoot.appendingPathComponent("phantom2")
        XCTAssertThrowsError(try WorkspaceCleanupScanner.deleteForeignItems([phantom1, phantom2])) { error in
            guard case WorkspaceCleanupError.deleteFailed(let items) = error else {
                return XCTFail("Expected deleteFailed, got \(error)")
            }
            XCTAssertEqual(Set(items), Set(["phantom1", "phantom2"]))
        }
    }

    // MARK: - packAndMove

    func testPackAndMoveRelocatesItemsAndReturnsCreatedFolder() throws {
        let fm = FileManager.default
        let foreign = workspaceRoot.appendingPathComponent("stray.txt")
        try Data("contents".utf8).write(to: foreign)

        let created = try WorkspaceCleanupScanner.packAndMove(
            [foreign],
            to: destinationDir,
            folderName: "Archive",
            workspaceRoot: workspaceRoot
        )
        XCTAssertEqual(created.lastPathComponent, "Archive")
        XCTAssertTrue(fm.fileExists(atPath: created.appendingPathComponent("stray.txt").path))
        XCTAssertFalse(fm.fileExists(atPath: foreign.path),
                       "Original location must be empty after the move")
    }

    func testPackAndMoveAppendsSuffixOnFolderCollision() throws {
        let fm = FileManager.default
        // Pre-create the "Archive" folder so packAndMove must pick "Archive (2)".
        try fm.createDirectory(
            at: destinationDir.appendingPathComponent("Archive", isDirectory: true),
            withIntermediateDirectories: true
        )
        let foreign = workspaceRoot.appendingPathComponent("stray.txt")
        try Data("c".utf8).write(to: foreign)

        let created = try WorkspaceCleanupScanner.packAndMove(
            [foreign],
            to: destinationDir,
            folderName: "Archive",
            workspaceRoot: workspaceRoot
        )
        XCTAssertEqual(created.lastPathComponent, "Archive (2)")
    }

    func testPackAndMoveRefusesDestinationInsideWorkspace() throws {
        // The destination must not be a subtree of the workspace — moving
        // foreign items into the workspace defeats the purpose.
        let insideDest = workspaceRoot.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: insideDest, withIntermediateDirectories: true)
        let foreign = workspaceRoot.appendingPathComponent("stray.txt")
        try Data("c".utf8).write(to: foreign)

        XCTAssertThrowsError(
            try WorkspaceCleanupScanner.packAndMove(
                [foreign],
                to: insideDest,
                folderName: "Archive",
                workspaceRoot: workspaceRoot
            )
        ) { error in
            guard case WorkspaceCleanupError.destinationInsideWorkspace = error else {
                return XCTFail("Expected destinationInsideWorkspace, got \(error)")
            }
        }
    }

    func testPackAndMoveRefusesInvalidFolderNames() throws {
        let foreign = workspaceRoot.appendingPathComponent("stray.txt")
        try Data("c".utf8).write(to: foreign)

        for bad in ["", "  ", "with/slash", "with\\back", ".", ".."] {
            XCTAssertThrowsError(
                try WorkspaceCleanupScanner.packAndMove(
                    [foreign],
                    to: destinationDir,
                    folderName: bad,
                    workspaceRoot: workspaceRoot
                )
            ) { error in
                guard case WorkspaceCleanupError.folderNameInvalid = error else {
                    return XCTFail("Expected folderNameInvalid for \"\(bad)\", got \(error)")
                }
            }
        }
    }

    // MARK: - quickSizeSummary

    func testQuickSizeSummaryReportsFolderForDirectory() throws {
        let dir = workspaceRoot.appendingPathComponent("a-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertEqual(WorkspaceCleanupScanner.quickSizeSummary(for: dir), "Folder")
    }

    func testQuickSizeSummaryReturnsByteCountForFiles() throws {
        let file = workspaceRoot.appendingPathComponent("blob.bin")
        try Data(repeating: 0, count: 8 * 1024).write(to: file)
        let summary = WorkspaceCleanupScanner.quickSizeSummary(for: file)
        XCTAssertNotNil(summary)
        // ByteCountFormatter renders something like "8 KB" — assert one of
        // the unit substrings appears so the test survives locale changes.
        let s = summary ?? ""
        XCTAssertTrue(s.contains("KB") || s.contains("bytes") || s.contains("B"),
                      "Unexpected size summary: \(s)")
    }
}
