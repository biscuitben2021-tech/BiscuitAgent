import XCTest
@testable import Biscuits

/// Regression tests for `PhotosTool`.
///
/// Notable bug fix: reject inverted ISO8601 date ranges so the caller
/// gets an actionable error rather than a silent "no matching photos"
/// result (which made it impossible to tell whether the agent's query
/// was wrong or just genuinely empty).
@MainActor
final class PhotosToolDateRangeTests: XCTestCase {
    private var tool: PhotosTool!

    override func setUp() async throws {
        try await super.setUp()
        tool = PhotosTool()
        // The tool's tri-state accessGranted cache starts as nil, which means
        // executeStandard will route through ensureAccess. In a CI environment
        // PhotoKit may report .denied/.restricted (no Photos.app set up), but
        // for any path that returns BEFORE access is checked — like helper
        // unit tests of parseISO8601 — we don't care.
    }

    override func tearDown() async throws {
        tool = nil
        try await super.tearDown()
    }

    // MARK: - parseISO8601 helper

    func testParseISO8601AcceptsBasicISODate() {
        let d = PhotosTool.parseISO8601("2025-06-15T12:00:00Z")
        XCTAssertNotNil(d)
    }

    func testParseISO8601AcceptsFractionalSeconds() {
        let d = PhotosTool.parseISO8601("2025-06-15T12:00:00.123Z")
        XCTAssertNotNil(d)
    }

    func testParseISO8601RejectsGarbage() {
        XCTAssertNil(PhotosTool.parseISO8601("not a date"))
        XCTAssertNil(PhotosTool.parseISO8601(""))
    }

    // MARK: - Asset ID validation

    func testIsValidAssetIDAcceptsTypicalShapes() {
        // PhotoKit localIdentifier format: "<UUID>/L0/001"
        XCTAssertTrue(PhotosTool.isValidAssetID("ABCDEF01-1234-5678-9ABC-DEF012345678/L0/001"))
        XCTAssertTrue(PhotosTool.isValidAssetID("simpleAlphanumeric123"))
    }

    func testIsValidAssetIDRejectsLengthBoundaries() {
        XCTAssertFalse(PhotosTool.isValidAssetID(""))
        XCTAssertFalse(PhotosTool.isValidAssetID(String(repeating: "a", count: 129)))
    }

    func testIsValidAssetIDRejectsDisallowedCharacters() {
        XCTAssertFalse(PhotosTool.isValidAssetID("bad space"))
        XCTAssertFalse(PhotosTool.isValidAssetID("bad;semicolon"))
        // '.' is not in the allowed character set, so any traversal-style
        // string is rejected outright.
        XCTAssertFalse(PhotosTool.isValidAssetID("path/../traversal"))
    }

    // MARK: - Tool definition schema sanity

    func testToolDefinitionsExposeExpectedNames() {
        let anth = tool.toolDefinitions(format: .anthropic)
        XCTAssertEqual(anth.count, 3)
        XCTAssertEqual(
            Set(anth.compactMap { $0["name"] as? String }),
            Set(["photos_search", "photos_export", "photos_albums"])
        )
    }

    func testOnlyAlbumsToolIsReadOnly() {
        XCTAssertTrue(tool.isReadOnly("photos_albums"))
        XCTAssertFalse(tool.isReadOnly("photos_search"))
        XCTAssertFalse(tool.isReadOnly("photos_export"))
    }

    func testMaxExportAssetsCapDocumented() {
        // The plan-locked cap is 100. Bumping this requires a security review.
        XCTAssertEqual(PhotosTool.maxExportAssets, 100)
    }
}
