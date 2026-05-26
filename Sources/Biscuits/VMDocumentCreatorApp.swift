// VMDocumentCreatorApp.swift — Universal document-creation tool surface.
//
// Exposes 6 MCP tools that produce the major document formats agents are
// asked to create:
//
//   document_create_pdf   — markdown/text/html → PDF (PDFKit)
//   document_create_docx  — markdown/text → DOCX (NSAttributedString.officeOpenXML)
//   document_create_rtf   — markdown/text → RTF  (NSAttributedString.rtf)
//   document_create_xlsx  — rows → XLSX           (hand-written OOXML + ZIPFoundation)
//   document_create_pptx  — slides → PPTX         (hand-written OOXML + ZIPFoundation)
//   document_create_text  — bytes → txt/md/html/json/yaml/xml/csv/tsv/ics/vcf/log
//
// All outputs land in the workspace via WorkspaceHandle.resolveSubpath with
// .workspaceExcludingCreds containment, so the agent can never write to
// Credentials/ and `..` traversals + symlink escapes are rejected before
// any byte is written. New documents default to Workspace/Downloads/ when
// the agent passes a bare filename.
//
// Preview: every produced format is recognised by PreviewLoader (PDF via
// PDFKit, DOCX/RTF via NSAttributedString, XLSX via the minimal table
// renderer, PPTX as an outline, plain text via TextPreviewPane).

import Foundation
import PDFKit
import AppKit
import ZIPFoundation

@MainActor
final class VMDocumentCreatorApp: VMAppToolProvider {
    let appID = "documents"
    let vmState: VMState
    weak var workspace: WorkspaceHandle?
    /// Optional bridge — when set, writes go through `bridge.writeFileData`
    /// so the file lands at the same host URL the rest of the system
    /// (grounding checker, terminal sandbox, Files app tree) expects to
    /// find it at, AND the agent tree cache is invalidated immediately.
    /// Falls back to `WorkspaceHandle.resolveSubpath` + direct host write
    /// when the bridge is unavailable (test contexts only).
    weak var bridge: AgentOSBridge?
    var snapshotCapture: EditSnapshotCapture?

