import XCTest
@testable import Biscuits

/// Tests for `WorkspaceCleanupView` destination-picker logic. The view's
/// `runDestinationPicker()` rejects a destination whose canonical
/// pathComponents start with the workspace root's components — the *exact
/// same* check `WorkspaceCleanupScanner.packAndMove` runs at execution
/// time. We exercise the scanner because the view's helper is private,
/// but the scanner is the load-bearing implementation of the rule.
///
/// Component-prefix is more robust than string-prefix: `/foo/barX` does
/// NOT pass `pathComponents.starts(with: ["/", "foo", "bar"])` even
/// though it would match a naive `hasPrefix("/foo/bar")`. The tests below
/// pin that distinction in place.
final class WorkspaceCleanupViewLogicTests: XCTestCase {

    // MARK: - Setup helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - packAndMove: destination inside workspace rejected

    func testPackAndMoveRejectsDestinationLiterallyInsideWorkspace() throws {
        let workspaceRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: workspaceRoot) }
        // Destination directly under the workspace root must be rejected.
        let dest = workspaceRoot.appendingPathComponent("inside", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        XCTAssertThrowsError(try WorkspaceCleanupScanner.packAndMove(
            [], to: dest, folderName: "Moved", workspaceRoot: workspaceRoot
        )) { error in
            guard case WorkspaceCleanupError.destinationInsideWorkspace(let path)? = error as? WorkspaceCleanupError else {
                return XCTFail("expected destinationInsideWorkspace, got \(error)")
            }
            XCTAssertTrue(path.contains("inside"))
        }
    }

    func testPackAndMoveRejectsDestinationDeepInsideWorkspace() throws {
        let workspaceRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: workspaceRoot) }
        let dest = workspaceRoot
            .appendingPathComponent("a", isDirectory: true)
            .appendingPathComponent("b", isDirectory: true)
            .appendingPathComponent("c", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        XCTAssertThrowsError(try WorkspaceCleanupScanner.packAndMove(
            [], to: dest, folderName: "Moved", workspaceRoot: workspaceRoot
        ))
    }

    // MARK: - packAndMove: pathComponents.starts(with:) precision

    func testPackAndMoveAcceptsSiblingFolderEvenWhenStringPrefixMatches() throws {
        // The classic component-vs-string-prefix bug: `/tmp/foo` is NOT
        // a parent of `/tmp/fooX` even though `"/tmp/fooX".hasPrefix("/tmp/foo")`
        // returns true. The scanner uses `pathComponents.starts(with:)`
        // which correctly rejects that false positive.
        let parent = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: parent) }

        let workspaceRoot = parent.appendingPathComponent("foo", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)

        // Sibling with shared string prefix. This MUST be allowed.
        let siblingDest = parent.appendingPathComponent("fooX", isDirectory: true)
        try FileManager.default.createDirectory(at: siblingDest, withIntermediateDirectories: true)

        // Empty items list — `packAndMove` should reach the destination
        // check, pass it, and then succeed (no items to move). We catch
        // the only acceptable outcomes: either it succeeds, or it fails
        // for a reason OTHER than destinationInsideWorkspace.
        do {
            let createdFolder = try WorkspaceCleanupScanner.packAndMove(
                [], to: siblingDest, folderName: "Moved", workspaceRoot: workspaceRoot
            )
            XCTAssertTrue(createdFolder.path.hasPrefix(siblingDest.path),
                          "createdFolder must live inside the requested destination")
        } catch WorkspaceCleanupError.destinationInsideWorkspace {
            XCTFail("string-prefix false positive: /foo is NOT a parent of /fooX")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    // MARK: - folderName validation

    func testPackAndMoveRejectsEmptyFolderName() throws {
        let parent = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let workspaceRoot = parent.appendingPathComponent("ws", isDirectory: true)
        let dest = parent.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        XCTAssertThrowsError(try WorkspaceCleanupScanner.packAndMove(
            [], to: dest, folderName: "   ", workspaceRoot: workspaceRoot
        )) { error in
            guard case WorkspaceCleanupError.folderNameInvalid? = error as? WorkspaceCleanupError else {
                return XCTFail("expected folderNameInvalid, got \(error)")
            }
        }
    }

    func testPackAndMoveRejectsFolderNameWithSeparator() throws {
        let parent = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let workspaceRoot = parent.appendingPathComponent("ws", isDirectory: true)
        let dest = parent.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        // Forward slash — would let the user escape the chosen destination.
        XCTAssertThrowsError(try WorkspaceCleanupScanner.packAndMove(
            [], to: dest, folderName: "Moved/Escape", workspaceRoot: workspaceRoot
        ))
        // Backslash too — same rationale.
        XCTAssertThrowsError(try WorkspaceCleanupScanner.packAndMove(
            [], to: dest, folderName: "Moved\\Escape", workspaceRoot: workspaceRoot
        ))
    }

    func testPackAndMoveRejectsDotFolderNames() throws {
        let parent = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let workspaceRoot = parent.appendingPathComponent("ws", isDirectory: true)
        let dest = parent.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        for name in [".", ".."] {
            XCTAssertThrowsError(try WorkspaceCleanupScanner.packAndMove(
                [], to: dest, folderName: name, workspaceRoot: workspaceRoot
            ), "folderName \(name) must be refused")
        }
    }

    // MARK: - recognisedNames whitelist

    func testRecognisedNamesContainsCurrentAndLegacyLayout() {
        let names = WorkspaceCleanupScanner.recognisedNames
        // Current layout — never surfaced as foreign.
        XCTAssertTrue(names.contains("Downloads"))
        XCTAssertTrue(names.contains("Documents"))
        XCTAssertTrue(names.contains("Projects"))
        XCTAssertTrue(names.contains(".biscuits"))
        // Legacy — kept whitelisted so migration runs before the cleanup
        // wizard pops.
        XCTAssertTrue(names.contains("ChatHistory"))
        XCTAssertTrue(names.contains("Skills"))
        XCTAssertTrue(names.contains("Files"))
        XCTAssertTrue(names.contains("Credentials"))
        // Finder noise.
        XCTAssertTrue(names.contains(".DS_Store"))
    }

    // MARK: - scan() filters out recognised names

    func testScanReturnsOnlyForeignEntries() throws {
        let workspaceRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: workspaceRoot) }
        let fm = FileManager.default

        // Mix recognised + foreign children.
        for name in ["Downloads", "Documents", ".biscuits", ".DS_Store"] {
            try fm.createDirectory(at: workspaceRoot.appendingPathComponent(name),
                                   withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: workspaceRoot.appendingPathComponent("UserStuff"),
                               withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: workspaceRoot.appendingPathComponent("notes.txt"))

        let foreign = try WorkspaceCleanupScanner.scan(workspaceRoot: workspaceRoot)
        let names = Set(foreign.map { $0.lastPathComponent })
        XCTAssertEqual(names, ["UserStuff", "notes.txt"],
                       "recognised names must be filtered; foreign entries must surface")
    }

    func testScanRefusesHomeDirectoryAsDefenseInDepth() throws {
        // Even if some caller bypasses the wizard's `validate()` check, the
        // scanner must refuse to enumerate the home directory.
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertThrowsError(try WorkspaceCleanupScanner.scan(workspaceRoot: home)) { error in
            guard case WorkspaceCleanupError.rootIsHomeDirectory? = error as? WorkspaceCleanupError else {
                return XCTFail("expected rootIsHomeDirectory, got \(error)")
            }
        }
    }
}
