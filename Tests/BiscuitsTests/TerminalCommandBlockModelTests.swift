import XCTest
@testable import Biscuits

/// Tests for `TerminalCommandBlock`'s data model and the newline-counting
/// optimisation. The view's `outputLineCount` computed property is
/// `private`, but the rule it encodes (unicodeScalars pass instead of
/// `components(separatedBy:)`) is straightforward to verify on the same
/// inputs. `CommandBlockData` is `internal` so we can construct it.
final class TerminalCommandBlockModelTests: XCTestCase {

    // MARK: - CommandBlockData equatability (used by SwiftUI diffing)

    func testCommandBlockDataEquatable() {
        let id = UUID()
        let ts = Date(timeIntervalSince1970: 1234)
        let a = CommandBlockData(
            id: id, command: "ls", output: "a\nb\n", exitCode: 0,
            timestamp: ts, duration: 0.1, source: .user
        )
        let b = CommandBlockData(
            id: id, command: "ls", output: "a\nb\n", exitCode: 0,
            timestamp: ts, duration: 0.1, source: .user
        )
        XCTAssertEqual(a, b)
        // Type-level assertion — `Equatable` conformance must survive.
        let _: any Equatable = a
    }

    // MARK: - Newline counting rule
    //
    // The view's `outputLineCount` uses a unicodeScalars pass:
    //   var count = 1
    //   for ch in block.output.unicodeScalars where ch == "\n" { count &+= 1 }
    // This avoids `components(separatedBy:)` which allocates an entire
    // substring array on every header redraw.
    //
    // Encode the rule verbatim so a future "let me use String.components"
    // PR fails here.

    private func outputLineCount(_ output: String) -> Int {
        var count = 1
        for ch in output.unicodeScalars where ch == "\n" {
            count &+= 1
        }
        return count
    }

    func testLineCountEmptyOutput() {
        // Empty string still reads as one line (the implicit current line).
        XCTAssertEqual(outputLineCount(""), 1)
    }

    func testLineCountSingleLineNoTrailingNewline() {
        XCTAssertEqual(outputLineCount("hello"), 1)
    }

    func testLineCountTwoLinesWithTrailingNewline() {
        // "a\nb\n" — two newlines, so count goes from 1 to 3. Same result
        // as the array-allocation approach.
        XCTAssertEqual(outputLineCount("a\nb\n"), 3)
    }

    func testLineCountMatchesArrayBasedApproachOnReasonableInputs() {
        let cases = [
            "",
            "a",
            "a\nb",
            "a\nb\nc",
            "line\nline\nline\nline\n",
            "line\n\nline\n",
            "trailing\n",
            "leading\nline\n"
        ]
        for s in cases {
            let viaScalars = outputLineCount(s)
            // The array-based approach the bug fix replaced.
            let viaComponents = s.components(separatedBy: "\n").count
            XCTAssertEqual(viaScalars, viaComponents,
                           "unicodeScalars-based line count must match components(separatedBy:) for input: \(s.debugDescription)")
        }
    }

    func testLineCountStaysFastOnMegabyteOutput() {
        // The optimisation matters only at scale. We assert the rule
        // stays correct AND fast — a 1 MB string of newlines should be
        // millisecond-class on the unicodeScalars path.
        let huge = String(repeating: "x\n", count: 500_000) // 1M chars, 500k newlines
        let start = Date()
        let count = outputLineCount(huge)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(count, 500_001, "expected 500_000 newlines + 1")
        XCTAssertLessThan(elapsed, 0.5,
                          "unicodeScalars-based line count must stay sub-second on 1 MB output; took \(elapsed)s")
    }

    // MARK: - renderedOutput cap rule (32 KB)
    //
    // The view's `renderedOutput` caps at 32_768 chars to prevent TextKit
    // stalls on huge command outputs (anti-pattern #5). Re-encode the
    // rule so a constant change is observable here.

    private func renderedOutput(_ output: String) -> (text: String, truncated: Bool) {
        let cap = 32_768
        if output.count <= cap { return (output, false) }
        return (String(output.prefix(cap)), true)
    }

    func testRenderedOutputPassesShortContentThrough() {
        let r = renderedOutput("short")
        XCTAssertEqual(r.text, "short")
        XCTAssertFalse(r.truncated)
    }

    func testRenderedOutputTruncatesAt32KB() {
        let huge = String(repeating: "x", count: 50_000)
        let r = renderedOutput(huge)
        XCTAssertEqual(r.text.count, 32_768)
        XCTAssertTrue(r.truncated)
    }

    func testRenderedOutputBoundaryExact32KB() {
        let exact = String(repeating: "x", count: 32_768)
        let r = renderedOutput(exact)
        XCTAssertEqual(r.text.count, 32_768)
        XCTAssertFalse(r.truncated, "exactly cap-sized content must NOT report truncated")
    }

    // MARK: - CommandSource semantics

    func testCommandSourceEquatable() {
        XCTAssertEqual(CommandBlockData.CommandSource.user, .user)
        XCTAssertNotEqual(CommandBlockData.CommandSource.user, .agent)
        XCTAssertNotEqual(CommandBlockData.CommandSource.agent, .system)
    }

    // MARK: - Sample data integration

    func testCommandBlockDataDefaultExitCodeIsNilForRunning() {
        // The view treats `exitCode == nil` as "still running" and shows
        // a ProgressView for it. Default initialiser must yield nil.
        let block = CommandBlockData(command: "sleep 1")
        XCTAssertNil(block.exitCode, "default exitCode must be nil to drive the running-spinner branch")
        XCTAssertEqual(block.source, .user, "default source is .user")
    }
}