    init(vmState: VMState) {
        self.vmState = vmState
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] {
        ["document_create_pdf", "document_create_docx", "document_create_rtf",
         "document_create_xlsx", "document_create_pptx", "document_create_text"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(
                name: "document_create_pdf",
                description: "PREFERRED tool for creating a PDF file. Renders markdown / plain text / HTML directly to PDF via PDFKit — DO NOT shell out to `terminal_run` with `cupsfilter` / `pandoc` / `wkhtmltopdf`, this tool replaces all of them. Output lands in Workspace/Downloads/<filename>.pdf by default; the user can preview it in the Files app immediately. Title is rendered as the first-page header.",
                schema: h.schema(properties: [
                    "filename": h.stringProp("Output filename, e.g. 'report.pdf'. If no extension is given, '.pdf' is appended."),
                    "title": h.stringProp("Optional document title rendered as a header."),
                    "content": h.stringProp("Body content. Pass markdown, plain text, or HTML."),
                    "input_format": ["type": "string", "enum": ["markdown", "plain", "html"], "description": "How `content` should be interpreted. Default: markdown."],
                    "page_size": ["type": "string", "enum": ["letter", "a4"], "description": "Page size. Default: letter."]
                ], required: ["filename", "content"]),
                format: format),
            h.tool(
                name: "document_create_docx",
                description: "PREFERRED tool for creating a Microsoft Word .docx file. Uses NSAttributedString's Office Open XML serializer — opens cleanly in Word, Pages, Google Docs, LibreOffice. DO NOT shell out to `terminal_run` with `pandoc` / `libreoffice`. Output: Workspace/Downloads/<filename>.docx, previewable in the Files app.",
                schema: h.schema(properties: [
                    "filename": h.stringProp("Output filename, e.g. 'report.docx'."),
                    "title": h.stringProp("Optional document title rendered as a header."),
                    "content": h.stringProp("Body content. Pass markdown or plain text."),
                    "input_format": ["type": "string", "enum": ["markdown", "plain"], "description": "How `content` should be interpreted. Default: markdown."]
                ], required: ["filename", "content"]),
                format: format),
            h.tool(
                name: "document_create_rtf",
                description: "PREFERRED tool for creating a Rich Text Format (.rtf) document from markdown or plain text. Opens in TextEdit, Word, Pages, and most word processors. DO NOT shell out to `terminal_run`. Output: Workspace/Downloads/<filename>.rtf, previewable in the Files app.",
                schema: h.schema(properties: [
                    "filename": h.stringProp("Output filename, e.g. 'memo.rtf'."),
                    "title": h.stringProp("Optional document title."),
                    "content": h.stringProp("Body content. Markdown or plain text."),
                    "input_format": ["type": "string", "enum": ["markdown", "plain"], "description": "Default: markdown."]
                ], required: ["filename", "content"]),
                format: format),
            h.tool(
                name: "document_create_xlsx",
                description: "PREFERRED tool for creating a Microsoft Excel .xlsx workbook. Single sheet from a header row + data rows. Numbers serialise as numeric cells; strings are interned in the shared-strings table. DO NOT shell out to `terminal_run` with python/openpyxl. Output: Workspace/Downloads/<filename>.xlsx, previewable as a tab-separated grid in the Files app.",
                schema: h.schema(properties: [
                    "filename": h.stringProp("Output filename, e.g. 'data.xlsx'."),
                    "sheet_name": h.stringProp("Name of the single worksheet. Default: 'Sheet1'."),
                    "headers": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Optional header row. If provided, written as row 1 and subsequent data lands in row 2+."
                    ],
                    "rows": [
                        "type": "array",
                        "items": ["type": "array"],
                        "description": "Array of rows. Each row is an array of cell values; numbers and strings supported."
                    ]
                ], required: ["filename", "rows"]),
                format: format),
            h.tool(
                name: "document_create_pptx",
                description: "PREFERRED tool for creating a Microsoft PowerPoint .pptx deck. Each slide has a title and an optional body (bullet points if a list, paragraph if a string). DO NOT shell out to `terminal_run` with python-pptx. Output: Workspace/Downloads/<filename>.pptx, previewable as a slide outline in the Files app.",
                schema: h.schema(properties: [
                    "filename": h.stringProp("Output filename, e.g. 'pitch.pptx'."),
                    "title": h.stringProp("Optional deck title (used as document properties title)."),
                    "slides": [
                        "type": "array",
                        "items": ["type": "object"],
                        "description": "Array of { title: string, body: string OR string[] }. body items render as bullets."
                    ]
                ], required: ["filename", "slides"]),
                format: format),
            h.tool(
                name: "document_create_text",
                description: "PREFERRED tool for creating any plain-text-class file (txt, md, html, json, yaml, xml, csv, tsv, ics, vcf, log, conf, env). Filename extension determines the format; encoding is UTF-8. DO NOT shell out to `terminal_run` with `echo` or `cat <<EOF`. Output: Workspace/Downloads/<filename>, previewable in the Files app.",
                schema: h.schema(properties: [
                    "filename": h.stringProp("Output filename including extension, e.g. 'notes.md', 'data.json', 'event.ics'."),
                    "content": h.stringProp("File contents as a UTF-8 string.")
                ], required: ["filename", "content"]),
                format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool { false }

    func describeToolCall(_ call: ToolCall) -> String {
        let name = call.arguments["filename"]?.stringValue ?? ""
        switch call.name {
        case "document_create_pdf":  return "Create PDF: \(name)"
        case "document_create_docx": return "Create DOCX: \(name)"
        case "document_create_rtf":  return "Create RTF: \(name)"
        case "document_create_xlsx": return "Create XLSX: \(name)"
        case "document_create_pptx": return "Create PPTX: \(name)"
        case "document_create_text": return "Create text: \(name)"
        default: return call.name
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        do {
            switch call.name {
            case "document_create_pdf":  return try await executeCreatePDF(call, id: id)
            case "document_create_docx": return try await executeCreateDOCX(call, id: id)
            case "document_create_rtf":  return try await executeCreateRTF(call, id: id)
            case "document_create_xlsx": return try await executeCreateXLSX(call, id: id)
            case "document_create_pptx": return try await executeCreatePPTX(call, id: id)
            case "document_create_text": return try await executeCreateText(call, id: id)
            default: return err(id, "Unknown document tool: \(call.name)")
            }
        } catch let fsError as FilesystemError {
            // Surface the tool name + filename in the error so the model
            // doesn't hallucinate ("the PDF tool can't access /Documents/...")
            // — it gets a concrete signal instead. Also appends an actionable
            // hint pointing the model at a path the tool DOES accept.
            return err(id, "\(call.name) failed (\(filenameFromCall(call)) → \(fsError.localizedDescription)). Retry with a bare filename like 'report.pdf' — the tool will route it to /Downloads/ inside the workspace.")
        } catch {
            return err(id, "\(call.name) failed (\(filenameFromCall(call)) → \(error.localizedDescription)). Retry with a bare filename like 'report.pdf' — the tool will route it to /Downloads/ inside the workspace.")
        }
    }

    /// Pull the user-supplied `filename` argument out of a tool call for use
    /// in error messages. Returns "<no filename>" when absent so error
    /// messages always render with a non-empty value.
    private func filenameFromCall(_ call: ToolCall) -> String {
        if let s = call.arguments["filename"]?.stringValue, !s.isEmpty { return s }
        return "<no filename>"
    }

    // MARK: - Path resolution

    /// Resolve a user-supplied filename or path to an agent path that
    /// (a) resolves through the bridge to a real host URL we can write to,
    /// (b) lands somewhere the user can actually find in Finder, and
    /// (c) stays consistent with the grounding checker / terminal sandbox.
    ///
    /// Normalization rules (matches `notes_create` / `code_create` /
    /// `image_generate` so agents that have memorised one path scheme work
    /// for all of them):
    ///
    ///   - Bare filename  ("report.pdf")
    ///         → `/Downloads/report.pdf` (workspace's user-visible Downloads)
    ///   - Slash-prefixed agent paths (`/Documents/...`, `/Downloads/...`,
    ///     `/home/...`, `/root/Workspace/...`)
    ///         → kept as-is. `AgentOSPaths.hostURL` resolves them against the
    ///           workspace root and applies the legacy `/root/` → `/home/`
    ///           rewrite the bridge already does.
    ///   - Relative subpath ("subdir/x.pdf")
    ///         → routed under `/Downloads/subdir/x.pdf` so a relative path
    ///           still lands inside the user-visible bucket rather than the
    ///           agent-home subtree.
    ///   - Host-absolute (`/Users/<user>/...`) or `~/...`
    ///         → strip the host-home prefix and route the tail under
    ///           `/Downloads/<tail>`. The agent has no business writing
    ///           outside the workspace; we still produce the file inside
    ///           the workspace at a sensible default location.
    ///
    /// Returns:
    ///   - `agentPath`   — the canonical agent path to report and to pass
    ///                     to `bridge.writeFileData`.
    ///   - `displayName` — JUST the leaf filename, for the activity log
    ///                     and the UI line returned to the agent.
    private func resolveOutput(_ filename: String, defaultExtension: String) throws -> (agentPath: String, displayName: String) {
        let trimmed = filename.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw FilesystemError.emptyPath
        }
        let normalized = Self.ensureExtension(trimmed, ext: defaultExtension)
        let leaf = (normalized as NSString).lastPathComponent

        // Bare leaf — drop into the canonical Downloads bucket.
        if !normalized.contains("/") {
            return (VMFilesApp.downloadsVMPath(filename: normalized), leaf)
        }

        // Strip a leading `~` (home-abbrev) and any `~/` prefix.
        var candidate = normalized
        if candidate.hasPrefix("~/") { candidate = String(candidate.dropFirst(2)) }
        else if candidate == "~" { candidate = "" }

        // Strip `/Users/<user>/` if the agent passed a host-absolute path.
        if candidate.hasPrefix("/Users/") {
            let parts = candidate.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            // ["", "Users", "biscuits/Documents/..."] (split by "/" with maxSplits=2 yields 3 parts)
            if parts.count == 3 {
                let tail = parts[2]
                // Drop the username from the tail so /Users/biscuits/Documents/x.pdf
                // reduces to "Documents/x.pdf" before re-rooting under Downloads.
                if let firstSlash = tail.firstIndex(of: "/") {
                    candidate = String(tail[tail.index(after: firstSlash)...])
                } else {
                    candidate = ""
                }
            }
        }

        // After the strips, fall back to the bare-leaf bucket if nothing useful remains.
        if candidate.isEmpty {
            return (VMFilesApp.downloadsVMPath(filename: leaf), leaf)
        }

        // Slash-prefixed agent path: trust the agent. Both `/Documents/foo.pdf`
        // (top-level user-visible) and `/home/Workspace/x.pdf` (legacy agent-
        // home subtree) resolve through `AgentOSPaths.hostURL` to a host URL
        // inside the workspace.
        if candidate.hasPrefix("/") {
            return (candidate, leaf)
        }

        // Relative path with subdirs — rewrap under the user-visible
        // Downloads bucket so the file still lands somewhere the user can
        // find in Finder, not buried under the agent-home subtree.
        return ("/Downloads/\(candidate)", leaf)
    }

    /// Write `data` to the given agent path through the bridge so the agent
    /// file tree, grounding checker, and terminal sandbox all see it.
    /// Falls back to a host-direct write through `WorkspaceHandle` when the
    /// bridge isn't wired or its `writeFileData` throws. The fallback maps
    /// the agent path back to a workspace-relative form so the file lands
    /// in the user-visible workspace (`<workspace>/Downloads/<file>`),
    /// not nested under `<workspace>/home/Workspace/Downloads/<file>`.
    private func writeData(_ data: Data, to agentPath: String) async throws {
        // Try the bridge first. If it throws (linuxBridge not ready,
        // subprocess not running, transient I/O hiccup), fall through to
        // the workspace-direct write so the user still gets the file.
        if let bridge {
            do {
                try await bridge.writeFileData(agentPath, data: data)
                return
            } catch {
                BiscuitsLog.vm.warning("VMDocumentCreatorApp: bridge.writeFileData failed for \(agentPath, privacy: .public): \(error.localizedDescription, privacy: .public) — falling back to workspace-direct write")
            }
        }
        guard let ws = workspace else { throw FilesystemError.workspaceUnavailable }
        let workspaceRelative = Self.workspaceRelativePath(fromAgentPath: agentPath)
        let url = try ws.resolveSubpath(workspaceRelative, containment: .workspaceExcludingCreds)
        try WorkspaceSafeWriter.write(data, to: url, workspaceRoot: ws.rootURL, permissions: 0o600)
    }

    /// Translate an agent path (`/home/Workspace/Downloads/x.pdf` or
    /// `/root/Workspace/Downloads/x.pdf`) to a workspace-relative path
    /// (`Downloads/x.pdf`) suitable for `WorkspaceHandle.resolveSubpath`.
    /// Anything outside the `*/Workspace/` prefix is returned with the
    /// leading `/` stripped so `resolveSubpath` doesn't trip its
    /// host-absolute reject. Used by the fallback write path so the file
    /// lands in the user-visible workspace, not nested under
    /// `<workspace>/home/Workspace/...`.
    static func workspaceRelativePath(fromAgentPath agentPath: String) -> String {
        let trimmed = agentPath.trimmingCharacters(in: .whitespaces)
        let prefixes = ["/home/Workspace/", "/root/Workspace/", "/Workspace/"]
        for prefix in prefixes where trimmed.hasPrefix(prefix) {
            return String(trimmed.dropFirst(prefix.count))
        }
        // No known agent prefix — strip a single leading "/" so the
        // workspace handle treats the result as relative.
        return trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
    }

    private static func ensureExtension(_ name: String, ext: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()
        if lower.hasSuffix(".\(ext.lowercased())") { return trimmed }
        return "\(trimmed).\(ext)"
    }

    // MARK: - PDF creation

    private func executeCreatePDF(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let filename = call.arguments["filename"]?.stringValue,
              let content = call.arguments["content"]?.stringValue else {
            return err(id, "Missing filename/content")
        }
        let title = call.arguments["title"]?.stringValue
        let inputFormat = call.arguments["input_format"]?.stringValue ?? "markdown"
        let pageSize = (call.arguments["page_size"]?.stringValue ?? "letter").lowercased()

        let resolved = try resolveOutput(filename, defaultExtension: "pdf")
        let attributed = try Self.attributedString(from: content, title: title, format: inputFormat)
        let pageRect: CGRect = (pageSize == "a4")
            ? CGRect(x: 0, y: 0, width: 595, height: 842)   // A4 in points
            : CGRect(x: 0, y: 0, width: 612, height: 792)   // US Letter in points

        let data = Self.renderAttributedStringToPDF(attributed, pageRect: pageRect, title: title ?? resolved.displayName)
        try await writeData(data, to: resolved.agentPath)

        snapshotCapture?.record(filePath: resolved.agentPath, operation: "create",
                                toolName: "document_create_pdf", appID: appID,
                                contentAfter: "[binary PDF, \(data.count) bytes]")
        vmState.logActivity(.fileCreated, appID: appID,
                            title: "Created PDF: \(resolved.displayName)",
                            detail: resolved.agentPath)
        vmState.refreshFileTree()
        return ok(id, "Wrote \(resolved.displayName) (\(data.count) bytes) to \(resolved.agentPath). The file exists in the workspace — the user can preview it in the Files app immediately. DO NOT shell out to wkhtmltopdf / pandoc / cupsfilter / libreoffice; the file is already on disk.")
    }

    /// Build an NSAttributedString from input content. For markdown, use
    /// `NSAttributedString.MarkdownParsingOptions(interpretedSyntax: .full)` so
    /// headings, bold, italic, lists, and links render. HTML routes through
    /// NSAttributedString's HTML reader. Plain text gets a body-font run.
    static func attributedString(from content: String, title: String?, format: String) throws -> NSAttributedString {
        let body = NSMutableAttributedString()
        if let title, !title.isEmpty {
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: 22),
                .paragraphStyle: { let p = NSMutableParagraphStyle(); p.paragraphSpacing = 10; return p }()
            ]
            body.append(NSAttributedString(string: title + "\n\n", attributes: titleAttrs))
        }

        switch format.lowercased() {
        case "html":
            guard let data = content.data(using: .utf8) else { throw DocumentError.encoding }
            let opts: [NSAttributedString.DocumentReadingOptionKey: Any] = [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue
            ]
            let parsed = try NSAttributedString(data: data, options: opts, documentAttributes: nil)
            body.append(parsed)

        case "markdown":
            // SwiftUI's AttributedString markdown parser requires macOS 12+
            // and supports inline syntax (bold/italic/code/links). Block
            // elements (headings, lists) need a richer pass — we use a
            // line-by-line markdown shaper that handles the common cases.
            let shaped = Self.shapeMarkdown(content)
            body.append(shaped)

        default:
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12)]
            body.append(NSAttributedString(string: content, attributes: attrs))
        }
        return body
    }

    /// Light-weight markdown shaper: ATX headings (#–######), unordered
    /// lists (-, *, +), ordered lists (1.), code blocks (```), blockquotes
    /// (>), inline emphasis via the AttributedString markdown parser. Output
    /// is a styled NSAttributedString suitable for PDF / DOCX / RTF.
    private static func shapeMarkdown(_ src: String) -> NSAttributedString {
        let body = NSMutableAttributedString()
        let lines = src.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let bodyFont = NSFont.systemFont(ofSize: 12)
        let codeFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let h1 = NSFont.boldSystemFont(ofSize: 22)
        let h2 = NSFont.boldSystemFont(ofSize: 18)
        let h3 = NSFont.boldSystemFont(ofSize: 15)
        let h4 = NSFont.boldSystemFont(ofSize: 13)
        var inCodeBlock = false
        var codeBuffer: [String] = []
        let para: NSMutableParagraphStyle = {
            let p = NSMutableParagraphStyle()
            p.paragraphSpacing = 6
            p.lineHeightMultiple = 1.2
            return p
        }()

        func appendInline(_ s: String, font: NSFont) {
            // Use AttributedString's markdown parser for inline styling
            // so **bold**, *italic*, `code`, and [links](url) work.
            let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            if let parsed = try? AttributedString(markdown: s, options: opts) {
                let ns = NSAttributedString(parsed)
                let mut = NSMutableAttributedString(attributedString: ns)
                mut.addAttribute(.font, value: font, range: NSRange(location: 0, length: mut.length))
                mut.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: mut.length))
                body.append(mut)
            } else {
                body.append(NSAttributedString(string: s, attributes: [.font: font, .paragraphStyle: para]))
            }
            body.append(NSAttributedString(string: "\n"))
        }

        for line in lines {
            if line.hasPrefix("```") {
                if inCodeBlock {
                    let code = codeBuffer.joined(separator: "\n")
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: codeFont,
                        .backgroundColor: NSColor(white: 0.95, alpha: 1.0),
                        .paragraphStyle: para
                    ]
                    body.append(NSAttributedString(string: code + "\n\n", attributes: attrs))
                    codeBuffer.removeAll()
                }
                inCodeBlock.toggle()
                continue
            }
            if inCodeBlock {
                codeBuffer.append(line)
                continue
            }
            if line.hasPrefix("###### ") {
                appendInline(String(line.dropFirst(7)), font: NSFont.boldSystemFont(ofSize: 12))
            } else if line.hasPrefix("##### ") {
                appendInline(String(line.dropFirst(6)), font: NSFont.boldSystemFont(ofSize: 12))
            } else if line.hasPrefix("#### ") {
                appendInline(String(line.dropFirst(5)), font: h4)
            } else if line.hasPrefix("### ") {
                appendInline(String(line.dropFirst(4)), font: h3)
            } else if line.hasPrefix("## ") {
                appendInline(String(line.dropFirst(3)), font: h2)
            } else if line.hasPrefix("# ") {
                appendInline(String(line.dropFirst(2)), font: h1)
            } else if line.hasPrefix("> ") {
                let bq = NSMutableAttributedString(string: "    " + String(line.dropFirst(2)) + "\n",
                                                   attributes: [.font: bodyFont,
                                                                .foregroundColor: NSColor.secondaryLabelColor,
                                                                .paragraphStyle: para])
                body.append(bq)
            } else if let m = line.range(of: #"^\s*[-*+] "#, options: .regularExpression) {
                appendInline("• " + String(line[m.upperBound...]), font: bodyFont)
            } else if let m = line.range(of: #"^\s*\d+\. "#, options: .regularExpression) {
                appendInline(String(line[line.startIndex..<m.upperBound]) + String(line[m.upperBound...]), font: bodyFont)
            } else if line.isEmpty {
                body.append(NSAttributedString(string: "\n"))
            } else {
                appendInline(line, font: bodyFont)
            }
        }
        // Flush an unclosed code block as code.
        if !codeBuffer.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [.font: codeFont, .paragraphStyle: para]
            body.append(NSAttributedString(string: codeBuffer.joined(separator: "\n") + "\n", attributes: attrs))
        }
        return body
    }

    /// Render an attributed string into a multi-page PDF using
    /// CTFramesetter for accurate text-block layout. Returns PDF bytes.
    ///
    /// CTFramesetter renders in native Quartz (Y-up) coordinates: the first
    /// line lands at the *top* of the path rectangle and subsequent lines
    /// stack downward. An earlier version flipped the CTM (`scaleBy(1, -1)`
    /// + `translateBy(0, height)`) thinking it was needed to flip the page
    /// origin, but that inverted the line order — text rendered visually
    /// upside-down and PDFKit / Preview / pdftotext all extracted the
    /// document last-line-first. No CTM transform here.
    private static func renderAttributedStringToPDF(_ attributed: NSAttributedString,
                                                    pageRect: CGRect,
                                                    title: String) -> Data {
        let mutableData = NSMutableData()
        guard let consumer = CGDataConsumer(data: mutableData as CFMutableData) else {
            return Data()
        }
        let info: [CFString: Any] = [
            kCGPDFContextTitle: title,
            kCGPDFContextCreator: "Biscuits"
        ]
        var mediaBox = pageRect
        guard let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, info as CFDictionary) else {
            return Data()
        }
        let margin: CGFloat = 54  // 0.75"
        let textRect = pageRect.insetBy(dx: margin, dy: margin)

        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let totalLength = attributed.length
        var startIndex: CFIndex = 0

        while startIndex < totalLength {
            ctx.beginPDFPage(nil)
            let path = CGMutablePath()
            path.addRect(textRect)
            let frame = CTFramesetterCreateFrame(framesetter,
                                                 CFRangeMake(startIndex, 0),
                                                 path,
                                                 nil)
            CTFrameDraw(frame, ctx)
            let visible = CTFrameGetVisibleStringRange(frame)
            let consumed = visible.length
            if consumed <= 0 { break }  // belt-and-suspenders: avoid infinite loop on empty frame
            startIndex += consumed
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return mutableData as Data
    }

    // MARK: - DOCX creation (NSAttributedString.officeOpenXML)

    private func executeCreateDOCX(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let filename = call.arguments["filename"]?.stringValue,
              let content = call.arguments["content"]?.stringValue else {
            return err(id, "Missing filename/content")
        }
        let title = call.arguments["title"]?.stringValue
        let inputFormat = call.arguments["input_format"]?.stringValue ?? "markdown"

        let resolved = try resolveOutput(filename, defaultExtension: "docx")
        let attributed = try Self.attributedString(from: content, title: title, format: inputFormat)

        let attrs: [NSAttributedString.DocumentAttributeKey: Any] = [
            .documentType: NSAttributedString.DocumentType.officeOpenXML
        ]
        let data = try attributed.data(
            from: NSRange(location: 0, length: attributed.length),
            documentAttributes: attrs
        )
        try await writeData(data, to: resolved.agentPath)

        snapshotCapture?.record(filePath: resolved.agentPath, operation: "create",
                                toolName: "document_create_docx", appID: appID,
                                contentAfter: "[binary DOCX, \(data.count) bytes]")
        vmState.logActivity(.fileCreated, appID: appID,
                            title: "Created DOCX: \(resolved.displayName)",
                            detail: resolved.agentPath)
        vmState.refreshFileTree()
        return ok(id, "Wrote \(resolved.displayName) (\(data.count) bytes) to \(resolved.agentPath). The file exists in the workspace — the user can preview it in the Files app immediately. DO NOT shell out to wkhtmltopdf / pandoc / cupsfilter / libreoffice; the file is already on disk.")
    }

    // MARK: - RTF creation (NSAttributedString.rtf)

    private func executeCreateRTF(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let filename = call.arguments["filename"]?.stringValue,
              let content = call.arguments["content"]?.stringValue else {
            return err(id, "Missing filename/content")
        }
        let title = call.arguments["title"]?.stringValue
        let inputFormat = call.arguments["input_format"]?.stringValue ?? "markdown"

        let resolved = try resolveOutput(filename, defaultExtension: "rtf")
        let attributed = try Self.attributedString(from: content, title: title, format: inputFormat)
        let attrs: [NSAttributedString.DocumentAttributeKey: Any] = [
            .documentType: NSAttributedString.DocumentType.rtf
        ]
        let data = try attributed.data(
            from: NSRange(location: 0, length: attributed.length),
            documentAttributes: attrs
        )
        try await writeData(data, to: resolved.agentPath)

        snapshotCapture?.record(filePath: resolved.agentPath, operation: "create",
                                toolName: "document_create_rtf", appID: appID,
                                contentAfter: "[binary RTF, \(data.count) bytes]")
        vmState.logActivity(.fileCreated, appID: appID,
                            title: "Created RTF: \(resolved.displayName)",
                            detail: resolved.agentPath)
        vmState.refreshFileTree()
        return ok(id, "Wrote \(resolved.displayName) (\(data.count) bytes) to \(resolved.agentPath). The file exists in the workspace — the user can preview it in the Files app immediately. DO NOT shell out to wkhtmltopdf / pandoc / cupsfilter / libreoffice; the file is already on disk.")
    }

    // MARK: - XLSX creation (delegates to the project's XLSXWriter)

    private func executeCreateXLSX(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let filename = call.arguments["filename"]?.stringValue,
              let rowsValue = call.arguments["rows"]?.arrayValue else {
            return err(id, "Missing filename/rows")
        }
        let sheetName = (call.arguments["sheet_name"]?.stringValue ?? "Sheet1").trimmingCharacters(in: .whitespaces)
        let safeSheet = Self.sanitizedSheetName(sheetName.isEmpty ? "Sheet1" : sheetName)
        let headers: [String] = call.arguments["headers"]?.arrayValue?.compactMap { $0.stringValue } ?? []

        // Translate generic ToolValue rows into XLSXWriter.CellValue rows.
        // Numbers vs strings: prefer the explicit `intValue` / `doubleValue`
        // accessors before string-coercion to preserve type information; only
        // fall back to "looks like a number, store as number" for string
        // inputs. Strings starting with '=' deliberately fall through as
        // strings — formula authoring is not supported via this tool.
        var rows: [[XLSXWriter.CellValue]] = []
        for rowValue in rowsValue {
            guard let row = rowValue.arrayValue else { continue }
            var cells: [XLSXWriter.CellValue] = []
            for v in row {
                // doubleValue covers all `.number` cases without truncation;
                // intValue would silently turn 1.5 into 1.
                if let d = v.doubleValue {
                    cells.append(.number(d))
                } else if let b = v.boolValue {
                    cells.append(.boolean(b))
                } else if let s = v.stringValue {
                    if !s.isEmpty, let n = Double(s) {
                        cells.append(.number(n))
                    } else {
                        cells.append(.string(s))
                    }
                } else {
                    cells.append(.empty)
                }
            }
            rows.append(cells)
        }

        let resolved = try resolveOutput(filename, defaultExtension: "xlsx")
        let sheet = XLSXWriter.Sheet(name: safeSheet, headers: headers, rows: rows)
        let data = try XLSXWriter.build(sheets: [sheet])
        try await writeData(data, to: resolved.agentPath)

        snapshotCapture?.record(filePath: resolved.agentPath, operation: "create",
                                toolName: "document_create_xlsx", appID: appID,
                                contentAfter: "[binary XLSX, \(data.count) bytes, \(rows.count) data rows + \(headers.isEmpty ? 0 : 1) header rows]")
        vmState.logActivity(.fileCreated, appID: appID,
                            title: "Created XLSX: \(resolved.displayName)",
                            detail: resolved.agentPath)
        vmState.refreshFileTree()
        return ok(id, "Wrote \(resolved.displayName) (\(rows.count) data rows + \(headers.isEmpty ? 0 : 1) header row, \(data.count) bytes) to \(resolved.agentPath). The file exists in the workspace.")
    }

    // MARK: - PPTX creation (hand-written OOXML)

    private func executeCreatePPTX(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let filename = call.arguments["filename"]?.stringValue,
              let slidesValue = call.arguments["slides"]?.arrayValue, !slidesValue.isEmpty else {
            return err(id, "Missing filename/slides")
        }
        let deckTitle = call.arguments["title"]?.stringValue ?? "Presentation"

        var slides: [PPTXSlide] = []
        for v in slidesValue {
            guard let dict = v.objectValue else { continue }
            let title = dict["title"]?.stringValue ?? ""
            var bullets: [String] = []
            if let arr = dict["body"]?.arrayValue {
                bullets = arr.compactMap { $0.stringValue }
            } else if let s = dict["body"]?.stringValue, !s.isEmpty {
                bullets = [s]
            }
            slides.append(PPTXSlide(title: title, bullets: bullets))
        }
        if slides.isEmpty {
            return err(id, "slides[] must contain at least one slide with a title")
        }

        let resolved = try resolveOutput(filename, defaultExtension: "pptx")
        let data = try PPTXWriter.write(deckTitle: deckTitle, slides: slides)
        try await writeData(data, to: resolved.agentPath)

        snapshotCapture?.record(filePath: resolved.agentPath, operation: "create",
                                toolName: "document_create_pptx", appID: appID,
                                contentAfter: "[binary PPTX, \(data.count) bytes, \(slides.count) slides]")
        vmState.logActivity(.fileCreated, appID: appID,
                            title: "Created PPTX: \(resolved.displayName)",
                            detail: resolved.agentPath)
        vmState.refreshFileTree()
        return ok(id, "Wrote \(resolved.displayName) (\(slides.count) slides, \(data.count) bytes) to \(resolved.agentPath). The file exists in the workspace.")
    }

    // MARK: - Plain text family

    private func executeCreateText(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let filename = call.arguments["filename"]?.stringValue,
              let content = call.arguments["content"]?.stringValue else {
            return err(id, "Missing filename/content")
        }
        // No default extension — caller must pick one (e.g. "notes.md").
        // If they didn't, treat as .txt to keep agent ergonomics simple.
        let resolved = try resolveOutput(filename, defaultExtension: "txt")
        guard let data = content.data(using: .utf8) else {
            return err(id, "Content is not valid UTF-8")
        }
        try await writeData(data, to: resolved.agentPath)

        snapshotCapture?.record(filePath: resolved.agentPath, operation: "create",
                                toolName: "document_create_text", appID: appID,
                                contentAfter: content)
        vmState.logActivity(.fileCreated, appID: appID,
                            title: "Created text: \(resolved.displayName)",
                            detail: resolved.agentPath)
        vmState.refreshFileTree()
        return ok(id, "Wrote \(resolved.displayName) (\(data.count) bytes) to \(resolved.agentPath). The file exists in the workspace — the user can preview it in the Files app immediately. DO NOT shell out to wkhtmltopdf / pandoc / cupsfilter / libreoffice; the file is already on disk.")
    }

    // MARK: - Helpers

    private static func sanitizedSheetName(_ name: String) -> String {
        // Excel sheet-name rules: 1–31 chars; cannot contain : \\ / ? * [ ]
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let banned: Set<Character> = [":", "\\", "/", "?", "*", "[", "]"]
        let cleaned = trimmed.filter { !banned.contains($0) }
        if cleaned.isEmpty { return "Sheet1" }
        return String(cleaned.prefix(31))
    }

    private func ok(_ id: String, _ content: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: content)
    }
    private func err(_ id: String, _ msg: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: "Error: \(msg)", isError: true)
    }
}

