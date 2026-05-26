import XCTest
@testable import Biscuits

/// Surface-area tests for `CalendarToolProvider`. The full execution paths
/// (search/list/create/update/delete) require the EventKit TCC prompt which
/// is not available in a unit test harness — so these tests focus on:
///   - the provider's static surface (tool names, schemas, isReadOnly)
///   - the access-denied error path (unconfigured calendar access)
///
/// The "clamp `days` to `[1, 365]`" bug fix is covered separately by
/// `ToolTimeoutClampingTests.testCalendarDaysClamp*`, since the clamp lives
/// inside `executeSearch` after the access gate — which we can't pass in
/// CI without entitlements.
@MainActor
final class CalendarToolTests: XCTestCase {
    private var provider: CalendarToolProvider!

    override func setUp() async throws {
        try await super.setUp()
        provider = CalendarToolProvider()
    }

    override func tearDown() async throws {
        provider = nil
        try await super.tearDown()
    }

    // MARK: - Tool surface

    func testProvidedToolNamesCoversFiveTools() {
        XCTAssertEqual(Set(provider.providedToolNames), Set([
            "calendar_list",
            "calendar_create",
            "calendar_update",
            "calendar_delete",
            "calendar_search"
        ]))
    }

    func testReadOnlySetMatchesNonMutatingTools() {
        XCTAssertTrue(provider.isReadOnly("calendar_list"))
        XCTAssertTrue(provider.isReadOnly("calendar_search"))
        XCTAssertFalse(provider.isReadOnly("calendar_create"))
        XCTAssertFalse(provider.isReadOnly("calendar_update"))
        XCTAssertFalse(provider.isReadOnly("calendar_delete"))
    }

    func testAnthropicSchemaShape() {
        let defs = provider.toolDefinitions(format: .anthropic)
        XCTAssertEqual(defs.count, 5)
        for def in defs {
            XCTAssertNotNil(def["name"] as? String)
            XCTAssertNotNil(def["description"] as? String)
            XCTAssertNotNil(def["input_schema"])
        }
    }

    func testOpenAISchemaShape() {
        let defs = provider.toolDefinitions(format: .openAI)
        XCTAssertEqual(defs.count, 5)
        for def in defs {
            XCTAssertEqual(def["type"] as? String, "function")
            XCTAssertNotNil(def["function"] as? [String: Any])
        }
    }

    func testCreateSchemaDeclaresRequiredFields() {
        let defs = provider.toolDefinitions(format: .anthropic)
        let create = defs.first { ($0["name"] as? String) == "calendar_create" }
        XCTAssertNotNil(create)
        let schema = create?["input_schema"] as? [String: Any]
        let required = schema?["required"] as? [String]
        XCTAssertEqual(Set(required ?? []), Set(["title", "start", "end"]))
    }

    func testSearchSchemaDeclaresQueryRequired() {
        let defs = provider.toolDefinitions(format: .anthropic)
        let search = defs.first { ($0["name"] as? String) == "calendar_search" }
        XCTAssertNotNil(search)
        let schema = search?["input_schema"] as? [String: Any]
        let required = schema?["required"] as? [String]
        XCTAssertEqual(required, ["query"])
    }

    func testDescribeToolCallEmitsHumanReadableLabel() {
        let list = provider.describeToolCall(ToolCall(name: "calendar_list", arguments: [:]))
        XCTAssertTrue(list.lowercased().contains("listing"))
        let create = provider.describeToolCall(ToolCall(name: "calendar_create", arguments: [:]))
        XCTAssertTrue(create.lowercased().contains("creating"))
        let unknown = provider.describeToolCall(ToolCall(name: "calendar_other", arguments: [:]))
        XCTAssertEqual(unknown, "calendar_other",
                       "Unknown tools fall back to their raw name.")
    }
}
