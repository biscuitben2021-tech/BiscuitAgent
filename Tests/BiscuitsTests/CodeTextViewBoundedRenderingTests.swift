import XCTest
@testable import Biscuits

/// Tests for `CodeTextView.boundedRenderedString(_:)`
/// (Sources/Biscuits/Views/IDE/CodeTextView.swift).
///
/// `boundedRenderedString` is the load-bearing guard against
/// the project guardrails UI anti-pattern #5 ("never render unbounded Text content")
/// inside the IDE editor. NSTextView/TextKit will stall measuring an
/// uncapped multi-megabyte source — without this helper the editor pane
/// blanks while the LLM is writing a huge synthesized file. The helper
/// returns `(String, Bool)`:
///   - String — the actual content to hand TextKit (full raw or
///     prefix + comment-style truncation footer)
///   - Bool — whether the result was truncated. The view uses this
///     to force `isEditable = false` so a user's keystroke can't
///     silently overwrite the file's tail with the truncated prefix.
final class CodeTextViewBoundedRenderingTests: XCTestCase {

    // MARK: - Cap pass-through

    /// Sources at or below the cap MUST pass through unchanged and
    /// MUST report `truncated: false`. A regression that always
    /// reports `truncated: true` would disable editing for every
    /// file, which is a load-bearing user-facing breakage.
    func testShortSourcePassesThroughUntruncated() {
        let raw = "let x = 1\nlet y = 2\n"
        let (rendered, truncated) = CodeTextView.boundedRenderedString(raw)
        XCTAssertEqual(rendered, raw,
                       "content well under the cap must pass through verbatim")
        XCTAssertFalse(truncated,
                       "short content must report truncated == false")
    }

    func testEmptyStringPassesThroughUntruncated() {
        let (rendered, truncated) = CodeTextView.boundedRenderedString("")
        XCTAssertEqual(rendered, "")
        XCTAssertFalse(truncated)
    }

    /// Boundary case: exactly `renderedSourceCap` characters MUST NOT
    /// trigger truncation. The guard is `raw.count <= renderedSourceCap`.
    func testExactCapBoundaryDoesNotTruncate() {
        let raw = String(repeating: "a", count: CodeTextView.renderedSourceCap)
        let (rendered, truncated) = CodeTextView.boundedRenderedString(raw)
        XCTAssertFalse(truncated, "exact-cap input MUST pass the <= check")
        XCTAssertEqual(rendered.count, CodeTextView.renderedSourceCap)
    }

    // MARK: - Truncation behavior

    /// Inputs above the cap MUST be truncated; the result MUST carry
    /// a comment-style footer (so the truncation marker doesn't look
    /// like real source code) and MUST report `truncated: true`.
    func testOversizedSourceTruncatesAndReportsTruncated() {
        // Use cap + 100 so the truncation is unambiguous but the test
        // doesn't allocate gigabytes.
        let oversize = CodeTextView.renderedSourceCap + 100
        let raw = String(repeating: "z", count: oversize)

        let (rendered, truncated) = CodeTextView.boundedRenderedString(raw)
        XCTAssertTrue(truncated, "input above the cap must report truncated == true")
        XCTAssertNotEqual(rendered.count, oversize,
                          "rendered output must be shorter than the original")
        // The implementation keeps the cap-sized prefix + appends a footer,
        // so the result is `renderedSourceCap + len(footer)` characters.
        // Assert the rendered length is at least the cap (the prefix) and
        // strictly less than the raw input (because the footer is shorter
        // than the trimmed tail).
        XCTAssertGreaterThanOrEqual(rendered.count, CodeTextView.renderedSourceCap)
        XCTAssertLessThan(rendered.count, raw.count)
    }

    /// The truncation footer MUST be comment-style so the editor
    /// renders it as a comment instead of looking like source. We
    /// check the marker text, not exact byte position, so a minor
    /// wording tweak doesn't fail the test — but the leading `//`
    /// is load-bearing.
    func testTruncationFooterIsCommentStyle() {
        let oversize = CodeTextView.renderedSourceCap + 1000
        let raw = String(repeating: "x", count: oversize)

        let (rendered, _) = CodeTextView.boundedRenderedString(raw)
        XCTAssertTrue(rendered.contains("// [File truncated"),
                      "footer must use a `//` comment-style prefix; got tail: \(rendered.suffix(200))")
        XCTAssertTrue(rendered.contains("\(oversize) chars total"),
                      "footer must include the real input length so the user can see the size")
    }

    /// Truncation MUST preserve the prefix verbatim — never reorder,
    /// re-encode, or alter characters before the cap. A regression
    /// here would silently corrupt the user's view of the file.
    func testTruncationPreservesPrefixVerbatim() {
        // Distinct, predictable head so we can spot any mutation.
        let head = "HEAD_MARKER_α_β_γ\n"
        let tail = String(repeating: "T", count: CodeTextView.renderedSourceCap)
        let raw = head + tail

        let (rendered, truncated) = CodeTextView.boundedRenderedString(raw)
        XCTAssertTrue(truncated)
        XCTAssertTrue(rendered.hasPrefix(head),
                      "first chars of rendered must match the input verbatim")
    }

    // MARK: - Cap value sanity

    /// `renderedSourceCap` MUST be at least 1 MB — the docstring promises
    /// "far larger than any hand-edited source" so we lock the constant
    /// against a regression that drops it to a tiny value (and starts
    /// truncating normal files).
    func testCapIsAtLeastOneMegabyte() {
        XCTAssertGreaterThanOrEqual(CodeTextView.renderedSourceCap, 1_048_576,
                                    "cap must be >= 1 MB so realistic source files render in full")
    }
}
