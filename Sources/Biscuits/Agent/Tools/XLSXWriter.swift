import Foundation

// MARK: - XLSXWriter

/// Pure-Swift XLSX generator. Produces valid Office Open XML spreadsheet files
/// entirely in-memory — no shell calls, no external libraries, no network.
/// Works fully offline.
///
/// Supports:
///  - Multiple sheets with headers + typed rows
///  - String, number, boolean, and formula cells
///  - Embedded charts (bar, line, pie, area, scatter) per sheet
///  - Bold header row styling
///
/// Usage:
///     let sheet = XLSXWriter.Sheet(
///         name: "Data",
///         headers: ["Name", "Score"],
///         rows: [[.string("Alice"), .number(95)]]
///     )
///     let data = try XLSXWriter.build(sheets: [sheet])
enum XLSXWriter {

    // MARK: - Public Types

    enum CellValue: Equatable {
        case string(String)
        case number(Double)
        case boolean(Bool)
        case formula(String)
        case empty
    }

    struct ChartConfig {
        enum ChartType: String, CaseIterable {
            case bar, line, pie, area, scatter
        }
        let type: ChartType
        let title: String
        /// 0-based column index for category/X-axis labels.
        let categoriesColumn: Int
        /// 0-based column indices whose data becomes chart series.
        let dataColumns: [Int]
    }

    struct Sheet {
        let name: String
        let headers: [String]
        let rows: [[CellValue]]
        let chart: ChartConfig?
        init(name: String, headers: [String], rows: [[CellValue]], chart: ChartConfig? = nil) {
            self.name = name; self.headers = headers; self.rows = rows; self.chart = chart
        }
    }

    // MARK: - Build

    static func build(sheets: [Sheet]) throws -> Data {
        guard !sheets.isEmpty else { throw XLSXError.noSheets }

        // Collect shared strings across all sheets.
        var sharedStrings: [String] = []
        var stringIndex: [String: Int] = [:]
        func intern(_ s: String) -> Int {
            if let idx = stringIndex[s] { return idx }
            let idx = sharedStrings.count
            sharedStrings.append(s)
            stringIndex[s] = idx
            return idx
        }
        for sheet in sheets {
            for h in sheet.headers { _ = intern(h) }
            for row in sheet.rows {
                for cell in row {
                    if case .string(let s) = cell { _ = intern(s) }
                }
            }
        }

        var entries: [MiniZIP.Entry] = []

        entries.append(.init(path: "[Content_Types].xml",
                             data: contentTypesXML(sheets: sheets).d))
        entries.append(.init(path: "_rels/.rels",
                             data: rootRelsXML.d))
        entries.append(.init(path: "xl/workbook.xml",
                             data: workbookXML(sheets: sheets).d))
        entries.append(.init(path: "xl/_rels/workbook.xml.rels",
                             data: workbookRelsXML(sheetCount: sheets.count).d))
        entries.append(.init(path: "xl/styles.xml",
                             data: stylesXML.d))
        entries.append(.init(path: "xl/sharedStrings.xml",
                             data: sharedStringsXML(strings: sharedStrings).d))

        for (i, sheet) in sheets.enumerated() {
            let si = i + 1
            entries.append(.init(
                path: "xl/worksheets/sheet\(si).xml",
                // BUG FIX: only declare hasChart when the sheet also has rows,
                // otherwise the worksheet XML references a drawing relationship
                // whose supporting files are never emitted (broken ZIP).
                data: worksheetXML(sheet: sheet, stringIndex: stringIndex, hasChart: sheet.chart != nil && !sheet.rows.isEmpty).d
            ))
            if let chart = sheet.chart, !sheet.rows.isEmpty {
                entries.append(.init(path: "xl/worksheets/_rels/sheet\(si).xml.rels",
                                    data: sheetRelsXML(sheetIndex: si).d))
                entries.append(.init(path: "xl/drawings/drawing\(si).xml",
                                    data: drawingXML(sheetIndex: si, rowCount: sheet.rows.count).d))
                entries.append(.init(path: "xl/drawings/_rels/drawing\(si).xml.rels",
                                    data: drawingRelsXML(sheetIndex: si).d))
                entries.append(.init(path: "xl/charts/chart\(si).xml",
                                    data: chartXML(chart: chart, sheet: sheet).d))
            }
        }

        return try MiniZIP.build(entries: entries)
    }

