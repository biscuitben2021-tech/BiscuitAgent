import Foundation

/// Agent-facing MCP provider for spreadsheet generation. Three tools:
///
///  * `spreadsheet_create` — Build a new `.xlsx` file with headers, rows,
///     and an optional embedded chart. Fully offline, no API or OAuth.
///  * `spreadsheet_read`   — Read back the contents of a previously created
///     spreadsheet as structured text.
///  * `spreadsheet_list`   — List all `.xlsx` files in the workspace.
///
/// Data flows through a single JSON `data` string argument (same pattern
/// as `VisualizationTool`) so nested arrays survive the `ToolValue` bridge.
/// The XLSX is written via `WorkspaceOrganizer` and a JSON sidecar is
/// stored alongside for fast reads without XLSX parsing.
@MainActor
final class SpreadsheetTool: VMAppToolProvider {
    private let organizer: WorkspaceOrganizer
    private let bridge: LinuxBridge

    init(organizer: WorkspaceOrganizer, bridge: LinuxBridge) {
        self.organizer = organizer
        self.bridge = bridge
    }

    // MARK: - VMAppToolProvider

    var appID: String { "spreadsheet" }

    var providedToolNames: [String] {
        ["spreadsheet_create", "spreadsheet_read", "spreadsheet_list"]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        switch toolName {
        case "spreadsheet_read", "spreadsheet_list": return true
        default: return false
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "spreadsheet_create":
            let filename = extractFilename(from: call.arguments["data"]?.stringValue)
            return "Creating spreadsheet \(filename ?? "")"
        case "spreadsheet_read":
            return "Reading spreadsheet \(call.arguments["filename"]?.stringValue ?? "")"
        case "spreadsheet_list":
            return "Listing spreadsheets"
        default:
            return call.name
        }
    }

    // MARK: - Tool Definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [
            MCPToolHelper.tool(
                name: "spreadsheet_create",
                description: """
                Create a new Excel spreadsheet (.xlsx) with headers, data rows, \
                and an optional embedded chart. Works fully offline — no API or \
                OAuth needed. The file is saved to the workspace Documents folder.

                The `data` argument is a JSON string with this shape:
                {
                  "filename": "report.xlsx",
                  "sheets": [
                    {
                      "name": "Sales",
                      "headers": ["Month", "Revenue", "Expenses"],
                      "rows": [
                        ["January", 50000, 30000],
                        ["February", 55000, 32000]
                      ],
                      "chart": {
                        "type": "bar",
                        "title": "Monthly Revenue",
                        "categories_column": 0,
                        "data_columns": [1, 2]
                      }
                    }
                  ]
                }

                Supported cell values: strings (quoted), numbers (unquoted), \
                booleans (true/false), formulas (prefix with =, e.g. "=SUM(B2:B5)").

                Chart types: "bar", "line", "pie", "area", "scatter".
                - categories_column: 0-based index of the column used for \
                  X-axis labels (or pie slice labels).
                - data_columns: array of 0-based column indices whose values \
                  become chart series.

                Multiple sheets are supported — just add more objects to the \
                "sheets" array. Each sheet can have its own chart.
                """,
                schema: MCPToolHelper.schema(properties: [
                    "data": MCPToolHelper.stringProp(
                        "JSON string describing the spreadsheet (filename, sheets with headers/rows, optional chart config)."
                    )
                ], required: ["data"]),
                format: format
            ),

            MCPToolHelper.tool(
                name: "spreadsheet_read",
                description: """
                Read the contents of a spreadsheet in the workspace. Returns \
                the data as a formatted text table. Only reads spreadsheets \
                that were created with spreadsheet_create.
                """,
                schema: MCPToolHelper.schema(properties: [
                    "filename": MCPToolHelper.stringProp(
                        "Filename of the spreadsheet (e.g. 'report.xlsx'). Looked up under /root/Workspace/Documents/."
                    )
                ], required: ["filename"]),
                format: format
            ),