// MARK: - Errors

enum DocumentError: LocalizedError {
    case encoding
    var errorDescription: String? {
        switch self {
        case .encoding: return "Could not encode content as UTF-8"
        }
    }
}

// XLSX generation is delegated to the project's existing `XLSXWriter`
// (Sources/Biscuits/Agent/Tools/XLSXWriter.swift) — it already supports
// multi-sheet workbooks, shared-strings de-duplication, formula cells, and
// embedded charts.

// MARK: - PPTX writer (minimal Office Open XML)

struct PPTXSlide {
    let title: String
    let bullets: [String]
}

enum PPTXWriter {
    static func write(deckTitle: String, slides: [PPTXSlide]) throws -> Data {
        // Slide rels + content for each slide.
        var slideEntries: [(String, String)] = []
        for (i, slide) in slides.enumerated() {
            let n = i + 1
            slideEntries.append(("ppt/slides/slide\(n).xml", slideXML(slide: slide)))
            slideEntries.append(("ppt/slides/_rels/slide\(n).xml.rels", slideRels()))
        }

        var contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/>
          <Override PartName="/ppt/slideMasters/slideMaster1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml"/>
          <Override PartName="/ppt/slideLayouts/slideLayout1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml"/>
          <Override PartName="/ppt/theme/theme1.xml" ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/>
          <Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>
          <Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>
        """
        for i in 0..<slides.count {
            contentTypes += "\n  <Override PartName=\"/ppt/slides/slide\(i+1).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slide+xml\"/>"
        }
        contentTypes += "\n</Types>"

        let rootRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>
          <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/>
        </Relationships>
        """

        var presentation = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:presentation xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
          <p:sldMasterIdLst>
            <p:sldMasterId id="2147483648" r:id="rIdMaster1"/>
          </p:sldMasterIdLst>
          <p:sldIdLst>
        """
        for i in 0..<slides.count {
            let slideRid = "rIdSlide\(i+1)"
            presentation += "\n    <p:sldId id=\"\(256 + i)\" r:id=\"\(slideRid)\"/>"
        }
        presentation += """

          </p:sldIdLst>
          <p:sldSz cx="9144000" cy="6858000"/>
          <p:notesSz cx="6858000" cy="9144000"/>
        </p:presentation>
        """

        var presRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rIdMaster1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster" Target="slideMasters/slideMaster1.xml"/>
          <Relationship Id="rIdTheme" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme" Target="theme/theme1.xml"/>
        """
        for i in 0..<slides.count {
            presRels += "\n  <Relationship Id=\"rIdSlide\(i+1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide\" Target=\"slides/slide\(i+1).xml\"/>"
        }
        presRels += "\n</Relationships>"

        let coreProps = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
          <dc:title>\(escapeXML(deckTitle))</dc:title>
          <dc:creator>Biscuits</dc:creator>
          <dcterms:created xsi:type="dcterms:W3CDTF">\(iso8601Now())</dcterms:created>
        </cp:coreProperties>
        """

        let appProps = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">
          <Application>Biscuits</Application>
          <Slides>\(slides.count)</Slides>
        </Properties>
        """

        var entries: [(String, String)] = [
            ("[Content_Types].xml", contentTypes),
            ("_rels/.rels", rootRels),
            ("ppt/presentation.xml", presentation),
            ("ppt/_rels/presentation.xml.rels", presRels),
            ("ppt/slideMasters/slideMaster1.xml", slideMasterXML()),
            ("ppt/slideMasters/_rels/slideMaster1.xml.rels", slideMasterRels()),
            ("ppt/slideLayouts/slideLayout1.xml", slideLayoutXML()),
            ("ppt/slideLayouts/_rels/slideLayout1.xml.rels", slideLayoutRels()),
            ("ppt/theme/theme1.xml", themeXML()),
            ("docProps/core.xml", coreProps),
            ("docProps/app.xml", appProps)
        ]
        entries.append(contentsOf: slideEntries)

        return try OOXMLZip.zip(entries: entries)
    }

