import XCTest
@testable import Biscuits

/// Tests for `Views/Terminal/ANSIParser.swift` — the pure-function SGR
/// parser that drives terminal output rendering. The parser is the load-
/// bearing path between `terminal_run` output and SwiftUI Text rendering;
/// a regression here either drops styling silently or renders raw escape
/// bytes as visible literal text (a documented past bug).
///
/// Everything tested here is `static` on `ANSIParser` or on `ANSIStyle` /
/// `ANSISegment` value types — no SwiftUI rendering involved.
final class ANSIParserTests: XCTestCase {

    // MARK: - Empty / no-escape inputs

    func testEmptyInputProducesNoSegments() {
        let segments = ANSIParser.parse("")
        XCTAssertTrue(segments.isEmpty,
                      "empty input must produce zero segments (NOT a single reset-styled empty segment)")
    }

    func testPlainTextProducesOneResetStyledSegment() {
        // No escape bytes — fall through to the raw-text branch with .reset
        // style. The BUG FIX docstring on the file warns this fallback used
        // to fire when input was entirely escapes (producing raw bytes as
        // visible text); pin the correct rule here.
        let segments = ANSIParser.parse("hello world")
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.text, "hello world")
        XCTAssertEqual(segments.first?.style, .reset,
                       "plain text must inherit the reset style")
    }

    // MARK: - Basic SGR parsing

    func testBoldSegmentApplied() {
        // ESC[1m -> bold on, then text, then ESC[0m reset.
        let segments = ANSIParser.parse("\u{1B}[1mBOLD\u{1B}[0m after")
        // We expect: [bold "BOLD", reset " after"]
        XCTAssertEqual(segments.count, 2, "expected 2 segments, got \(segments.count)")
        XCTAssertEqual(segments[0].text, "BOLD")
        XCTAssertTrue(segments[0].style.bold, "first segment must be bold")
        XCTAssertEqual(segments[1].text, " after")
        XCTAssertFalse(segments[1].style.bold, "post-reset segment must not be bold")
    }

    func testForegroundColor30To37Range() {
        // SGR 31 = red foreground (standard(1)).
        let segments = ANSIParser.parse("\u{1B}[31mred\u{1B}[0m")
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].text, "red")
        XCTAssertEqual(segments[0].style.foreground, .standard(1),
                       "SGR 31 must map to standard(1) — code minus 30")
    }

    func testBrightForegroundColor90To97Range() {
        // SGR 91 = bright red — standard(9) (code - 90 + 8).
        let segments = ANSIParser.parse("\u{1B}[91mbright\u{1B}[0m")
        XCTAssertEqual(segments[0].style.foreground, .standard(9),
                       "SGR 91 must map to standard(9) — code-90+8 = 9")
    }

    func testBackgroundColor40To47Range() {
        // SGR 42 = green background.
        let segments = ANSIParser.parse("\u{1B}[42mtxt\u{1B}[0m")
        XCTAssertEqual(segments[0].style.background, .standard(2))
    }

    func test256ColorForeground() {
        // ESC[38;5;196m → foreground index 196.
        let segments = ANSIParser.parse("\u{1B}[38;5;196mred256\u{1B}[0m")
        XCTAssertEqual(segments[0].style.foreground, .index256(196))
    }

    func test24BitRGBForeground() {
        // ESC[38;2;128;64;200m → rgb(128, 64, 200).
        let segments = ANSIParser.parse("\u{1B}[38;2;128;64;200mrgb\u{1B}[0m")
        XCTAssertEqual(segments[0].style.foreground, .rgb(128, 64, 200))
    }

    // MARK: - Combined SGR codes

    func testCombinedBoldAndForegroundCodes() {
        // ESC[1;31m → bold + red foreground in one sequence.
        let segments = ANSIParser.parse("\u{1B}[1;31mboldred\u{1B}[0m")
        XCTAssertEqual(segments.count, 1)
        XCTAssertTrue(segments[0].style.bold)
        XCTAssertEqual(segments[0].style.foreground, .standard(1))
    }

    func testEmptyParamsResetsStyle() {
        // ESC[m with empty params means reset (per the implementation
        // docstring). Apply bold first, then empty-params reset, then
        // confirm bold cleared.
        let segments = ANSIParser.parse("\u{1B}[1mB\u{1B}[mafter")
        // segments: ["B" bold, "after" reset]
        XCTAssertTrue(segments[0].style.bold)
        XCTAssertFalse(segments[1].style.bold,
                       "ESC[m (empty params) must reset the style")
    }

    // MARK: - Reset clears individual attributes

    func testIndividualResetCodes() {
        // SGR 22 clears bold AND dim. SGR 24 clears underline. SGR 39
        // resets foreground to default.
        var s = ANSIStyle()
        s.bold = true
        s.dim = true
        s.underline = true
        s.foreground = .standard(1)

        // Apply 22 to a stream that has bold/dim set — both should clear.
        let segments = ANSIParser.parse("\u{1B}[1;2mboth\u{1B}[22mneither")
        XCTAssertEqual(segments.count, 2)
        XCTAssertTrue(segments[0].style.bold, "first segment has bold+dim from 1;2")
        XCTAssertTrue(segments[0].style.dim)
        XCTAssertFalse(segments[1].style.bold,
                       "SGR 22 must clear bold")
        XCTAssertFalse(segments[1].style.dim,
                       "SGR 22 must clear dim")
    }

    // MARK: - stripANSI utility

    func testStripANSIRemovesAllCSISequences() {
        // The strip helper uses a broader CSI pattern than the SGR-only
        // parse path — it must remove cursor moves, clears, etc., not just
        // colors.
        let input = "\u{1B}[31mred\u{1B}[0m\u{1B}[2J\u{1B}[1;1Hreset"
        let stripped = ANSIParser.stripANSI(input)
        XCTAssertEqual(stripped, "redreset",
                       "stripANSI must remove every CSI sequence — color, clear, cursor")
    }

    func testStripANSIPreservesPlainText() {
        let plain = "no escapes here"
        XCTAssertEqual(ANSIParser.stripANSI(plain), plain,
                       "plain text must pass through stripANSI unchanged")
    }

    func testStripANSIHandlesEmpty() {
        XCTAssertEqual(ANSIParser.stripANSI(""), "")
    }

    // MARK: - BUG FIX regression: input that is entirely escapes

    func testInputThatIsEntirelyEscapesProducesNoVisibleText() {
        // The docstring on the file calls out a fixed bug: previously the
        // "no escape sequences found" fallback also fired when the input
        // was entirely escape sequences, dumping the raw bytes as visible
        // text. The fix gates the fallback on hadAnyMatch == false.
        let allEscapes = "\u{1B}[31m\u{1B}[1m\u{1B}[0m"
        let segments = ANSIParser.parse(allEscapes)
        // Either zero segments OR every segment has empty text — what we
        // MUST NOT see is a segment whose text contains the raw ESC byte.
        for seg in segments {
            XCTAssertFalse(seg.text.contains("\u{1B}"),
                           "no segment may contain raw ESC bytes; got \(seg.text.debugDescription)")
        }
    }

    // MARK: - Equatable conformance (used by SwiftUI for diffing)

    func testANSIStyleEquatable() {
        var a = ANSIStyle()
        a.bold = true
        a.foreground = .standard(1)
        var b = ANSIStyle()
        b.bold = true
        b.foreground = .standard(1)
        XCTAssertEqual(a, b)
        b.bold = false
        XCTAssertNotEqual(a, b)
    }

    func testANSIColorEquatable() {
        XCTAssertEqual(ANSIColor.standard(1), ANSIColor.standard(1))
        XCTAssertNotEqual(ANSIColor.standard(1), ANSIColor.standard(2))
        XCTAssertEqual(ANSIColor.rgb(1, 2, 3), ANSIColor.rgb(1, 2, 3))
        XCTAssertNotEqual(ANSIColor.rgb(1, 2, 3), ANSIColor.rgb(1, 2, 4))
        XCTAssertNotEqual(ANSIColor.default, ANSIColor.standard(0),
                          ".default must NOT be equal to .standard(0) — they have different rendering semantics")
    }

    // MARK: - Performance: parser stays linear on large inputs

    func testParseStaysFastOnLargeInput() {
        // ~5 KB of mixed escape + text. Parser uses NSRegularExpression
        // which is well-tested, but a regression that switches to a
        // catastrophic-backtracking pattern would show up here.
        var sb = ""
        for _ in 0..<500 {
            sb += "\u{1B}[31mred\u{1B}[32mgreen\u{1B}[0mreset"
        }
        let start = Date()
        let segments = ANSIParser.parse(sb)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThan(segments.count, 0)
        XCTAssertLessThan(elapsed, 1.0,
                          "parsing ~5 KB of ANSI must stay sub-second; took \(elapsed)s")
    }
}
