import XCTest
@testable import Biscuits

/// Regression tests for `SpreadsheetTool` covering recent bug fixes:
///   1. Chart column index validation (`categories_column` and entries in
///      `data_columns` must be non-negative and within the header count).
///      Previously a negative index would trap inside
///      `XLSXWriter.colLetter` and an out-of-range positive index would
///      produce a broken chart reference that Excel silently rejects.
///   2. Filename traversal rejection in `spreadsheet_read` — `/`, `\`,
///      `..`, and any prefix-`..` are rejected up-front for cleaner
///      errors than the bridge-layer rejection that would otherwise fire.
@MainActor
final class SpreadsheetToolFilenameTests: XCTestCase {
    private var tempDir: URL!
    private var previousAgentOSRoot: String?
    private var bridge: AgentOSBridge!
    private var settingsStore: BiscuitsSettingsStore!
    private var organizer: WorkspaceOrganizer!
    private var tool: SpreadsheetTool!

    override func setUp() async throws {
        try await super.setUp()
        previousAgentOSRoot = UserDefaults.standard.string(
            forKey: AgentOSPaths.rootPathDefaultsKey
        )
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AgentOSPaths.setRoot(tempDir)

        bridge = AgentOSBridge()
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        organizer = WorkspaceOrganizer(bridge: bridge, settingsStore: settingsStore)
        tool = SpreadsheetTool(organizer: organizer, bridge: bridge)
    }

    override func tearDown() async throws {
        tool = nil
        organizer = nil
        settingsStore = nil
        bridge = nil
        if let previousAgentOSRoot {
            UserDefaults.standard.set(previousAgentOSRoot,
                                      forKey: AgentOSPaths.rootPathDefaultsKey)
        } else {
            AgentOSPaths.clearRoot()
        }
        previousAgentOSRoot = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Filename traversal rejection (spreadsheet_read)

    func testSpreadsheetReadRejectsSlashTraversal() async {
        let result = await tool.execute(ToolCall(
            name: "spreadsheet_read",
            arguments: ["filename": .string("../etc/passwd")]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.lowercased().contains("invalid 'filename'"),
                      "Expected traversal rejection, got: \(result.content)")
    }

    func testSpreadsheetReadRejectsForwardSlashInName() async {
        let result = await tool.execute(ToolCall(
            name: "spreadsheet_read",
            arguments: ["filename": .string("subdir/report.xlsx")]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.lowercased().contains("invalid"),
                      "Expected slash rejection, got: \(result.content)")
    }

    func testSpreadsheetReadRejectsBackslashInName() async {
        let result = await tool.execute(ToolCall(
            name: "spreadsheet_read",
            arguments: ["filename": .string("subdir\\report.xlsx")]
        ))
        XCTAssertTrue(result.isError)
    }

    func testSpreadsheetReadRejectsExactDoubleDot() async {
        let result = await tool.execute(ToolCall(
            name: "spreadsheet_read",
            arguments: ["filename": .string("..")]
        ))
        XCTAssertTrue(result.isError)
    }

    func testSpreadsheetReadRejectsLeadingDoubleDot() async {
        let result = await tool.execute(ToolCall(
            name: "spreadsheet_read",
            arguments: ["filename": .string("..hidden")]
        ))
        XCTAssertTrue(result.isError)
    }

    func testSpreadsheetReadRejectsEmptyFilename() async {
        let result = await tool.execute(ToolCall(
            name: "spreadsheet_read",
            arguments: ["filename": .string("   ")]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.lowercased().contains("missing"))
    }

    // MARK: - Chart column validation (spreadsheet_create)

    func testCreateRejectsNegativeCategoriesColumn() async {
        let payload = #"""
        {
          "filename": "neg.xlsx",
          "sheets": [
            {
              "name": "Data",
              "headers": ["A", "B"],
              "rows": [["x", 1]],
              "chart": {
                "type": "bar",
                "categories_column": -1,
                "data_columns": [1]
              }
            }
          ]
        }
        """#
        let result = await tool.execute(ToolCall(
            name: "spreadsheet_create",
            arguments: ["data": .string(payload)]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.lowercased().contains("categories_column"),
                      "Expected categories_column range error, got: \(result.content)")
    }

    func testCreateRejectsOutOfRangeCategoriesColumn() async {
        let payload = #"""
        {
          "filename": "oob.xlsx",
          "sheets": [
            {
              "name": "Data",
              "headers": ["A", "B"],
              "rows": [["x", 1]],
              "chart": {
                "type": "bar",
                "categories_column": 5,
                "data_columns": [1]
              }
            }
          ]
        }
        """#
        let result = await tool.execute(ToolCall(
            name: "spreadsheet_create",
            arguments: ["data": .string(payload)]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.lowercased().contains("range")
                      || result.content.lowercased().contains("categories_column"),
                      "Expected out-of-range error, got: \(result.content)")
    }

    func testCreateRejectsNegativeDataColumn() async {
        let payload = #"""
        {
          "filename": "negdata.xlsx",
          "sheets": [
            {
              "name": "Data",
              "headers": ["A", "B"],
              "rows": [["x", 1]],
              "chart": {
                "type": "bar",
                "categories_column": 0,
                "data_columns": [-1]
              }
            }
          ]
        }
        """#
        let result = await tool.execute(ToolCall(
            name: "spreadsheet_create",
            arguments: ["data": .string(payload)]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.lowercased().contains("data_columns"))
    }

    func testCreateRejectsOutOfRangeDataColumn() async {
        let payload = #"""
        {
          "filename": "oobdata.xlsx",
          "sheets": [
            {
              "name": "Data",
              "headers": ["A", "B"],
              "rows": [["x", 1]],
              "chart": {
                "type": "bar",
                "categories_column": 0,
                "data_columns": [10]
              }
            }
          ]
        }
        """#
        let result = await tool.execute(ToolCall(
            name: "spreadsheet_create",
            arguments: ["data": .string(payload)]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.lowercased().contains("data_columns"))
    }

    func testCreateRejectsUnknownChartType() async {
        let payload = #"""
        {
          "filename": "x.xlsx",
          "sheets": [
            {
              "name": "Data",
              "headers": ["A", "B"],
              "rows": [["x", 1]],
              "chart": {
                "type": "spiral",
                "categories_column": 0,
                "data_columns": [1]
              }
            }
          ]
        }
        """#
        let result = await tool.execute(ToolCall(
            name: "spreadsheet_create",
            arguments: ["data": .string(payload)]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.lowercased().contains("chart"))
    }

    // MARK: - Tool definitions sanity

    func testToolDefinitionsExposeThreeTools() {
        let defs = tool.toolDefinitions(format: .anthropic)
        XCTAssertEqual(defs.count, 3)
        XCTAssertEqual(
            Set(defs.compactMap { $0["name"] as? String }),
            Set(["spreadsheet_create", "spreadsheet_read", "spreadsheet_list"])
        )
    }

    func testReadAndListAreReadOnlyButCreateIsNot() {
        XCTAssertTrue(tool.isReadOnly("spreadsheet_read"))
        XCTAssertTrue(tool.isReadOnly("spreadsheet_list"))
        XCTAssertFalse(tool.isReadOnly("spreadsheet_create"))
    }
}