    private static func slideXML(slide: PPTXSlide) -> String {
        var bulletXML = ""
        for bullet in slide.bullets {
            bulletXML += """

                <a:p>
                  <a:pPr lvl="0"/>
                  <a:r><a:rPr lang="en-US"/><a:t>\(escapeXML(bullet))</a:t></a:r>
                </a:p>
            """
        }
        if bulletXML.isEmpty {
            bulletXML = "\n            <a:p><a:endParaRPr lang=\"en-US\"/></a:p>"
        }

        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
          <p:cSld>
            <p:spTree>
              <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
              <p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>
              <p:sp>
                <p:nvSpPr><p:cNvPr id="2" name="Title"/><p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr><p:nvPr><p:ph type="ctrTitle"/></p:nvPr></p:nvSpPr>
                <p:spPr><a:xfrm><a:off x="685800" y="457200"/><a:ext cx="7772400" cy="1143000"/></a:xfrm></p:spPr>
                <p:txBody>
                  <a:bodyPr/>
                  <a:lstStyle/>
                  <a:p><a:r><a:rPr lang="en-US" sz="4000" b="1"/><a:t>\(escapeXML(slide.title))</a:t></a:r></a:p>
                </p:txBody>
              </p:sp>
              <p:sp>
                <p:nvSpPr><p:cNvPr id="3" name="Content"/><p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr><p:nvPr><p:ph idx="1"/></p:nvPr></p:nvSpPr>
                <p:spPr><a:xfrm><a:off x="685800" y="1828800"/><a:ext cx="7772400" cy="4572000"/></a:xfrm></p:spPr>
                <p:txBody>
                  <a:bodyPr/>
                  <a:lstStyle/>\(bulletXML)
                </p:txBody>
              </p:sp>
            </p:spTree>
          </p:cSld>
        </p:sld>
        """
    }

    private static func slideRels() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" Target="../slideLayouts/slideLayout1.xml"/>
        </Relationships>
        """
    }