    // MARK: - XML Generators

    private static func contentTypesXML(sheets: [Sheet]) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        <Default Extension="xml" ContentType="application/xml"/>
        <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
        <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
        <Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>
        """
        for (i, sheet) in sheets.enumerated() {
            let si = i + 1
            xml += """
            <Override PartName="/xl/worksheets/sheet\(si).xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
            """
            if sheet.chart != nil && !sheet.rows.isEmpty {
                xml += """
                <Override PartName="/xl/charts/chart\(si).xml" ContentType="application/vnd.openxmlformats-officedocument.drawingml.chart+xml"/>
                <Override PartName="/xl/drawings/drawing\(si).xml" ContentType="application/vnd.openxmlformats-officedocument.drawing+xml"/>
                """
            }
        }
        xml += "</Types>"
        return xml
    }

    private static var rootRelsXML: String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
        </Relationships>
        """
    }

    private static func workbookXML(sheets: [Sheet]) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
        <sheets>
        """
        for (i, sheet) in sheets.enumerated() {
            xml += "<sheet name=\"\(esc(sheet.name))\" sheetId=\"\(i+1)\" r:id=\"rId\(i+1)\"/>"
        }
        xml += "</sheets></workbook>"
        return xml
    }

    private static func workbookRelsXML(sheetCount: Int) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        """
        for i in 1...sheetCount {
            xml += "<Relationship Id=\"rId\(i)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet\(i).xml\"/>"
        }
        let stylesId = sheetCount + 1
        let ssId = sheetCount + 2
        xml += "<Relationship Id=\"rId\(stylesId)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/>"
        xml += "<Relationship Id=\"rId\(ssId)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings\" Target=\"sharedStrings.xml\"/>"
        xml += "</Relationships>"
        return xml
    }

    private static var stylesXML: String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <fonts count="2">
        <font><sz val="11"/><name val="Calibri"/><family val="2"/></font>
        <font><b/><sz val="11"/><name val="Calibri"/><family val="2"/></font>
        </fonts>
        <fills count="2">
        <fill><patternFill patternType="none"/></fill>
        <fill><patternFill patternType="gray125"/></fill>
        </fills>
        <borders count="1">
        <border><left/><right/><top/><bottom/><diagonal/></border>
        </borders>
        <cellStyleXfs count="1">
        <xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>
        </cellStyleXfs>
        <cellXfs count="2">
        <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
        <xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>
        </cellXfs>
        </styleSheet>
        """
    }

    private static func sharedStringsXML(strings: [String]) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="\(strings.count)" uniqueCount="\(strings.count)">
        """
        for s in strings {
            xml += "<si><t>\(esc(s))</t></si>"
        }
        xml += "</sst>"
        return xml
    }

    private static func worksheetXML(sheet: Sheet, stringIndex: [String: Int], hasChart: Bool) -> String {
        let colCount = sheet.headers.count
        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
        <sheetData>
        """
        // Header row (row 1, bold style s="1")
        xml += "<row r=\"1\">"
        for (c, header) in sheet.headers.enumerated() {
            let ref = cellRef(col: c, row: 0)
            let idx = stringIndex[header] ?? 0
            xml += "<c r=\"\(ref)\" t=\"s\" s=\"1\"><v>\(idx)</v></c>"
        }
        xml += "</row>"

        // Data rows (row 2+)
        for (r, row) in sheet.rows.enumerated() {
            xml += "<row r=\"\(r + 2)\">"
            for c in 0..<colCount {
                let ref = cellRef(col: c, row: r + 1)
                let cell = c < row.count ? row[c] : .empty
                switch cell {
                case .string(let s):
                    let idx = stringIndex[s] ?? 0
                    xml += "<c r=\"\(ref)\" t=\"s\"><v>\(idx)</v></c>"
                case .number(let n):
                    // Guard against NaN, ±Inf, and values outside Int's
                    // representable range -- any of those trap when
                    // converted via `Int(n)`.
                    let formatted: String
                    if !n.isFinite {
                        formatted = "0"  // OOXML doesn't support NaN/Inf
                    } else if n.truncatingRemainder(dividingBy: 1) == 0,
                              let i = Int(exactly: n) {
                        // Int(exactly:) returns nil for any Double that can't be
                        // represented as Int without loss -- covers the boundary
                        // case where Double(Int.max) rounds UP to 2^63, which
                        // would otherwise pass a `<= Double(Int.max)` range
                        // check and then trap in `Int(n)`.
                        formatted = String(i)
                    } else {
                        formatted = String(n)
                    }
                    xml += "<c r=\"\(ref)\"><v>\(formatted)</v></c>"
                case .boolean(let b):
                    xml += "<c r=\"\(ref)\" t=\"b\"><v>\(b ? 1 : 0)</v></c>"
                case .formula(let f):
                    xml += "<c r=\"\(ref)\"><f>\(esc(f))</f></c>"
                case .empty:
                    break
                }
            }
            xml += "</row>"
        }
        xml += "</sheetData>"

        if hasChart {
            xml += "<drawing r:id=\"rId1\"/>"
        }
        xml += "</worksheet>"
        return xml
    }

    // MARK: - Chart XML

    private static func chartXML(chart: ChartConfig, sheet: Sheet) -> String {
        let ns = """
        xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" \
        xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
        """
        let rowCount = sheet.rows.count
        let sn = sheetNameRef(sheet.name)

        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <c:chartSpace \(ns)>
        <c:chart>
        """

        // Title
        if !chart.title.isEmpty {
            xml += """
            <c:title><c:tx><c:rich>
            <a:bodyPr/><a:lstStyle/>
            <a:p><a:r><a:rPr lang="en-US" sz="1400" b="1"/><a:t>\(esc(chart.title))</a:t></a:r></a:p>
            </c:rich></c:tx><c:overlay val="0"/></c:title>
            """
        }

        xml += "<c:autoTitleDeleted val=\"0\"/><c:plotArea><c:layout/>"

        let catCol = colLetter(chart.categoriesColumn)
        let catRange = "\(sn)!$\(catCol)$2:$\(catCol)$\(rowCount + 1)"
        let isScatter = chart.type == .scatter
        let isPie = chart.type == .pie

        // Chart type element
        let typeTag: String
        switch chart.type {
        case .bar:     typeTag = "c:barChart"
        case .line:    typeTag = "c:lineChart"
        case .pie:     typeTag = "c:pieChart"
        case .area:    typeTag = "c:areaChart"
        case .scatter: typeTag = "c:scatterChart"
        }

        xml += "<\(typeTag)>"

        // Grouping / direction
        switch chart.type {
        case .bar:
            xml += "<c:barDir val=\"col\"/><c:grouping val=\"clustered\"/>"
        case .line, .area:
            xml += "<c:grouping val=\"standard\"/>"
        case .scatter:
            xml += "<c:scatterStyle val=\"lineMarker\"/>"
        case .pie:
            break
        }

        // Series
        for (idx, dataCol) in chart.dataColumns.enumerated() {
            let dc = colLetter(dataCol)
            let dataRange = "\(sn)!$\(dc)$2:$\(dc)$\(rowCount + 1)"
            let nameRef = "\(sn)!$\(dc)$1"

            xml += "<c:ser>"
            xml += "<c:idx val=\"\(idx)\"/><c:order val=\"\(idx)\"/>"
            xml += "<c:tx><c:strRef><c:f>\(nameRef)</c:f></c:strRef></c:tx>"

            if isScatter {
                xml += "<c:xVal><c:numRef><c:f>\(catRange)</c:f></c:numRef></c:xVal>"
                xml += "<c:yVal><c:numRef><c:f>\(dataRange)</c:f></c:numRef></c:yVal>"
            } else {
                xml += "<c:cat><c:strRef><c:f>\(catRange)</c:f></c:strRef></c:cat>"
                xml += "<c:val><c:numRef><c:f>\(dataRange)</c:f></c:numRef></c:val>"
            }
            xml += "</c:ser>"
        }

        // Axes (not for pie)
        if !isPie {
            xml += "<c:axId val=\"111111111\"/><c:axId val=\"222222222\"/>"
        }
        xml += "</\(typeTag)>"

        // Axis definitions (not for pie)
        if !isPie {
            if isScatter {
                // Scatter uses two value axes
                xml += """
                <c:valAx><c:axId val="111111111"/><c:scaling><c:orientation val="minMax"/></c:scaling>
                <c:delete val="0"/><c:axPos val="b"/><c:crossAx val="222222222"/></c:valAx>
                <c:valAx><c:axId val="222222222"/><c:scaling><c:orientation val="minMax"/></c:scaling>
                <c:delete val="0"/><c:axPos val="l"/><c:crossAx val="111111111"/></c:valAx>
                """
            } else {
                xml += """
                <c:catAx><c:axId val="111111111"/><c:scaling><c:orientation val="minMax"/></c:scaling>
                <c:delete val="0"/><c:axPos val="b"/><c:crossAx val="222222222"/></c:catAx>
                <c:valAx><c:axId val="222222222"/><c:scaling><c:orientation val="minMax"/></c:scaling>
                <c:delete val="0"/><c:axPos val="l"/><c:crossAx val="111111111"/></c:valAx>
                """
            }
        }

        xml += "</c:plotArea>"
        xml += "<c:legend><c:legendPos val=\"b\"/></c:legend>"
        xml += "<c:plotVisOnly val=\"1\"/>"
        xml += "</c:chart></c:chartSpace>"
        return xml
    }

    private static func sheetRelsXML(sheetIndex: Int) -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing" Target="../drawings/drawing\(sheetIndex).xml"/>
        </Relationships>
        """
    }

    private static func drawingXML(sheetIndex: Int, rowCount: Int) -> String {
        // Place chart to the right of the data, spanning ~10 columns × 18 rows
        let startCol = 6
        let endCol = startCol + 10
        let endRow = min(rowCount + 2, 22)
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"
                  xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
                  xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
        <xdr:twoCellAnchor>
        <xdr:from><xdr:col>\(startCol)</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from>
        <xdr:to><xdr:col>\(endCol)</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>\(endRow)</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:to>
        <xdr:graphicFrame macro="">
        <xdr:nvGraphicFramePr>
        <xdr:cNvPr id="2" name="Chart \(sheetIndex)"/>
        <xdr:cNvGraphicFramePr/>
        </xdr:nvGraphicFramePr>
        <xdr:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></xdr:xfrm>
        <a:graphic>
        <a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart">
        <c:chart xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" r:id="rId1"/>
        </a:graphicData>
        </a:graphic>
        </xdr:graphicFrame>
        <xdr:clientData/>
        </xdr:twoCellAnchor>
        </xdr:wsDr>
        """
    }

    private static func drawingRelsXML(sheetIndex: Int) -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/chart" Target="../charts/chart\(sheetIndex).xml"/>
        </Relationships>
        """
    }

    // MARK: - Helpers

    /// Convert 0-based column index → Excel column letter (A, B, ..., Z, AA, AB, ...).
    /// BUG FIX: clamp negative inputs to 0 so a hostile/buggy caller can't trap
    /// on the `UnicodeScalar(...)!` force-unwrap when `n % 26` returns negative.
    /// Excel column 0 is "A"; anything below that is meaningless.
    static func colLetter(_ index: Int) -> String {
        var result = ""
        var n = max(0, index)
        while true {
            // `n % 26` is in 0...25 because we clamped to non-negative above.
            // 65 + 0...25 → 65...90 → 'A'...'Z' which is a valid Unicode scalar.
            let scalar = UnicodeScalar(65 + (n % 26)) ?? UnicodeScalar(65)!
            result = String(scalar) + result
            n = n / 26 - 1
            if n < 0 { break }
        }
        return result
    }

    /// Cell reference like "A1" (0-based col, 0-based row → 1-based row in output).
    private static func cellRef(col: Int, row: Int) -> String {
        "\(colLetter(col))\(row + 1)"
    }

    /// Quote sheet name for use in chart formula references.
    /// Sheet names containing `<`, `>`, or `&` must be XML-escaped before
    /// being emitted into OOXML; otherwise Excel rejects the workbook
    /// with "we found a problem with some content" and refuses to open.
    private static func sheetNameRef(_ name: String) -> String {
        let xmlEscaped = esc(name)
        if name.rangeOfCharacter(from: CharacterSet.alphanumerics.inverted) != nil {
            // BUG FIX: previously this ran two passes — first `&apos;` → `''`
            // (correctly converting the XML form of an apostrophe back to the
            // Excel-doubled literal form), then `'` → `''`. The second pass
            // re-doubled each apostrophe in the already-doubled `''` sequence,
            // turning `O'Reilly` into `O''''Reilly` (four apostrophes) which
            // Excel parses as an empty quoted segment + literal `Reilly`,
            // breaking the formula reference. Since `esc(name)` has already
            // converted every literal `'` to `&apos;`, the single `&apos;`→`''`
            // pass is sufficient.
            let apostropheEscaped = xmlEscaped
                .replacingOccurrences(of: "&apos;", with: "''")
            return "'\(apostropheEscaped)'"
        }
        return xmlEscaped
    }

    /// XML-escape special characters and strip XML 1.0-illegal control chars.
    /// XML 1.0 forbids U+0000–U+0008, U+000B, U+000C, U+000E–U+001F entirely
    /// (they cannot be represented even as numeric entities). Stripping them
    /// prevents Excel from rejecting the workbook as corrupt.
    private static func esc(_ s: String) -> String {
        // First strip illegal control characters.
        let cleaned = String(s.unicodeScalars.filter { scalar in
            let v = scalar.value
            // Allow TAB (0x09), LF (0x0A), CR (0x0D); strip all other U+0000–U+001F
            if v <= 0x08 { return false }
            if v == 0x0B || v == 0x0C { return false }
            if v >= 0x0E && v <= 0x1F { return false }
            return true
        })
        return cleaned
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

// MARK: - MiniZIP

/// Minimal ZIP archive builder. Uses STORED (no compression) method for
/// simplicity and zero external dependencies. Produces valid ZIP files.
private enum MiniZIP {
    struct Entry {
        let path: String
        let data: Data
    }

    enum ZIPError: LocalizedError {
        case entryTooLarge(String)
        case tooManyEntries
        case archiveTooLarge
        var errorDescription: String? {
            switch self {
            case .entryTooLarge(let path): return "ZIP entry '\(path)' exceeds 4 GB (non-ZIP64 limit)"
            case .tooManyEntries: return "ZIP archive exceeds 65535 entries (non-ZIP64 limit)"
            case .archiveTooLarge: return "ZIP archive exceeds 4 GB (non-ZIP64 limit)"
            }
        }
    }

    static func build(entries: [Entry]) throws -> Data {
        // BUG FIX: guard against UInt32/UInt16 overflow that would trap at runtime.
        guard entries.count <= 0xFFFF else {
            throw ZIPError.tooManyEntries
        }
        var archive = Data()
        var centralHeaders: [(offset: Int, data: Data)] = []

        for entry in entries {
            guard entry.data.count <= 0xFFFF_FFFE else {
                throw ZIPError.entryTooLarge(entry.path)
            }
            let offset = archive.count
            guard offset <= 0xFFFF_FFFE else {
                throw ZIPError.archiveTooLarge
            }
            let crc = crc32(entry.data)
            let nameBytes = Data(entry.path.utf8)
            let size = UInt32(entry.data.count)

            // Local file header
            var local = Data()
            local.appendLE(UInt32(0x04034b50)) // signature
            local.appendLE(UInt16(20))          // version needed
            local.appendLE(UInt16(0))           // flags
            local.appendLE(UInt16(0))           // compression: stored
            local.appendLE(UInt16(0))           // mod time
            local.appendLE(UInt16(0))           // mod date
            local.appendLE(crc)
            local.appendLE(size)                // compressed size
            local.appendLE(size)                // uncompressed size
            local.appendLE(UInt16(nameBytes.count))
            local.appendLE(UInt16(0))           // extra field length
            local.append(nameBytes)
            local.append(entry.data)
            archive.append(local)

            // Central directory header
            var central = Data()
            central.appendLE(UInt32(0x02014b50))
            central.appendLE(UInt16(20))        // version made by
            central.appendLE(UInt16(20))        // version needed
            central.appendLE(UInt16(0))         // flags
            central.appendLE(UInt16(0))         // compression: stored
            central.appendLE(UInt16(0))         // mod time
            central.appendLE(UInt16(0))         // mod date
            central.appendLE(crc)
            central.appendLE(size)
            central.appendLE(size)
            central.appendLE(UInt16(nameBytes.count))
            central.appendLE(UInt16(0))         // extra field length
            central.appendLE(UInt16(0))         // comment length
            central.appendLE(UInt16(0))         // disk number
            central.appendLE(UInt16(0))         // internal attributes
            central.appendLE(UInt32(0))         // external attributes
            central.appendLE(UInt32(offset))    // local header offset
            central.append(nameBytes)
            centralHeaders.append((offset, central))
        }

        let cdOffset = archive.count
        guard cdOffset <= 0xFFFF_FFFE else { throw ZIPError.archiveTooLarge }
        for (_, hdr) in centralHeaders { archive.append(hdr) }
        let cdSize = archive.count - cdOffset
        guard cdSize <= 0xFFFF_FFFE else { throw ZIPError.archiveTooLarge }

        // End of central directory
        archive.appendLE(UInt32(0x06054b50))
        archive.appendLE(UInt16(0))                     // disk number
        archive.appendLE(UInt16(0))                     // CD start disk
        archive.appendLE(UInt16(entries.count))          // CD records this disk
        archive.appendLE(UInt16(entries.count))          // CD records total
        archive.appendLE(UInt32(cdSize))
        archive.appendLE(UInt32(cdOffset))
        archive.appendLE(UInt16(0))                     // comment length

        return archive
    }

    /// CRC-32 (ISO 3309 / ITU-T V.42) in pure Swift.
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (crc & 1 != 0 ? 0xEDB8_8320 : 0)
            }
        }
        return ~crc
    }
}

// MARK: - Data helpers

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}

private extension String {
    /// Convenience: UTF-8 encoded Data.
    var d: Data { Data(self.utf8) }
}

// MARK: - Errors

enum XLSXError: LocalizedError {
    case noSheets
    case invalidData(String)

    var errorDescription: String? {
        switch self {
        case .noSheets: return "At least one sheet is required."
        case .invalidData(let msg): return "Invalid spreadsheet data: \(msg)"
        }
    }
}
