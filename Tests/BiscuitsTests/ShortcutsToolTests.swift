import XCTest
@testable import Biscuits

/// Regression tests for the `ShortcutsTool` input-validation guards.
///
/// Notable bug fix: leading '-' rejection so a crafted shortcut name like
/// '-h' or '--help' cannot be re-interpreted as a CLI flag by
/// `/usr/bin/shortcuts` when positioned as the second argv element.
/// (Same option-smuggling class as the DockerTool / PackageManagerTool /
/// SSHTool leading-dash guards.)
@MainActor
final class ShortcutsToolTests: XCTestCase {
    private var tool: ShortcutsTool!

    override func setUp() async throws {
        try await super.setUp()
        tool = ShortcutsTool()
    }

    override func tearDown() async throws {
        tool = nil
        try await super.tearDown()
    }

    // MARK: - Leading-dash rejection (option smuggling)

    func testShortcutsRunRejectsLeadingDashName() async {
        let result = await tool.executeStandard(input(
            "shortcuts_run",
            ["name": .string("-h")]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
        XCTAssertTrue(result.error?.message.lowercased().contains("'-'") == true
                      || result.error?.message.lowercased().contains("flag") == true,
                      "Expected leading-dash rejection, got: \(result.error?.message ?? "nil")")
    }

    func testShortcutsRunRejectsDoubleDashName() async {
        let result = await tool.executeStandard(input(
            "shortcuts_run",
            ["name": .string("--help")]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    // MARK: - Other 'name' validations

    func testShortcutsRunRejectsEmptyName() async {
        let result = await tool.executeStandard(input(
            "shortcuts_run",
            ["name": .string("")]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    func testShortcutsRunRejectsOversizedName() async {
        let huge = String(repeating: "a", count: 257)
        let result = await tool.executeStandard(input(
            "shortcuts_run",
            ["name": .string(huge)]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    func testShortcutsRunRejectsControlCharactersInName() async {
        let result = await tool.executeStandard(input(
            "shortcuts_run",
            ["name": .string("evil\u{0007}name")]
        ))
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.error?.message.lowercased().contains("control") == true)
    }

    func testShortcutsRunRejectsOversizedInput() async {
        let huge = String(repeating: "x", count: ShortcutsTool.maxInputBytes + 1)
        let result = await tool.executeStandard(input(
            "shortcuts_run",
            [
                "name": .string("MyShortcut"),
                "input": .string(huge)
            ]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
        XCTAssertTrue(result.error?.message.lowercased().contains("input too large") == true)
    }

    // MARK: - Output sanitization

    func testSanitizeOutputStripsAsciiControlCharsButKeepsTabAndNewline() {
        let input = "ok\u{0007}\nline2\twith\u{007F}delete"
        let cleaned = ShortcutsTool.sanitizeOutput(input)
        XCTAssertFalse(cleaned.contains("\u{0007}"))
        XCTAssertFalse(cleaned.contains("\u{007F}"))
        XCTAssertTrue(cleaned.contains("\n"))
        XCTAssertTrue(cleaned.contains("\t"))
    }

    func testSanitizeOutputCapsAtMaxBytes() {
        let big = String(repeating: "a", count: ShortcutsTool.maxOutputBytes * 2)
        let cleaned = ShortcutsTool.sanitizeOutput(big)
        XCTAssertLessThanOrEqual(
            cleaned.utf8.count,
            ShortcutsTool.maxOutputBytes + 200, // small fudge for the trailing marker
            "Sanitized output should not exceed the byte cap (plus marker)."
        )
        XCTAssertTrue(cleaned.contains("[truncated"),
                      "Sanitized over-cap output must include a truncation marker.")
    }

    // MARK: - Tool definitions schema sanity

    func testToolDefinitionsAnthropicAndOpenAIShapes() {
        let anth = tool.toolDefinitions(format: .anthropic)
        XCTAssertEqual(anth.count, 2)
        XCTAssertEqual(
            Set(anth.compactMap { $0["name"] as? String }),
            ["shortcuts_list", "shortcuts_run"]
        )

        let oa = tool.toolDefinitions(format: .openAI)
        XCTAssertEqual(oa.count, 2)
        for def in oa {
            XCTAssertEqual(def["type"] as? String, "function")
        }
    }

    func testIsReadOnlyOnlyForList() {
        XCTAssertTrue(tool.isReadOnly("shortcuts_list"))
        XCTAssertFalse(tool.isReadOnly("shortcuts_run"))
    }

    // MARK: - Helpers

    private func input(_ name: String, _ params: [String: ToolValue]) -> AgentToolInput {
        AgentToolInput(toolName: name, parameters: params, context: .empty)
    }
}
