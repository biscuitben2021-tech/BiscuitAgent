import XCTest
@testable import Biscuits

/// Regression tests for the `MapsTool` input-validation guards.
///
/// Notable bug fix: 1024-char cap on `from`/`to` endpoints in
/// `maps_directions` / `maps_distance` so an LLM can't fire a
/// multi-megabyte geocode at CLGeocoder (which is rate-limited
/// globally per Apple ID; exhausting the quota silently breaks every
/// subsequent map call in the app).
@MainActor
final class MapsToolTests: XCTestCase {
    private var tool: MapsTool!

    override func setUp() async throws {
        try await super.setUp()
        tool = MapsTool()
    }

    override func tearDown() async throws {
        tool = nil
        try await super.tearDown()
    }

    // MARK: - 1024-char cap on `from` / `to`

    func testDirectionsRejectsOversizedFrom() async {
        let huge = String(repeating: "A", count: 1025)
        let result = await tool.executeStandard(input(
            "maps_directions",
            [
                "from": .string(huge),
                "to": .string("Times Square, NYC")
            ]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
        XCTAssertTrue(result.error?.message.contains("1024") == true,
                      "Expected 1024-char cap message, got: \(result.error?.message ?? "nil")")
    }

    func testDirectionsRejectsOversizedTo() async {
        let huge = String(repeating: "B", count: 1025)
        let result = await tool.executeStandard(input(
            "maps_directions",
            [
                "from": .string("Times Square, NYC"),
                "to": .string(huge)
            ]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
        XCTAssertTrue(result.error?.message.contains("1024") == true)
    }

    func testDistanceRejectsOversizedEndpoints() async {
        let huge = String(repeating: "X", count: 1025)
        let result = await tool.executeStandard(input(
            "maps_distance",
            [
                "from": .string(huge),
                "to": .string(huge)
            ]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    func testDirectionsRejectsMissingFromOrTo() async {
        let result = await tool.executeStandard(input(
            "maps_directions",
            ["from": .string("")]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
        let lower = result.error?.message.lowercased() ?? ""
        XCTAssertTrue(lower.contains("from") || lower.contains("to"),
                      "Expected from/to error, got: \(lower)")
    }

    // MARK: - Geocode input limits

    func testGeocodeRejectsOversizedAddress() async {
        let huge = String(repeating: "z", count: 1025)
        let result = await tool.executeStandard(input(
            "maps_geocode",
            ["address": .string(huge)]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    func testGeocodeRejectsEmptyAddress() async {
        let result = await tool.executeStandard(input(
            "maps_geocode",
            ["address": .string("")]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    // MARK: - Lat/Lon range

    func testReverseGeocodeRejectsOutOfRangeLatitude() async {
        let result = await tool.executeStandard(input(
            "maps_reverse_geocode",
            [
                "lat": .number(91.0),
                "lon": .number(0.0)
            ]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    func testReverseGeocodeRejectsOutOfRangeLongitude() async {
        let result = await tool.executeStandard(input(
            "maps_reverse_geocode",
            [
                "lat": .number(0.0),
                "lon": .number(181.0)
            ]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    // MARK: - Search input limits

    func testSearchRejectsEmptyQuery() async {
        let result = await tool.executeStandard(input(
            "maps_search",
            ["query": .string("")]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    func testSearchRejectsOversizedQuery() async {
        let huge = String(repeating: "q", count: 257)
        let result = await tool.executeStandard(input(
            "maps_search",
            ["query": .string(huge)]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    // MARK: - Unknown tool routing

    func testUnknownToolNameReturnsPermanentError() async {
        let result = await tool.executeStandard(input(
            "maps_nonsense",
            [:]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    // MARK: - Schema sanity

    func testToolDefinitionsAreEmittedForBothFormats() {
        let anth = tool.toolDefinitions(format: .anthropic)
        let oa = tool.toolDefinitions(format: .openAI)
        XCTAssertEqual(anth.count, 5)
        XCTAssertEqual(oa.count, 5)
        XCTAssertEqual(
            Set(anth.compactMap { $0["name"] as? String }),
            Set(["maps_geocode", "maps_reverse_geocode", "maps_search",
                 "maps_directions", "maps_distance"])
        )
    }

    func testAllMapsToolsAreReadOnly() {
        for name in tool.providedToolNames {
            XCTAssertTrue(tool.isReadOnly(name), "Maps tool \(name) should be read-only")
        }
    }

    // MARK: - Helpers

    private func input(_ name: String, _ params: [String: ToolValue]) -> AgentToolInput {
        AgentToolInput(toolName: name, parameters: params, context: .empty)
    }
}
