import XCTest
@testable import Biscuits

/// Regression tests for `XLSXWriter`.
///
/// Covers two recent bug fixes:
///   1. `colLetter(_:)` clamps negative indices to "A" so the
///      `UnicodeScalar(...)!` force-unwrap can never trap on a negative
///      modulus result.
///   2. `sheetNameRef(_:)` no longer double-doubles apostrophes — the prior
///      implementation ran `&apos;` → `''` AND `'` → `''`, mangling
///      `O'Reilly` into `O''''Reilly` and breaking Excel formula refs.
final class XLSXWriterTests: XCTestCase {

    // MARK: - colLetter clamping

    func testColLetterReturnsAForZero() {
        XCTAssertEqual(XLSXWriter.colLetter(0), "A")
    }

    func testColLetterReturnsZForTwentyFive() {
        XCTAssertEqual(XLSXWriter.colLetter(25), "Z")
    }

    func testColLetterRollsOverToAA() {
        XCTAssertEqual(XLSXWriter.colLetter(26), "AA")
    }

    func testColLetterHandlesLargerColumns() {
        // 27 → AB, 51 → AZ, 52 → BA
        XCTAssertEqual(XLSXWriter.colLetter(27), "AB")
        XCTAssertEqual(XLSXWriter.colLetter(51), "AZ")
        XCTAssertEqual(XLSXWriter.colLetter(52), "BA")
    }

    func testColLetterClampsNegativeIndexToA() {
        // BUG FIX: pre-clamp this would attempt `UnicodeScalar(65 + n % 26)!`
        // with a negative modulus result and trap.
        XCTAssertEqual(XLSXWriter.colLetter(-1), "A")
        XCTAssertEqual(XLSXWriter.colLetter(-1000), "A")
        XCTAssertEqual(XLSXWriter.colLetter(Int.min), "A")
    }

    // MARK: - Build invariants

    func testBuildEmptySheetsThrowsNoSheets() {
        XCTAssertThrowsError(try XLSXWriter.build(sheets: [])) { err in
            guard let xlsxErr = err as? XLSXError, case .noSheets = xlsxErr else {
                XCTFail("Expected XLSXError.noSheets, got \(err)")
                return
            }
        }
    }

    func testBuildSingleSheetProducesValidZipMagic() throws {
        let sheet = XLSXWriter.Sheet(
            name: "Data",
            headers: ["Name", "Score"],
            rows: [
                [.string("Alice"), .number(95)],
                [.string("Bob"), .number(80)]
            ]
        )
        let data = try XLSXWriter.build(sheets: [sheet])
        XCTAssertGreaterThan(data.count, 0)
        // PK\x03\x04 is the standard local-file-header signature for a ZIP archive.
        XCTAssertEqual(Array(data.prefix(4)), [0x50, 0x4B, 0x03, 0x04])
    }

    func testBuildSheetWithApostropheNameDoesNotDoubleDoubleApostrophes() throws {
        // BUG FIX: previously a sheet named "O'Reilly" + chart would produce a
        // formula ref like 'O''''Reilly'!$A$1, breaking the workbook.
        let sheet = XLSXWriter.Sheet(
            name: "O'Reilly",
            headers: ["Month", "Sales"],
            rows: [
                [.string("Jan"), .number(100)],
                [.string("Feb"), .number(120)]
            ],
            chart: XLSXWriter.ChartConfig(
                type: .bar,
                title: "Revenue",
                categoriesColumn: 0,
                dataColumns: [1]
            )
        )
        let data = try XLSXWriter.build(sheets: [sheet])
        let blob = String(data: data, encoding: .isoLatin1) ?? ""

        // The chart XML must include `'O''Reilly'!` (single pair of doubled
        // apostrophes) — never `O''''Reilly` (four apostrophes).
        XCTAssertTrue(blob.contains("'O''Reilly'!$"),
                      "Chart formula ref should contain a single doubled apostrophe.")
        XCTAssertFalse(blob.contains("O''''Reilly"),
                       "Chart formula ref must NOT contain four consecutive apostrophes.")
    }

    func testBuildHandlesNonFiniteNumbersWithoutTrapping() throws {
        // The number-cell render path used to call `Int(n)` directly, which
        // traps on NaN / ±Infinity. Verify the build no longer crashes.
        let sheet = XLSXWriter.Sheet(
            name: "Edge",
            headers: ["v"],
            rows: [
                [.number(.nan)],
                [.number(.infinity)],
                [.number(-.infinity)],
                [.number(Double(Int.max))],
                [.number(42.5)]
            ]
        )
        XCTAssertNoThrow(try XLSXWriter.build(sheets: [sheet]))
    }
}
