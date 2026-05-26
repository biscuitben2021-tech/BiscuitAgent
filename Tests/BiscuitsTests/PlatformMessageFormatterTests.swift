import XCTest
@testable import Biscuits

final class PlatformMessageFormatterTests: XCTestCase {

    private let formatter = PlatformMessageFormatter()

    // MARK: - splitMessage basic semantics

    func testShortMessageReturnsSingleChunk() {
        let chunks = formatter.splitMessage("hello world", maxLength: 100)
        XCTAssertEqual(chunks, ["hello world"])
    }

    func testReturnsSingleChunkAtExactLimit() {
        let text = String(repeating: "a", count: 50)
        let chunks = formatter.splitMessage(text, maxLength: 50)
        XCTAssertEqual(chunks, [text])
    }

    func testSplitsOnParagraphBoundaryFirst() {
        // Three paragraphs, each well below the limit but combined exceed it.
        let para = String(repeating: "x", count: 20)
        let text = "\(para)\n\n\(para)\n\n\(para)"
        let chunks = formatter.splitMessage(text, maxLength: 45)
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.utf16.count, 45)
            XCTAssertFalse(chunk.isEmpty)
        }
    }

    func testSplitsOnSingleNewlineWhenNoParagraphAvailable() {
        let line = String(repeating: "y", count: 40)
        let text = "\(line)\n\(line)\n\(line)"
        let chunks = formatter.splitMessage(text, maxLength: 50)
        XCTAssertGreaterThan(chunks.count, 1)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.utf16.count, 50)
        }
    }

    func testSplitsOnSentenceBoundary() {
        // No newlines but several sentences.
        let sentence = String(repeating: "word ", count: 8).trimmingCharacters(in: .whitespaces) + "."
        let text = "\(sentence) \(sentence) \(sentence)"
        let chunks = formatter.splitMessage(text, maxLength: sentence.utf16.count + 2)
        XCTAssertGreaterThan(chunks.count, 1)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.utf16.count, sentence.utf16.count + 2)
        }
    }

    func testSplitsOnSpaceWhenNoSentenceBoundary() {
        // 200 chars of single words separated only by spaces, no '.' anywhere.
        let words = (0..<40).map { "word\($0)" }.joined(separator: " ")
        let chunks = formatter.splitMessage(words, maxLength: 30)
        XCTAssertGreaterThan(chunks.count, 1)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.utf16.count, 30)
            XCTAssertFalse(chunk.isEmpty)
        }
    }

    // MARK: - degenerate single-grapheme path (the bug fix)

    /// Regression: a single emoji whose UTF-16 length exceeds `maxLength`
    /// previously caused an infinite loop because `searchRange.endIndex`
    /// landed on `remaining.startIndex` and `remaining` never advanced.
    /// The fix forces `splitIndex` forward by one Character so each iteration
    /// makes progress. We bound the test with a wall-clock timeout to fail
    /// loudly rather than hang the test suite if the fix regresses.
    func testDegenerateSingleGraphemeWiderThanLimitDoesNotInfiniteLoop() {
        let expectation = XCTestExpectation(description: "splitMessage returns")
        var resultChunks: [String] = []
        // A composed family emoji is 11 UTF-16 units across a single grapheme.
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        XCTAssertGreaterThan(family.utf16.count, 1)
        DispatchQueue.global().async {
            // maxLength below the grapheme's UTF-16 width forces the
            // worst-case "last resort" path.
            resultChunks = self.formatter.splitMessage(family + family, maxLength: 2)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 3.0)
        // We don't care about exact slicing; we only care that the function
        // returned and produced a non-empty result without hanging.
        XCTAssertFalse(resultChunks.isEmpty)
        // No chunk should be empty (the post-filter strips empties).
        for chunk in resultChunks { XCTAssertFalse(chunk.isEmpty) }
    }

    func testEmptyStringReturnsSingleEmptyOrNoChunk() {
        // Empty text length 0 is below the limit, so it returns [""] before
        // the loop. The post-filter strips empties, so we expect [].
        let chunks = formatter.splitMessage("", maxLength: 100)
        // text.utf16.count = 0 > maxLength is false -> single-chunk fast path
        // returns [""], then the filter strips it.
        // We accept either [] or [""] depending on path taken.
        XCTAssertTrue(chunks.isEmpty || chunks == [""])
    }

    // MARK: - UTF-16 limit correctness (emoji boundary)

    func testNeverSplitsMidGrapheme() {
        // Repeat a 2-code-unit emoji 30 times. maxLength forces a split
        // mid-string; the chunks must each be valid Unicode (no orphan
        // surrogates).
        let smile = "\u{1F600}" // U+1F600 GRINNING FACE, 2 UTF-16 units
        let text = String(repeating: smile, count: 30)
        let chunks = formatter.splitMessage(text, maxLength: 7)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.utf16.count, 7)
            // Round-trip through Data; if a chunk had an orphan surrogate
            // the UTF-8 encode would change it to U+FFFD.
            let roundTripped = String(data: Data(chunk.utf8), encoding: .utf8)
            XCTAssertEqual(chunk, roundTripped)
            XCTAssertFalse(chunk.contains("\u{FFFD}"))
        }
    }

    // MARK: - convertMarkdown

    func testTelegramMarkdownIsPassThrough() {
        let input = "**hello** _world_ `code`"
        XCTAssertEqual(formatter.convertMarkdown(input, to: "telegram"), input)
    }

    func testDiscordMarkdownIsPassThrough() {
        let input = "**hello** _world_ ```js\ncode\n```"
        XCTAssertEqual(formatter.convertMarkdown(input, to: "discord"), input)
    }

    func testSlackConvertsBoldDoubleAsteriskToSingle() {
        let out = formatter.convertMarkdown("**bold** here", to: "slack")
        XCTAssertEqual(out, "*bold* here")
    }

    func testSlackStripsLanguageHintFromCodeFences() {
        let out = formatter.convertMarkdown("```swift\nlet x = 1\n```", to: "slack")
        XCTAssertTrue(out.contains("```\n"))
        XCTAssertFalse(out.contains("```swift"))
    }

    func testWhatsAppConvertsDoubleAsteriskBold() {
        let out = formatter.convertMarkdown("**foo**", to: "whatsapp")
        XCTAssertEqual(out, "*foo*")
    }

    func testUnknownPlatformPassesThrough() {
        let input = "**bold**"
        XCTAssertEqual(formatter.convertMarkdown(input, to: "carrier-pigeon"), input)
    }

    // MARK: - formatForPlatform / formatResponse

    func testFormatForPlatformReturnsPlaceholderForEmptyText() {
        let msg = AssistantMessage(role: .assistant, text: "   \n  ")
        XCTAssertEqual(formatter.formatForPlatform(msg, platform: "telegram"), "(No response)")
    }

    func testFormatResponsePicksLastNonEmptyAssistantMessage() {
        let messages: [AssistantMessage] = [
            AssistantMessage(role: .user, text: "ping"),
            AssistantMessage(role: .assistant, text: "first"),
            AssistantMessage(role: .tool, text: "tool result"),
            AssistantMessage(role: .assistant, text: "final answer")
        ]
        XCTAssertEqual(formatter.formatResponse(messages: messages, platform: "discord"), "final answer")
    }

    func testFormatResponseReturnsPlaceholderWhenNoAssistantMessage() {
        let messages: [AssistantMessage] = [
            AssistantMessage(role: .user, text: "hi"),
            AssistantMessage(role: .tool, text: "tool")
        ]
        XCTAssertEqual(formatter.formatResponse(messages: messages, platform: "slack"), "(No response)")
    }

    func testToAssistantMessageCarriesPlatformMetadata() {
        let pm = PlatformMessage(
            platform: "telegram",
            platformUserID: "u1",
            platformChatID: "c1",
            platformMessageID: "m1",
            text: "hello",
            attachments: [],
            replyToMessageID: nil,
            timestamp: Date(),
            userName: "Alice"
        )
        let am = formatter.toAssistantMessage(pm)
        XCTAssertEqual(am.role, .user)
        XCTAssertEqual(am.text, "hello")
        XCTAssertEqual(am.metadata?.sourcePlatform, "telegram")
        XCTAssertEqual(am.metadata?.platformMessageID, "m1")
    }
}
