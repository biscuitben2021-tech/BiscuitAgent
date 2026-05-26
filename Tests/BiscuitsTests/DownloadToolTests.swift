import XCTest
@testable import Biscuits

@MainActor
final class DownloadToolTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    func testSHA256ValidatorAcceptsTrimmedUppercaseHex() {
        let hash = String(repeating: "A", count: 64)

        XCTAssertTrue(DownloadTool.isValidHexSHA256("  \(hash)\n"))
    }

    func testSHA256ValidatorRejectsWrongLengthAndNonHexCharacters() {
        XCTAssertFalse(DownloadTool.isValidHexSHA256(String(repeating: "a", count: 63)))
        XCTAssertFalse(DownloadTool.isValidHexSHA256(String(repeating: "g", count: 64)))
        XCTAssertFalse(DownloadTool.isValidHexSHA256(""))
    }

    func testComputeSHA256StreamsFileContent() throws {
        let file = tempDir.appendingPathComponent("payload.txt")
        try "hello".write(to: file, atomically: true, encoding: .utf8)

        let hash = try DownloadTool.computeSHA256(of: file)

        XCTAssertEqual(hash, "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
    }
}