            MCPToolHelper.tool(
                name: "spreadsheet_list",
                description: """
                List all .xlsx spreadsheet files in the workspace Documents \
                folder. Returns filenames and sizes.
                """,
                schema: MCPToolHelper.schema(properties: [:]),
                format: format
            )
        ]
    }

    // MARK: - Execution

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        switch call.name {
        case "spreadsheet_create":  return await executeCreate(call)
        case "spreadsheet_read":    return await executeRead(call)
        case "spreadsheet_list":    return await executeList(call)
        default:
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Unknown spreadsheet tool: \(call.name)",
                                     isError: true)
        }
    }

    // MARK: - Create

    private func executeCreate(_ call: ToolCall) async -> ToolResultPayload {
        guard let jsonString = call.arguments["data"]?.stringValue,
              !jsonString.isEmpty else {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Missing 'data' argument.",
                                     isError: true)
        }

        // Parse the JSON payload
        let spec: SpreadsheetSpec
        do {
            spec = try parseSpec(jsonString)
        } catch {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Invalid data: \(error.localizedDescription)",
                                     isError: true)
        }

        // Convert to XLSXWriter types
        let xlsxSheets: [XLSXWriter.Sheet]
        do {
            xlsxSheets = try spec.sheets.map { s in
                let rows = s.rows.map { row in
                    row.map { cell -> XLSXWriter.CellValue in
                        switch cell {
                        case .string(let v):
                            if v.hasPrefix("=") { return .formula(String(v.dropFirst())) }
                            return .string(v)
                        case .number(let n): return .number(n)
                        case .bool(let b):   return .boolean(b)
                        case .null:          return .empty
                        }
                    }
                }
                var chart: XLSXWriter.ChartConfig? = nil
                if let cc = s.chart {
                    guard let ct = XLSXWriter.ChartConfig.ChartType(rawValue: cc.type) else {
                        throw XLSXError.invalidData("Unknown chart type '\(cc.type)'. Use: bar, line, pie, area, scatter.")
                    }
                    chart = XLSXWriter.ChartConfig(
                        type: ct,
                        title: cc.title ?? "",
                        categoriesColumn: cc.categoriesColumn,
                        dataColumns: cc.dataColumns
                    )
                }
                return XLSXWriter.Sheet(
                    name: s.name ?? "Sheet\(spec.sheets.firstIndex(where: { $0 === s })! + 1)",
                    headers: s.headers,
                    rows: rows,
                    chart: chart
                )
            }
        } catch {
            return ToolResultPayload(toolCallID: call.id,
                                     content: error.localizedDescription,
                                     isError: true)
        }

        // Build XLSX bytes
        let xlsxData: Data
        do {
            xlsxData = try XLSXWriter.build(sheets: xlsxSheets)
        } catch {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Failed to build XLSX: \(error.localizedDescription)",
                                     isError: true)
        }

        // Ensure filename ends with .xlsx
        var filename = spec.filename ?? "spreadsheet_\(Int(Date().timeIntervalSince1970)).xlsx"
        if !filename.lowercased().hasSuffix(".xlsx") { filename += ".xlsx" }
        let sanitized = sanitizeFilename(filename)

        // Save XLSX to workspace
        let vmPath: String
        do {
            vmPath = try await organizer.save(kind: .document, filename: sanitized, data: xlsxData)
        } catch {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Failed to save: \(error.localizedDescription)",
                                     isError: true)
        }

        // Save JSON sidecar for fast reads
        let sidecarData = Data(jsonString.utf8)
        try? await organizer.save(kind: .document, filename: sanitized + ".meta.json", data: sidecarData)

        let sizeKB = xlsxData.count / 1024
        let sheetSummary = xlsxSheets.map { s in
            var desc = "\(s.name): \(s.headers.count) cols × \(s.rows.count) rows"
            if s.chart != nil { desc += " + \(s.chart!.type.rawValue) chart" }
            return desc
        }.joined(separator: "\n  ")

        return ToolResultPayload(
            toolCallID: call.id,
            content: """
            Created \(sanitized) (\(sizeKB) KB) at \(vmPath)
            Sheets:
              \(sheetSummary)
            """
        )
    }

    // MARK: - Read

    private func executeRead(_ call: ToolCall) async -> ToolResultPayload {
        guard var filename = call.arguments["filename"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !filename.isEmpty else {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Missing 'filename' argument.",
                                     isError: true)
        }
        // BUG FIX: validate filename is a single path component — no '/' or
        // '..' allowed. AgentOSFilesystem would already reject traversal at
        // the bridge layer, but failing fast here gives a cleaner error and
        // keeps the implied invariant ("filename is a Documents/-relative
        // bare filename") locally enforced.
        guard filename.count <= 255,
              !filename.contains("/"),
              !filename.contains("\\"),
              filename != "..",
              !filename.hasPrefix("..") else {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Invalid 'filename' — must be a single path component without slashes.",
                                     isError: true)
        }
        if !filename.lowercased().hasSuffix(".xlsx") { filename += ".xlsx" }

        let metaPath = "/root/Workspace/Documents/\(filename).meta.json"
        guard await bridge.exists(metaPath) else {
            // Check if the xlsx exists without meta
            let xlsxPath = "/root/Workspace/Documents/\(filename)"
            if await bridge.exists(xlsxPath) {
                return ToolResultPayload(
                    toolCallID: call.id,
                    content: "\(filename) exists but has no readable metadata. Only spreadsheets created with spreadsheet_create can be read back."
                )
            }
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Spreadsheet not found: \(filename)",
                                     isError: true)
        }

        // Read the sidecar JSON
        let jsonContent: String
        do {
            jsonContent = try await bridge.readFile(metaPath)
        } catch {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Failed to read metadata: \(error.localizedDescription)",
                                     isError: true)
        }

        // Parse and format as text table
        do {
            let spec = try parseSpec(jsonContent)
            var output = "Spreadsheet: \(filename)\n"
            for (i, sheet) in spec.sheets.enumerated() {
                let name = sheet.name ?? "Sheet\(i + 1)"
                output += "\n--- \(name) ---\n"

                // Header
                let headers = sheet.headers
                output += headers.joined(separator: " | ") + "\n"
                output += headers.map { String(repeating: "-", count: max($0.count, 5)) }.joined(separator: "-+-") + "\n"

                // Rows
                for row in sheet.rows {
                    let cells = (0..<headers.count).map { c -> String in
                        guard c < row.count else { return "" }
                        switch row[c] {
                        case .string(let s): return s
                        case .number(let n):
                            // BUG FIX: Int(n) traps on out-of-range Double (e.g. 1e20,
                            // Infinity). Mirror XLSXWriter's safe pattern.
                            if !n.isFinite {
                                return String(n)
                            } else if n.truncatingRemainder(dividingBy: 1) == 0,
                                      let i = Int(exactly: n) {
                                return String(i)
                            } else {
                                return String(n)
                            }
                        case .bool(let b): return b ? "TRUE" : "FALSE"
                        case .null: return ""
                        }
                    }
                    output += cells.joined(separator: " | ") + "\n"
                }

                if let chart = sheet.chart {
                    output += "\n[Chart: \(chart.type) — \(chart.title ?? "untitled")]\n"
                }
            }
            return ToolResultPayload(toolCallID: call.id, content: output)
        } catch {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Failed to parse metadata: \(error.localizedDescription)",
                                     isError: true)
        }
    }

    // MARK: - List

    private func executeList(_ call: ToolCall) async -> ToolResultPayload {
        let result = await bridge.exec(
            "find /root/Workspace/Documents -maxdepth 1 -name '*.xlsx' -not -name '*.meta.json' -printf '%f\\t%s\\n' 2>/dev/null | sort",
            timeout: 5
        )

        let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if stdout.isEmpty {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "No spreadsheets found in the workspace.")
        }

        var lines: [String] = ["Spreadsheets in workspace:"]
        for line in stdout.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            let name = String(parts[0])
            let sizeStr: String
            if parts.count > 1, let bytes = Int(parts[1]) {
                sizeStr = "\(bytes / 1024) KB"
            } else {
                sizeStr = "? KB"
            }
            lines.append("  • \(name) (\(sizeStr))")
        }
        return ToolResultPayload(toolCallID: call.id, content: lines.joined(separator: "\n"))
    }

    // MARK: - JSON Parsing

    /// Intermediate model for the JSON payload. Uses classes so we can
    /// reference them by identity in the sheet-name fallback.
    private struct SpreadsheetSpec {
        let filename: String?
        let sheets: [SheetSpec]
    }

    private final class SheetSpec {
        let name: String?
        let headers: [String]
        let rows: [[CellSpec]]
        let chart: ChartSpec?
        init(name: String?, headers: [String], rows: [[CellSpec]], chart: ChartSpec?) {
            self.name = name; self.headers = headers; self.rows = rows; self.chart = chart
        }
    }

    private struct ChartSpec {
        let type: String
        let title: String?
        let categoriesColumn: Int
        let dataColumns: [Int]
    }

    private enum CellSpec {
        case string(String)
        case number(Double)
        case bool(Bool)
        case null
    }

    private func parseSpec(_ json: String) throws -> SpreadsheetSpec {
        guard let data = json.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw XLSXError.invalidData("Expected a JSON object.")
        }

        let filename = root["filename"] as? String

        guard let sheetsArray = root["sheets"] as? [[String: Any]], !sheetsArray.isEmpty else {
            throw XLSXError.invalidData("Missing or empty 'sheets' array.")
        }

        let sheets: [SheetSpec] = try sheetsArray.map { dict in
            guard let headers = dict["headers"] as? [String], !headers.isEmpty else {
                throw XLSXError.invalidData("Each sheet needs a non-empty 'headers' array.")
            }

            let rawRows = dict["rows"] as? [[Any]] ?? []
            let rows: [[CellSpec]] = rawRows.map { row in
                row.map { val in
                    if let s = val as? String { return .string(s) }
                    if let n = val as? NSNumber {
                        // NSNumber wraps both Bool and numeric types. CFBoolean
                        // check distinguishes them reliably.
                        if CFGetTypeID(n) == CFBooleanGetTypeID() {
                            return .bool(n.boolValue)
                        }
                        return .number(n.doubleValue)
                    }
                    return .null
                }
            }

            var chart: ChartSpec? = nil
            if let cd = dict["chart"] as? [String: Any] {
                guard let type = cd["type"] as? String else {
                    throw XLSXError.invalidData("Chart missing 'type'.")
                }
                // BUG FIX: validate column indices are non-negative and within
                // the header count. Negative values would trap inside
                // `XLSXWriter.colLetter` (pre-clamp fix) and out-of-range
                // indices produce broken chart references that Excel rejects.
                let catCol = cd["categories_column"] as? Int ?? 0
                guard let dataCols = cd["data_columns"] as? [Int], !dataCols.isEmpty else {
                    throw XLSXError.invalidData("Chart missing 'data_columns' array.")
                }
                let colCount = headers.count
                guard catCol >= 0, catCol < colCount else {
                    throw XLSXError.invalidData("Chart 'categories_column' (\(catCol)) is out of range (0..<\(colCount)).")
                }
                for c in dataCols {
                    guard c >= 0, c < colCount else {
                        throw XLSXError.invalidData("Chart 'data_columns' entry (\(c)) is out of range (0..<\(colCount)).")
                    }
                }
                chart = ChartSpec(
                    type: type.lowercased(),
                    title: cd["title"] as? String,
                    categoriesColumn: catCol,
                    dataColumns: dataCols
                )
            }

            return SheetSpec(
                name: dict["name"] as? String,
                headers: headers,
                rows: rows,
                chart: chart
            )
        }

        return SpreadsheetSpec(filename: filename, sheets: sheets)
    }

    // MARK: - Helpers

    private func sanitizeFilename(_ name: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
        return name.components(separatedBy: illegal).joined(separator: "_")
    }

    private func extractFilename(from json: String?) -> String? {
        guard let json, let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj["filename"] as? String
    }
}
