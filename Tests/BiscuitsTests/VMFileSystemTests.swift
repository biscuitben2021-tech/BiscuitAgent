import XCTest
@testable import Biscuits

/// Tests for the VMFileSystem actor — the sandboxed virtual filesystem.
/// Priority: SECURITY-CRITICAL. The `resolve()` method is the only barrier
/// preventing a path traversal attack from escaping the VM sandbox.
final class VMFileSystemTests: XCTestCase {

    private var tempDir: URL!
    private var fs: VMFileSystem!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BiscuitsVMFS-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        fs = VMFileSystem(root: tempDir)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Sandbox Enforcement (Security-Critical)

    func testPathTraversalWithDoubleDots() async {
        do {
            _ = try await fs.readFile("../../etc/passwd")
            XCTFail("Should have thrown pathEscapesSandbox")
        } catch let error as VMFileSystemError {
            if case .pathEscapesSandbox = error { /* expected */ }
            else { XCTFail("Expected pathEscapesSandbox, got \(error)") }
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    func testPathTraversalNested() async {
        do {
            _ = try await fs.readFile("foo/../../..")
            XCTFail("Should have thrown pathEscapesSandbox")
        } catch let error as VMFileSystemError {
            if case .pathEscapesSandbox = error { /* expected */ }
            else { XCTFail("Expected pathEscapesSandbox, got \(error)") }
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    func testPathTraversalTripleDots() async {
        do {
            _ = try await fs.readFile("../../../tmp/evil")
            XCTFail("Should have thrown pathEscapesSandbox")
        } catch let error as VMFileSystemError {
            if case .pathEscapesSandbox = error { /* expected */ }
            else { XCTFail("Expected pathEscapesSandbox, got \(error)") }
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    func testBackslashNormalization() async throws {
        try await fs.writeFile("documents\\test.txt", content: "hello")
        let content = try await fs.readFile("documents/test.txt")
        XCTAssertEqual(content, "hello")
    }

    func testEmptyPathThrows() async {
        do {
            _ = try await fs.readFile("")
            XCTFail("Should have thrown invalidPath")
        } catch let error as VMFileSystemError {
            if case .invalidPath = error { /* expected */ }
            else { XCTFail("Expected invalidPath, got \(error)") }
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    // MARK: - Read / Write

    func testWriteAndRead() async throws {
        try await fs.writeFile("documents/hello.txt", content: "Hello, World!")
        let content = try await fs.readFile("documents/hello.txt")
        XCTAssertEqual(content, "Hello, World!")
    }

    func testReadMissingFileThrows() async {
        do {
            _ = try await fs.readFile("nonexistent.txt")
            XCTFail("Should have thrown fileNotFound")
        } catch let error as VMFileSystemError {
            if case .fileNotFound = error { /* expected */ }
            else { XCTFail("Expected fileNotFound, got \(error)") }
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    func testWriteCreatesIntermediateDirectories() async throws {
        try await fs.writeFile("deep/nested/path/file.txt", content: "data")
        let content = try await fs.readFile("deep/nested/path/file.txt")
        XCTAssertEqual(content, "data")
    }

    func testFileTooLargeThrows() async {
        let smallFS = VMFileSystem(root: tempDir, maxFileSize: 10)
        let bigContent = String(repeating: "x", count: 11)
        do {
            try await smallFS.writeFile("big.txt", content: bigContent)
            XCTFail("Should have thrown fileTooLarge")
        } catch let error as VMFileSystemError {
            if case .fileTooLarge = error { /* expected */ }
            else { XCTFail("Expected fileTooLarge, got \(error)") }
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    func testWriteDataAndReadData() async throws {
        let data = Data([0x00, 0x01, 0x02, 0xFF])
        try await fs.writeData("binary.bin", data: data)
        let read = try await fs.readData("binary.bin")
        XCTAssertEqual(read, data)
    }

    // MARK: - Append

    func testAppendToExistingFile() async throws {
        try await fs.writeFile("log.txt", content: "line1\n")
        try await fs.appendFile("log.txt", content: "line2\n")
        let content = try await fs.readFile("log.txt")
        XCTAssertEqual(content, "line1\nline2\n")
    }

    func testAppendToMissingFileCreatesIt() async throws {
        try await fs.appendFile("new.txt", content: "created")
        let content = try await fs.readFile("new.txt")
        XCTAssertEqual(content, "created")
    }

    // MARK: - Delete / Move

    func testMoveFile() async throws {
        try await fs.writeFile("a.txt", content: "move me")
        try await fs.moveFile(from: "a.txt", to: "b.txt")
        let content = try await fs.readFile("b.txt")
        XCTAssertEqual(content, "move me")
        let exists = await fs.exists("a.txt")
        XCTAssertFalse(exists)
    }

    func testMoveMissingFileThrows() async {
        do {
            try await fs.moveFile(from: "nope.txt", to: "also_nope.txt")
            XCTFail("Should have thrown fileNotFound")
        } catch let error as VMFileSystemError {
            if case .fileNotFound = error { /* expected */ }
            else { XCTFail("Expected fileNotFound, got \(error)") }
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    // MARK: - Directory Operations

    func testCreateAndListDirectory() async throws {
        try await fs.createDirectory("mydir")
        try await fs.writeFile("mydir/file1.txt", content: "1")
        try await fs.writeFile("mydir/file2.txt", content: "2")
        let nodes = try await fs.listDirectory("mydir")
        XCTAssertEqual(nodes.count, 2)
        XCTAssertTrue(nodes.allSatisfy { !$0.isDirectory })
    }

    func testListDirectorySortsDirsFirst() async throws {
        try await fs.writeFile("mixed/file.txt", content: "f")
        try await fs.createDirectory("mixed/subdir")
        let nodes = try await fs.listDirectory("mixed")
        XCTAssertEqual(nodes.count, 2)
        XCTAssertTrue(nodes[0].isDirectory, "Directories should sort before files")
        XCTAssertFalse(nodes[1].isDirectory)
    }

    // MARK: - Search

    func testSearchByName() async throws {
        try await fs.writeFile("documents/readme.md", content: "# Hello")
        try await fs.writeFile("code/main.swift", content: "import Foundation")
        let results = try await fs.search(query: "readme", nameOnly: true)
        XCTAssertFalse(results.isEmpty)
        XCTAssertTrue(results.contains { $0.path.contains("readme") })
    }

    func testSearchByContent() async throws {
        try await fs.writeFile("documents/notes.txt", content: "The secret phrase is banana")
        let results = try await fs.search(query: "banana")
        XCTAssertFalse(results.isEmpty)
        XCTAssertTrue(results.contains { $0.preview.contains("banana") })
    }

    // MARK: - Exists / Total Size

    func testExistsReturnsFalseForMissing() async {
        let exists = await fs.exists("nope.txt")
        XCTAssertFalse(exists)
    }

    func testExistsReturnsTrueAfterWrite() async throws {
        try await fs.writeFile("exists.txt", content: "yes")
        let exists = await fs.exists("exists.txt")
        XCTAssertTrue(exists)
    }

    func testTotalSizeIncludesWrittenFiles() async throws {
        try await fs.writeFile("a.txt", content: "12345")
        let size = await fs.totalSize()
        XCTAssertGreaterThan(size, 0)
    }

    // MARK: - Skeleton Directories

    func testSkeletonDirectoriesExist() async {
        for dir in ["documents", "code", "downloads", "scratch", "inbox", "outbox", "images"] {
            let exists = await fs.exists(dir)
            XCTAssertTrue(exists, "Skeleton directory '\(dir)' should exist")
        }
    }

    // MARK: - Sandbox Bypass Regression (prefix collision)

    func testSandboxBypassViaSimilarPrefix() async throws {
        // Regression: if root is "/tmp/BiscuitsVMFS-abc", a path that resolves to
        // "/tmp/BiscuitsVMFS-abc-escape/secret" must NOT pass the hasPrefix check.
        let siblingDir = tempDir.deletingLastPathComponent()
            .appendingPathComponent(tempDir.lastPathComponent + "-escape")
        try FileManager.default.createDirectory(at: siblingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: siblingDir) }

        try "stolen data".write(to: siblingDir.appendingPathComponent("secret.txt"),
                                 atomically: true, encoding: .utf8)

        let escapePath = "../\(tempDir.lastPathComponent)-escape/secret.txt"
        do {
            _ = try await fs.readFile(escapePath)
            XCTFail("Should have thrown pathEscapesSandbox for prefix-collision path")
        } catch let error as VMFileSystemError {
            if case .pathEscapesSandbox = error { /* expected */ }
            else { XCTFail("Expected pathEscapesSandbox, got \(error)") }
        } catch { XCTFail("Unexpected error: \(error)") }
    }

    // MARK: - File Tree

    func testFileTreeReturnsRoot() async throws {
        let tree = try await fs.fileTree()
        XCTAssertTrue(tree.isDirectory)
        XCTAssertNotNil(tree.children)
    }
}