    private static func slideMasterXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sldMaster xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
          <p:cSld>
            <p:bg><p:bgRef idx="1001"><a:schemeClr val="bg1"/></p:bgRef></p:bg>
            <p:spTree>
              <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
              <p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>
            </p:spTree>
          </p:cSld>
          <p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/>
          <p:sldLayoutIdLst><p:sldLayoutId id="2147483649" r:id="rIdLayout1"/></p:sldLayoutIdLst>
        </p:sldMaster>
        """
    }

    private static func slideMasterRels() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rIdLayout1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" Target="../slideLayouts/slideLayout1.xml"/>
          <Relationship Id="rIdTheme" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme" Target="../theme/theme1.xml"/>
        </Relationships>
        """
    }

    private static func slideLayoutXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sldLayout xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" type="title" preserve="1">
          <p:cSld name="Title and Content">
            <p:spTree>
              <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
              <p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>
            </p:spTree>
          </p:cSld>
        </p:sldLayout>
        """
    }

    private static func slideLayoutRels() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster" Target="../slideMasters/slideMaster1.xml"/>
        </Relationships>
        """
    }

    private static func themeXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Office Theme">
          <a:themeElements>
            <a:clrScheme name="Office">
              <a:dk1><a:sysClr val="windowText" lastClr="000000"/></a:dk1>
              <a:lt1><a:sysClr val="window" lastClr="FFFFFF"/></a:lt1>
              <a:dk2><a:srgbClr val="44546A"/></a:dk2>
              <a:lt2><a:srgbClr val="E7E6E6"/></a:lt2>
              <a:accent1><a:srgbClr val="4472C4"/></a:accent1>
              <a:accent2><a:srgbClr val="ED7D31"/></a:accent2>
              <a:accent3><a:srgbClr val="A5A5A5"/></a:accent3>
              <a:accent4><a:srgbClr val="FFC000"/></a:accent4>
              <a:accent5><a:srgbClr val="5B9BD5"/></a:accent5>
              <a:accent6><a:srgbClr val="70AD47"/></a:accent6>
              <a:hlink><a:srgbClr val="0563C1"/></a:hlink>
              <a:folHlink><a:srgbClr val="954F72"/></a:folHlink>
            </a:clrScheme>
            <a:fontScheme name="Office">
              <a:majorFont><a:latin typeface="Calibri Light"/><a:ea typeface=""/><a:cs typeface=""/></a:majorFont>
              <a:minorFont><a:latin typeface="Calibri"/><a:ea typeface=""/><a:cs typeface=""/></a:minorFont>
            </a:fontScheme>
            <a:fmtScheme name="Office">
              <a:fillStyleLst>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
              </a:fillStyleLst>
              <a:lnStyleLst>
                <a:ln w="6350"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln>
                <a:ln w="12700"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln>
                <a:ln w="19050"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln>
              </a:lnStyleLst>
              <a:effectStyleLst>
                <a:effectStyle><a:effectLst/></a:effectStyle>
                <a:effectStyle><a:effectLst/></a:effectStyle>
                <a:effectStyle><a:effectLst/></a:effectStyle>
              </a:effectStyleLst>
              <a:bgFillStyleLst>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
                <a:solidFill><a:schemeClr val="phClr"/></a:solidFill>
              </a:bgFillStyleLst>
            </a:fmtScheme>
          </a:themeElements>
        </a:theme>
        """
    }
}

// MARK: - OOXML Zip helper

enum OOXMLZipError: LocalizedError {
    case archiveCreationFailed
    var errorDescription: String? { "Failed to create OOXML archive" }
}

enum OOXMLZip {
    /// Build an in-memory ZIP archive from a list of (path, utf-8 string) entries.
    static func zip(entries: [(String, String)]) throws -> Data {
        let archive: Archive
        do {
            archive = try Archive(accessMode: .create)
        } catch {
            throw OOXMLZipError.archiveCreationFailed
        }
        for (path, content) in entries {
            guard let data = content.data(using: .utf8) else { throw DocumentError.encoding }
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                compressionMethod: .deflate,
                provider: { position, size -> Data in
                    let start = Int(position)
                    let end = min(start + size, data.count)
                    return data.subdata(in: start..<end)
                }
            )
        }
        guard let out = archive.data else { throw OOXMLZipError.archiveCreationFailed }
        return out
    }
}

// MARK: - Tiny shared helpers

private func escapeXML(_ s: String) -> String {
    var r = ""
    r.reserveCapacity(s.count + 8)
    for ch in s {
        switch ch {
        case "&": r += "&amp;"
        case "<": r += "&lt;"
        case ">": r += "&gt;"
        case "\"": r += "&quot;"
        case "'": r += "&apos;"
        default: r.append(ch)
        }
    }
    return r
}

private func iso8601Now() -> String {
    let fmt = ISO8601DateFormatter()
    fmt.formatOptions = [.withInternetDateTime]
    return fmt.string(from: Date())
}
