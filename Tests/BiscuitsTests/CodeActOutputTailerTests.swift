import XCTest
import Combine
@testable import Biscuits

/// Tests for `CodeActOutputTailer`'s UTF-8 multibyte boundary buffering.
///
/// Recent bug fix: a stream-log poll that landed mid-multibyte UTF-8
/// character previously dropped the partial bytes while still advancing
/// `fileOffset`, silently losing any non-ASCII output that straddled a
/// poll boundary. The fix stashes the partial bytes in `pendingBytes`
/// and prepends them to the next poll's data before decoding.
@MainActor
final class CodeActOutputTailerTests: XCTestCase {

    private var tempDir: URL!
    private var logURL: URL!
    private var subject: PassthroughSubject<CodeActOutputChunk, Never>!
    private var received: [CodeActOutputChunk] = []
    private var cancellables: Set<AnyCancellable> = []

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        logURL = tempDir.appendingPathComponent("stream.log")
        // Pre-create as empty so the tailer can `seek` to offset 0 cleanly.
        FileManager.default.createFile(atPath: logURL.path, contents: Data())

        subject = PassthroughSubject<CodeActOutputChunk, Never>()
        received = []
        // Capture into the local buffer for inspection.
        subject
            .sink { [weak self] chunk in self?.received.append(chunk) }
            .store(in: &cancellables)
    }

    override func tearDown() async throws {
        cancellables.removeAll()
        subject = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeTailer() -> CodeActOutputTailer {
        CodeActOutputTailer(
            conversationID: UUID(),
            toolCallID: "test-call",
            logURL: logURL,
            subject: subject
        )
    }

    /// Append bytes to the log file at its current end.
    private func append(_ data: Data) throws {
        let handle = try FileHandle(forWritingTo: logURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    private func appendUTF8(_ s: String) throws {
        try append(Data(s.utf8))
    }

    /// Drive the tailer's poll loop by start+stop (stop runs one final drain).
    private func driveOnePollAndStop(_ tailer: CodeActOutputTailer) async {
        tailer.start()
        // Yield a few times to let the poll task wake up & run.
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: 60_000_000)  // 60ms
        }
        await tailer.stop()
    }

    // MARK: - ASCII baseline

    func testTailerEmitsAsciiLineWithStdoutPrefix() async throws {
        try appendUTF8("O hello world\n")
        let tailer = makeTailer()
        await driveOnePollAndStop(tailer)

        XCTAssertEqual(received.count, 1, "one O-prefixed line should produce one chunk")
        XCTAssertEqual(received.first?.text, "hello world\n")
        XCTAssertEqual(received.first?.isStderr, false)
    }

    func testTailerRoutesEPrefixToStderr() async throws {
        try appendUTF8("E error message\n")
        let tailer = makeTailer()
        await driveOnePollAndStop(tailer)

        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.text, "error message\n")
        XCTAssertEqual(received.first?.isStderr, true)
    }

    func testTailerTreatsUnprefixedLineAsStdout() async throws {
        try appendUTF8("raw output without prefix\n")
        let tailer = makeTailer()
        await driveOnePollAndStop(tailer)

        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.text, "raw output without prefix\n")
        XCTAssertEqual(received.first?.isStderr, false)
    }

    // MARK: - UTF-8 multibyte boundary fixes

    /// The critical bug: a poll that reads only the first 1-3 bytes of a
    /// multibyte UTF-8 character must NOT drop those bytes. The tailer
    /// stashes the partial sequence and decodes it on the next poll.
    func testTailerStashesPartialMultiByteAndJoinsAcrossPolls() async throws {
        // Use a 3-byte character (Japanese 'あ' = E3 81 82) to force a
        // mid-character split.
        let fullText = "O あ\n"
        let fullData = Data(fullText.utf8)
        // Split point: 2 bytes into the 3-byte 'あ' (i.e. after "O ", in the
        // middle of the multibyte char).
        let prefixLen = "O ".utf8.count + 2  // "O " + 2 bytes of 'あ'
        let firstChunk = fullData.prefix(prefixLen)
        let secondChunk = fullData.suffix(from: prefixLen)

        // Write the first half — incomplete UTF-8 in the trailing bytes.
        try append(Data(firstChunk))
        let tailer = makeTailer()
        // First poll cycle reads the partial bytes.
        tailer.start()
        for _ in 0..<4 {
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        // Nothing should be emitted yet — the trailing 2 bytes are a partial
        // multibyte sequence, so no complete UTF-8 string is available.
        XCTAssertTrue(received.isEmpty,
                      "tailer must not emit while a multibyte char is incomplete")

        // Append the rest. Next poll should decode the completed sequence.
        try append(Data(secondChunk))
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        await tailer.stop()

        // The complete output should contain 'あ' followed by newline.
        let joined = received.map(\.text).joined()
        XCTAssertTrue(joined.contains("あ"),
                      "BUG FIX: multibyte char split across polls must survive — got: \(joined)")
    }

    func testTailerDecodesPureMultibyteSequenceInOnePoll() async throws {
        // Sanity: when the bytes arrive whole, decoding works as expected.
        try appendUTF8("O 日本語テスト\n")
        let tailer = makeTailer()
        await driveOnePollAndStop(tailer)

        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.text, "日本語テスト\n")
    }

    func testTailerHandlesFourByteEmojiSplitAcrossPolls() async throws {
        // Emoji like '🎉' is a 4-byte UTF-8 sequence (F0 9F 8E 89).
        let fullText = "O 🎉\n"
        let fullData = Data(fullText.utf8)
        // Split: write "O " + 2 of the 4 emoji bytes first, then the rest.
        let prefixLen = "O ".utf8.count + 2
        let firstChunk = fullData.prefix(prefixLen)
        let secondChunk = fullData.suffix(from: prefixLen)

        try append(Data(firstChunk))
        let tailer = makeTailer()
        tailer.start()
        for _ in 0..<4 {
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        XCTAssertTrue(received.isEmpty,
                      "tailer must not emit while a 4-byte sequence is incomplete")

        try append(Data(secondChunk))
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        await tailer.stop()

        let joined = received.map(\.text).joined()
        XCTAssertTrue(joined.contains("🎉"),
                      "4-byte emoji split across polls must survive — got: \(joined)")
    }

    // MARK: - Multiple lines + mixed streams

    func testTailerEmitsMultipleLinesInOrder() async throws {
        try appendUTF8("O first\nO second\nE third\n")
        let tailer = makeTailer()
        await driveOnePollAndStop(tailer)

        XCTAssertEqual(received.count, 3)
        XCTAssertEqual(received[0].text, "first\n")
        XCTAssertFalse(received[0].isStderr)
        XCTAssertEqual(received[1].text, "second\n")
        XCTAssertFalse(received[1].isStderr)
        XCTAssertEqual(received[2].text, "third\n")
        XCTAssertTrue(received[2].isStderr)
    }

    func testTailerSkipsEmptyLines() async throws {
        // Empty (just "\n") lines are filtered by the tailer.
        try appendUTF8("O hello\n\nO world\n")
        let tailer = makeTailer()
        await driveOnePollAndStop(tailer)

        // The empty middle line should not emit a chunk.
        let texts = received.map(\.text)
        XCTAssertEqual(texts, ["hello\n", "world\n"])
    }

    // MARK: - File-not-yet-created edge case

    func testTailerHandlesMissingFileGracefully() async {
        // The log file may not exist yet on the first poll. The tailer must
        // not crash; it returns silently.
        let missingURL = tempDir.appendingPathComponent("does-not-exist.log")
        let tailer = CodeActOutputTailer(
            conversationID: UUID(),
            toolCallID: "missing",
            logURL: missingURL,
            subject: subject
        )
        tailer.start()
        try? await Task.sleep(nanoseconds: 80_000_000)
        await tailer.stop()
        XCTAssertTrue(received.isEmpty,
                      "missing file must produce no chunks and not crash")
    }
}
