import XCTest
@testable import Biscuits

final class WorkspaceSafeWriterTests: XCTestCase {
    private var tempDir: URL!
    private var workspaceRoot: URL!
    private var outsideDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        workspaceRoot = tempDir.appendingPathComponent("workspace", isDirectory: true)
        outsideDir = tempDir.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        workspaceRoot = nil
        outsideDir = nil
    }

    func testWriteStringCreatesParentsAndOverwritesExistingFile() throws {
        let destination = workspaceRoot
            .appendingPathComponent("nested", isDirectory: true)
            .appendingPathComponent("note.txt")

        try WorkspaceSafeWriter.writeString("first", to: destination, workspaceRoot: workspaceRoot)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "first")

        try WorkspaceSafeWriter.writeString("second", to: destination, workspaceRoot: workspaceRoot)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "second")
    }

    func testWriteRefusesDestinationOutsideWorkspace() {
        let destination = outsideDir.appendingPathComponent("escape.txt")

        XCTAssertThrowsError(
            try WorkspaceSafeWriter.writeString("nope", to: destination, workspaceRoot: workspaceRoot)
        ) { error in
            guard case WorkspaceSafeWriter.WriterError.outsideWorkspace = error else {
                return XCTFail("Expected outsideWorkspace, got \(error)")
            }
        }
    }

    func testWriteRefusesSymlinkedParentDirectory() throws {
        let link = workspaceRoot.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outsideDir)

        let destination = link.appendingPathComponent("file.txt")
        XCTAssertThrowsError(
            try WorkspaceSafeWriter.writeString("nope", to: destination, workspaceRoot: workspaceRoot)
        ) { error in
            guard case WorkspaceSafeWriter.WriterError.symlinkRefused = error else {
                return XCTFail("Expected symlinkRefused, got \(error)")
            }
        }
    }

    func testCopyFileRefusesSourceSymlinkByDefault() throws {
        let realSource = outsideDir.appendingPathComponent("real.txt")
        try "secret".write(to: realSource, atomically: true, encoding: .utf8)

        let sourceLink = workspaceRoot.appendingPathComponent("source-link.txt")
        try FileManager.default.createSymbolicLink(at: sourceLink, withDestinationURL: realSource)

        let destination = workspaceRoot.appendingPathComponent("copy.txt")
        XCTAssertThrowsError(
            try WorkspaceSafeWriter.copyFile(from: sourceLink, to: destination, workspaceRoot: workspaceRoot)
        ) { error in
            guard case WorkspaceSafeWriter.WriterError.symlinkRefused = error else {
                return XCTFail("Expected symlinkRefused, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }
}
