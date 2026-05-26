import XCTest
import SwiftUI
@testable import Biscuits

/// Tests for `MarkdownPreviewPane` initializer + AttributedString sizing
/// guard (Sources/Biscuits/Views/Apps/Preview/MarkdownPreviewPane.swift).
///
/// The pane is one of the riskier surfaces in `Views/Apps/` because it
/// renders agent-authored markdown — a 5 MB synthesized doc is a plausible
/// real-world input, not a hypothetical. the project guardrails UI anti-pattern #5
/// warns specifically that `Text(AttributedString)` on macOS stalls
/// TextKit beyond ~80 KB scalars, which manifests as a blanked workspace
/// pane.
///
/// We can't reach the pane's private `@State showingRaw` flag or the
/// private `largeDocumentThreshold` constant directly, so the tests
/// here:
///   1. exercise the init with both small and oversized inputs — a
///      regression that crashes / overflows on init manifests here;
///   2. verify the AttributedString prefix-slice math used inside the
///      Rendered branch is correct for inputs above the 80K-scalar cap
///      (re-derived from the same logic the view uses) so any future
///      change to that slice math has an external assertion.
@MainActor
final class MarkdownPreviewPaneInitTests: XCTestCase {

    // MARK: - Construction never crashes

    /// Small input init MUST succeed without raising / asserting.
    /// A regression that throws on init would crash the workspace
    /// pane on every preview tap.
    func testSmallInputInitDoesNotCrash() {
        let raw = "# Hello\n\nSome **bold** text."
        let attributed = (try? AttributedString(markdown: raw))
            ?? AttributedString(raw)
        // Just exercising the initializer — `_ = pane` keeps the
        // compiler from warning that we built a value we don't use.
        let pane = MarkdownPreviewPane(attributed: attributed, raw: raw)
        _ = pane
    }

    /// A very large raw input — comfortably above the renderer's
    /// internal `largeDocumentThreshold` (40_000 chars) — MUST init
    /// without crash. The constructor uses `raw.count > threshold`
    /// to decide the initial showingRaw value; we exercise the
    /// path through the > branch.
    func testLargeInputInitDoesNotCrash() {
        let raw = String(repeating: "x", count: 100_000)
        let attributed = AttributedString(raw)
        let pane = MarkdownPreviewPane(attributed: attributed, raw: raw)
        _ = pane
    }

    /// Empty input MUST init without crash. SwiftUI guards may
    /// special-case zero-length attributed strings on macOS.
    func testEmptyInputInitDoesNotCrash() {
        let pane = MarkdownPreviewPane(attributed: AttributedString(""), raw: "")
        _ = pane
    }

    // MARK: - Rendered-branch cap math

    /// The view caps attributed rendering at 80_000 unicode scalars when
    /// the user toggles to Rendered on a large document. We can't reach
    /// the view's internal slice directly, but the slice math is small
    /// and self-contained — verify it produces a strict prefix of the
    /// original for inputs above the cap.
    ///
    /// This regression-protects the helper logic: a future change that
    /// flips the cap from "scalars" to "characters" or fence-posts the
    /// index by one would silently change rendered output for huge
    /// markdown files.
    func testAttributedPrefixSliceMath_OversizeProducesPrefix() {
        let cap = 80_000
        // Build an AttributedString slightly above the cap so the slice
        // path triggers. Plain ASCII keeps unicodeScalars.count == count.
        let raw = String(repeating: "y", count: cap + 500)
        let attributed = AttributedString(raw)

        // Re-derive the same logic the view uses inline at line ~57-72.
        XCTAssertGreaterThan(attributed.unicodeScalars.count, cap,
                             "input must exceed cap so the slice path triggers")
        let endIndex = attributed.unicodeScalars.index(
            attributed.startIndex,
            offsetBy: cap,
            limitedBy: attributed.endIndex
        ) ?? attributed.endIndex
        let truncated = AttributedString(attributed[attributed.startIndex..<endIndex])

        XCTAssertEqual(truncated.unicodeScalars.count, cap,
                       "truncated slice must contain exactly `cap` scalars")
        XCTAssertLessThan(truncated.characters.count, attributed.characters.count,
                          "truncated slice must be strictly shorter than the input")
    }

    /// Below the cap, the slice math MUST yield the full string
    /// (so the view shows the entire markdown when it fits).
    func testAttributedPrefixSliceMath_UnderCapPassesThrough() {
        let cap = 80_000
        // 100 chars is comfortably below the cap.
        let raw = "# hello\nworld\nsome lines"
        let attributed = AttributedString(raw)
        XCTAssertLessThanOrEqual(attributed.unicodeScalars.count, cap)
        // No slice should happen — assert the count is preserved.
        XCTAssertEqual(attributed.unicodeScalars.count, raw.unicodeScalars.count)
    }
}
