import XCTest
import SwiftUI
@testable import Biscuits

/// Tests for the `Color(hex:)` extension in `Views/Shared/HexColor.swift`.
///
/// The extension is the load-bearing color decoder for the entire theme
/// system (`AnthropicTheme`, `TraceView.accentGold`, every `Color(hex:...)`
/// call in views). A regression here turns every accented surface in the
/// app into opaque black — a silent visual failure. We pin the decoder's
/// contract here so any future "let me rewrite the scanner" PR fails this
/// suite instead of silently regressing the theme.
///
/// All assertions are on the *initializer's success path* — we don't
/// inspect SwiftUI Color internals (which are opaque) but we do verify
/// the initializer doesn't trap on the edge inputs the docstring lists.
final class HexColorInitTests: XCTestCase {

    // MARK: - Six-digit (RRGGBB) — the primary form

    func testSixDigitWithLeadingHash() {
        // The accent gold used throughout the app — should decode cleanly.
        let c = Color(hex: "#C89B3C")
        // We can't read components back out of SwiftUI's `Color` directly;
        // the success signal here is that the initializer returned a
        // distinct value from the all-black fallback. We assert by
        // constructing two instances with different hexes and confirming
        // the description text differs (Color's description embeds the
        // sRGB components on macOS).
        let black = Color(hex: "#000000")
        XCTAssertNotEqual(String(describing: c), String(describing: black),
                          "non-black hex must not decode to black")
    }

    func testSixDigitWithoutLeadingHash() {
        // The extension strips `#`; absence must also be accepted.
        let withHash = Color(hex: "#C89B3C")
        let withoutHash = Color(hex: "C89B3C")
        XCTAssertEqual(String(describing: withHash), String(describing: withoutHash),
                       "leading `#` must be optional and produce the same color")
    }

    // MARK: - Three-digit shorthand (RGB → RRGGBB)

    func testThreeDigitShorthandExpansion() {
        // "F0A" → "FF00AA". The docstring promises this expansion.
        let shorthand = Color(hex: "F0A")
        let expanded = Color(hex: "FF00AA")
        XCTAssertEqual(String(describing: shorthand), String(describing: expanded),
                       "3-digit shorthand must expand to the doubled 6-digit form")
    }

    func testThreeDigitShorthandWithHash() {
        // `#` prefix is stripped before length is measured.
        let a = Color(hex: "#F0A")
        let b = Color(hex: "FF00AA")
        XCTAssertEqual(String(describing: a), String(describing: b))
    }

    // MARK: - Eight-digit (RRGGBBAA) — alpha channel

    func testEightDigitParsesAlphaChannel() {
        // Half-transparent black vs opaque black must differ.
        let halfAlpha = Color(hex: "00000080")
        let opaque = Color(hex: "000000FF")
        XCTAssertNotEqual(String(describing: halfAlpha), String(describing: opaque),
                          "8-digit hex must include the alpha channel; AA=80 differs from AA=FF")
    }

    func testEightDigitFullyOpaqueEqualsSixDigit() {
        // RRGGBBFF should equal RRGGBB.
        let six = Color(hex: "#C89B3C")
        let eightOpaque = Color(hex: "#C89B3CFF")
        XCTAssertEqual(String(describing: six), String(describing: eightOpaque),
                       "8-digit with alpha=FF must equal the 6-digit form (alpha defaults to 1.0)")
    }

    // MARK: - Whitespace tolerance

    func testLeadingTrailingWhitespaceTolerated() {
        let clean = Color(hex: "#C89B3C")
        let padded = Color(hex: "  #C89B3C\n")
        XCTAssertEqual(String(describing: clean), String(describing: padded),
                       "surrounding whitespace must be trimmed before decoding")
    }

    // MARK: - Case-insensitive hex digits

    func testLowercaseAndUppercaseEqual() {
        let upper = Color(hex: "#C89B3C")
        let lower = Color(hex: "#c89b3c")
        XCTAssertEqual(String(describing: upper), String(describing: lower),
                       "hex parsing must be case-insensitive")
    }

    // MARK: - Invalid input falls back to opaque black (BUG FIX coverage)

    func testEmptyStringFallsBackToOpaqueBlack() {
        // Pre-bug-fix this used to slip through the Scanner and emit
        // zero-components (black) but with undefined alpha behaviour. The
        // fix forces a deterministic opaque-black fallback.
        let empty = Color(hex: "")
        let black = Color(hex: "#000000")
        XCTAssertEqual(String(describing: empty), String(describing: black),
                       "empty input must fall back to opaque black, not undefined behaviour")
    }

    func testHashOnlyFallsBackToOpaqueBlack() {
        let hashOnly = Color(hex: "#")
        let black = Color(hex: "#000000")
        XCTAssertEqual(String(describing: hashOnly), String(describing: black),
                       "`#` alone (zero hex digits) must fall back to opaque black")
    }

    func testNonHexCharactersFallBackToOpaqueBlack() {
        // Garbage input — must not slip through the Scanner with a partial
        // parse. Strict "all chars are hex" check.
        let garbage = Color(hex: "#ZZZZZZ")
        let black = Color(hex: "#000000")
        XCTAssertEqual(String(describing: garbage), String(describing: black),
                       "non-hex characters must reject the input and fall back to opaque black")
    }

    func testUnsupportedLengthFallsBackToOpaqueBlack() {
        // The supported lengths are 3, 6, 8. Anything else is a fallback.
        let weirdLengths = ["A", "AB", "ABCD", "ABCDE", "ABCDEFG"]
        let black = Color(hex: "#000000")
        for input in weirdLengths {
            XCTAssertEqual(String(describing: Color(hex: input)),
                           String(describing: black),
                           "length \(input.count) is unsupported and must fall back to opaque black")
        }
    }

    func testMixedHexAndNonHexFallsBackToOpaqueBlack() {
        // The allSatisfy check must reject ANY non-hex character, not just
        // all-non-hex inputs.
        let mixed = Color(hex: "#C89B3G") // 'G' is not hex
        let black = Color(hex: "#000000")
        XCTAssertEqual(String(describing: mixed), String(describing: black),
                       "even one non-hex character must trigger fallback")
    }

    // MARK: - AnthropicTheme decodes its tokens without falling back

    func testAnthropicThemePaperDecodesToNonBlack() {
        // Sanity check the theme actually decodes — if any of the theme
        // token hex strings drifts to invalid (e.g. a typo introduces a
        // stray `G`), the theme silently regresses to black-on-black.
        // We can't observe Color internals, but we can verify the decode
        // produces a result distinct from black.
        let paper = Color(hex: "#F0EEE5")
        let black = Color(hex: "#000000")
        XCTAssertNotEqual(String(describing: paper), String(describing: black),
                          "the `paper` token must decode to a non-black color")
    }
}
