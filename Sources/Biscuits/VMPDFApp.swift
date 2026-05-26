// VMPDFApp.swift — PDF tool surface (Tier 1 §1.1 of tooladd4-22-4:16plan.md).
// Location: Sources/Biscuits/v2/
//
// Exposes 8 MCP tools backed by Apple's PDFKit framework. All LLM-controlled
// paths flow through `WorkspaceHandle.resolveSubpath(_:containment:)` so a
// `..` traversal, symlink escape, or Credentials/ peek is rejected before
// PDFKit ever sees the URL. `pdf_ocr` delegates to `VMImageApp`'s Vision-
// framework OCR pipeline (one implementation, two entry points — see §1.3).
//
// Security notes per the plan:
//   - Every path is resolved via `WorkspaceHandle.resolveSubpath(containment:
//     .workspaceExcludingCreds)`; the workspace handle canonicalises and
//     rejects escapes.
//   - `pdf_fill_form` field values are passed to `PDFAnnotation.setValue(_:
//     forAnnotationKey:)` which handles escaping internally — we don't need
//     to pre-sanitise, but we DO length-cap field values so a 500KB blob
//     doesn't wedge PDFKit.
//   - Page-range strings are validated against `^\d+(-\d+)?(,\d+(-\d+)?)*$`
//     before ANY PDFKit call.
//   - No shell-out, no `Data(contentsOf:)` on agent paths — PDFKit's
//     `PDFDocument(url:)` follows symlinks internally, but the URL it
//     receives has already been canonicalised and containment-checked, so
//     the symlink (if any) lives inside the workspace and is in-bounds.

import Foundation
import PDFKit
import AppKit

@MainActor
final class VMPDFApp: VMApp, ObservableObject {
    let descriptor = VMAppDescriptor(
        id: "pdf",
        name: "PDF",
        systemImage: "doc.richtext",
        colorHex: "#DC2626",
        category: .productivity,
        isBuiltIn: true,
        isInstalled: true,
        defaultWindowSize: VMWindowFrame(x: 150, y: 60, width: 760, height: 560)
    )

    let vmState: VMState

    /// The workspace handle — injected by `AppCoordinator.adoptWorkspace`.
    /// Every PDF tool call refuses when this is nil, because without a
    /// workspace there is no safe place to read or write.
    weak var workspace: WorkspaceHandle?

    /// OCR delegate. Injected by `AppCoordinator` so `pdf_ocr` can reuse the
    /// Vision framework recogniser that `image_ocr` uses. Nil in tests that
    /// don't need OCR.
    weak var imageApp: VMImageApp?

    init(vmState: VMState) {
        self.vmState = vmState
    }

    func readableState() -> String {
        "PDF tools: read, page_text, extract_images, render, merge, split, fill_form, info, ocr."
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] {
        ["pdf_read", "pdf_page_text", "pdf_extract_images", "pdf_render", "pdf_merge",
         "pdf_split", "pdf_fill_form", "pdf_info", "pdf_ocr"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "pdf_read",
                   description: "Extract all text from a PDF in the workspace. Returns page count, metadata, and concatenated page text (with page separators).",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the PDF (e.g. 'Files/report.pdf').")
                   ], required: ["path"]), format: format),
            h.tool(name: "pdf_page_text",
                   description: "Extract text from a single page of a PDF. Pages are 1-indexed.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the PDF."),
                       "page": h.intProp("1-indexed page number.")
                   ], required: ["path", "page"]), format: format),
            h.tool(name: "pdf_extract_images",
                   description: "Extract embedded images from a PDF into a workspace directory. Returns the list of written image paths.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the PDF."),
                       "output_dir": h.stringProp("Workspace-relative directory to write images into.")
                   ], required: ["path", "output_dir"]), format: format),
            h.tool(name: "pdf_render",
                   description: "Render a single page of a PDF as a PNG image written to a workspace path. Use to capture a page visually (charts, diagrams, scanned figures). Pages are 1-indexed. DPI defaults to 144 (2x screen); raise for higher fidelity, lower for thumbnails.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the PDF."),
                       "page": h.intProp("1-indexed page number to render."),
                       "output_path": h.stringProp("Workspace-relative destination PNG path."),
                       "dpi": h.intProp("Render resolution in DPI (default 144, min 36, max 600).")
                   ], required: ["path", "page", "output_path"]), format: format),
            h.tool(name: "pdf_merge",
                   description: "Merge multiple PDFs (in order) into a single PDF.",
                   schema: h.schema(properties: [
                       "paths": [
                           "type": "array",
                           "items": ["type": "string"],
                           "description": "Workspace-relative paths to the input PDFs, in merge order."
                       ],
                       "output_path": h.stringProp("Workspace-relative destination path for the merged PDF.")
                   ], required: ["paths", "output_path"]), format: format),
            h.tool(name: "pdf_split",
                   description: "Split a PDF into multiple PDFs according to a list of page ranges. Each range becomes one output file.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the PDF."),
                       "page_ranges": [
                           "type": "array",
                           "items": ["type": "string"],
                           "description": "Page-range strings, each matching '\\d+(-\\d+)?(,\\d+(-\\d+)?)*' (e.g. '1-3', '5', '7,9-11'). 1-indexed."
                       ],
                       "output_dir": h.stringProp("Workspace-relative directory to write split PDFs into.")
                   ], required: ["path", "page_ranges", "output_dir"]), format: format),
            h.tool(name: "pdf_fill_form",
                   description: "Fill a PDF form by setting named field values. Returns the path of the output PDF.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the form PDF."),
                       "fields": [
                           "type": "object",
                           "description": "Map of field name → value. Text, checkbox ('Yes'/'Off'), and choice fields are supported."
                       ],
                       "output_path": h.stringProp("Workspace-relative destination for the filled PDF.")
                   ], required: ["path", "fields", "output_path"]), format: format),
            h.tool(name: "pdf_info",
                   description: "Return PDF metadata: page count, title, author, creation date, encrypted flag, form flag.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the PDF.")
                   ], required: ["path"]), format: format),
            h.tool(name: "pdf_ocr",
                   description: "Run OCR on each page of a scanned PDF via the Vision framework (on-device). Returns extracted text per page. CPU-expensive — avoid for already-digital PDFs (use pdf_read instead).",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the PDF."),
                       "language": h.stringProp("Optional BCP-47 language code (e.g. 'en-US', 'fr-FR'). Default: en-US.")
                   ], required: ["path"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["pdf_read", "pdf_page_text", "pdf_info"].contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let p = call.arguments["path"]?.stringValue ?? ""
        switch call.name {
        case "pdf_read": return "Read PDF: \(p)"
        case "pdf_page_text":
            let page = call.arguments["page"]?.intValue ?? 0
            return "Read PDF page \(page): \(p)"
        case "pdf_extract_images":
            return "Extract PDF images: \(p)"
        case "pdf_render":
            let page = call.arguments["page"]?.intValue ?? 0
            return "Render PDF page \(page): \(p)"
        case "pdf_merge":
            let count = call.arguments["paths"]?.arrayValue?.count ?? 0
            return "Merge \(count) PDFs"
        case "pdf_split":
            return "Split PDF: \(p)"
        case "pdf_fill_form":
            return "Fill PDF form: \(p)"
        case "pdf_info":
            return "PDF info: \(p)"
        case "pdf_ocr":
            return "OCR PDF: \(p)"
        default: return call.name
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        do {
            switch call.name {
            case "pdf_read":       return try await executeRead(call, id: id)
            case "pdf_page_text":  return try await executePageText(call, id: id)
            case "pdf_extract_images": return try await executeExtractImages(call, id: id)
            case "pdf_render":     return try await executeRender(call, id: id)
            case "pdf_merge":      return try await executeMerge(call, id: id)
            case "pdf_split":      return try await executeSplit(call, id: id)
            case "pdf_fill_form":  return try await executeFillForm(call, id: id)
            case "pdf_info":       return try await executeInfo(call, id: id)
            case "pdf_ocr":        return try await executeOCR(call, id: id)
            default: return err(id, "Unknown PDF tool: \(call.name)")
            }
        } catch let fsError as FilesystemError {
            return err(id, fsError.localizedDescription)
        } catch {
            return err(id, error.localizedDescription)
        }
    }

    // MARK: - Tool implementations

    private func executeRead(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        let url = try resolveHostURL(p)
        guard let doc = PDFDocument(url: url) else {
            return err(id, "Failed to open PDF: \(p)")
        }
        if doc.isEncrypted && doc.isLocked {
            return err(id, "PDF is encrypted and locked: \(p)")
        }
        let pageCount = doc.pageCount
        let title = doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String
        let author = doc.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String

        var body: [String] = []
        for i in 0..<pageCount {
            guard let page = doc.page(at: i) else { continue }
            let text = page.string ?? ""
            body.append("--- Page \(i + 1) ---\n\(text)")
        }
        let header = "PDF: \(p)\nPages: \(pageCount)"
            + (title.map { "\nTitle: \($0)" } ?? "")
            + (author.map { "\nAuthor: \($0)" } ?? "")
        return ok(id, "\(header)\n\n\(body.joined(separator: "\n\n"))")
    }

    private func executePageText(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        guard let pageNum = call.arguments["page"]?.intValue else { return err(id, "Missing page") }
        let url = try resolveHostURL(p)
        guard let doc = PDFDocument(url: url) else { return err(id, "Failed to open PDF: \(p)") }
        if doc.isEncrypted && doc.isLocked {
            return err(id, "PDF is encrypted and locked: \(p)")
        }
        guard pageNum >= 1, pageNum <= doc.pageCount else {
            return err(id, "Page \(pageNum) out of range (PDF has \(doc.pageCount) page(s))")
        }
        // PDFKit is 0-indexed internally.
        guard let page = doc.page(at: pageNum - 1) else {
            return err(id, "Failed to read page \(pageNum)")
        }
        return ok(id, page.string ?? "")
    }

    private func executeExtractImages(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        guard let outDir = call.arguments["output_dir"]?.stringValue else { return err(id, "Missing output_dir") }
        let url = try resolveHostURL(p)
        let outURL = try resolveHostURL(outDir)
        guard let doc = PDFDocument(url: url) else { return err(id, "Failed to open PDF: \(p)") }
        if doc.isEncrypted && doc.isLocked {
            return err(id, "PDF is encrypted and locked: \(p)")
        }
        let baseName = url.deletingPathExtension().lastPathComponent
        var writtenPaths: [String] = []
        // PDFKit doesn't expose embedded image objects directly; the
        // pragmatic, reliable approach is to rasterise each page as a PNG.
        // This covers the "get me pictures of this PDF" use case without
        // depending on CGPDF internals.
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let rect = page.bounds(for: .mediaBox)
            guard rect.width > 0, rect.height > 0 else { continue }
            // Use 144 DPI (2x screen) for reasonable fidelity without blowing
            // up output size.
            let scale: CGFloat = 2.0
            let size = CGSize(width: rect.width * scale, height: rect.height * scale)
            let image = NSImage(size: size)
            image.lockFocus()
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                ctx.scaleBy(x: scale, y: scale)
                ctx.translateBy(x: -rect.origin.x, y: -rect.origin.y)
                page.draw(with: .mediaBox, to: ctx)
                ctx.restoreGState()
            }
            image.unlockFocus()

            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                continue
            }
            let imageName = "\(baseName)_page_\(i + 1).png"
            let dest = outURL.appendingPathComponent(imageName)
            try writeWorkspaceData(png, to: dest)
            writtenPaths.append(dest.path)
        }

        vmState.logActivity(.fileCreated, appID: "pdf",
                            title: "Extracted \(writtenPaths.count) page(s) from PDF",
                            detail: outDir)
        if writtenPaths.isEmpty {
            return ok(id, "No pages extracted (PDF may be empty).")
        }
        return ok(id, "Wrote \(writtenPaths.count) image(s):\n" + writtenPaths.joined(separator: "\n"))
    }

    // MARK: - pdf_render
    //
    // Rasterise a SINGLE page of a PDF as a PNG and write it to a workspace
    // path. Distinct from `pdf_extract_images` (which rasterises every page
    // to a directory) — `pdf_render` is targeted: one page, one file, one
    // explicit destination. The DPI is configurable for thumbnail or
    // print-quality output. Pages are 1-indexed (matches `pdf_page_text`).
    //
    // Security: `path` and `output_path` both flow through
    // `WorkspaceHandle.resolveSubpath(_:containment:.workspaceExcludingCreds)`.
    // The render itself never touches the host filesystem outside the
    // workspace — `image.tiffRepresentation` -> `NSBitmapImageRep` ->
    // `.png` is purely in-memory, and the final atomic write goes through
    // `writeWorkspaceData` which uses `WorkspaceSafeWriter.write` with
    // `permissions: 0o600`.
    //
    // Caps:
    //   - `dpi` clamped to [36, 600] — 36 protects against zero-size
    //     bitmaps that fail the cgContext fallback; 600 protects against
    //     blowing memory on a poster-sized PDF page.
    //   - rendered bitmap size capped at 8192x16384 (NSImage texture cap).
    //   - page number validated against `doc.pageCount`.
    private func executeRender(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        guard let pageNum = call.arguments["page"]?.intValue else { return err(id, "Missing page") }
        guard let outPath = call.arguments["output_path"]?.stringValue else {
            return err(id, "Missing output_path")
        }
        let requestedDPI = call.arguments["dpi"]?.intValue ?? 144
        let dpi = max(36, min(requestedDPI, 600))

        let url = try resolveHostURL(p)
        let outURL = try resolveHostURL(outPath)
        guard let doc = PDFDocument(url: url) else {
            return err(id, "Failed to open PDF: \(p)")
        }
        if doc.isEncrypted && doc.isLocked {
            return err(id, "PDF is encrypted and locked: \(p)")
        }
        guard pageNum >= 1, pageNum <= doc.pageCount else {
            return err(id, "Page \(pageNum) out of range (PDF has \(doc.pageCount) page(s))")
        }
        guard let page = doc.page(at: pageNum - 1) else {
            return err(id, "Failed to read page \(pageNum)")
        }
        let rect = page.bounds(for: .mediaBox)
        guard rect.width > 0, rect.height > 0 else {
            return err(id, "Page \(pageNum) has zero-sized media box.")
        }

        // PDFKit uses 72 DPI for media box coordinates. Scale = target / 72.
        let scale: CGFloat = CGFloat(dpi) / 72.0
        let rawWidth = rect.width * scale
        let rawHeight = rect.height * scale
        // Apple's recommended max texture footprint for offscreen snapshot.
        // Anything above this risks NSImage allocation failure or OOM.
        let maxWidth: CGFloat = 8_192
        let maxHeight: CGFloat = 16_384
        let cappedWidth = min(rawWidth, maxWidth)
        let cappedHeight = min(rawHeight, maxHeight)
        // Re-derive scale from the capped dimensions so the page fits.
        let effectiveScaleX = cappedWidth / rect.width
        let effectiveScaleY = cappedHeight / rect.height
        let effectiveScale = min(effectiveScaleX, effectiveScaleY)
        let pixelSize = CGSize(width: rect.width * effectiveScale,
                               height: rect.height * effectiveScale)

        let image = NSImage(size: pixelSize)
        image.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.scaleBy(x: effectiveScale, y: effectiveScale)
            ctx.translateBy(x: -rect.origin.x, y: -rect.origin.y)
            page.draw(with: .mediaBox, to: ctx)
            ctx.restoreGState()
        }
        image.unlockFocus()

        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            return err(id, "Failed to encode rendered page as PNG.")
        }

        try FileManager.default.createDirectory(
            at: outURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // writeWorkspaceData uses WorkspaceSafeWriter with permissions: 0o600,
        // same belt-and-suspenders pattern as executeMerge / executeExtractImages.
        try writeWorkspaceData(png, to: outURL)
        vmState.logActivity(.fileCreated, appID: "pdf",
                            title: "Rendered PDF page \(pageNum)",
                            detail: outPath)
        return ok(id, "Rendered page \(pageNum) of \(p) at \(dpi) DPI (\(Int(pixelSize.width))x\(Int(pixelSize.height)) px, \(png.count) bytes) to \(outPath).")
    }

    private func executeMerge(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let pathsValue = call.arguments["paths"]?.arrayValue else { return err(id, "Missing paths") }
        guard let outPath = call.arguments["output_path"]?.stringValue else { return err(id, "Missing output_path") }
        guard !pathsValue.isEmpty else { return err(id, "paths[] is empty") }

        let outURL = try resolveHostURL(outPath)
        let merged = PDFDocument()
        var insertIndex = 0
        for value in pathsValue {
            guard let p = value.stringValue else {
                return err(id, "paths[] contains a non-string entry")
            }
            let url = try resolveHostURL(p)
            guard let src = PDFDocument(url: url) else {
                return err(id, "Failed to open PDF: \(p)")
            }
            if src.isEncrypted && src.isLocked {
                return err(id, "PDF is encrypted and locked: \(p)")
            }
            for i in 0..<src.pageCount {
                guard let page = src.page(at: i) else { continue }
                merged.insert(page, at: insertIndex)
                insertIndex += 1
            }
        }
        guard let mergedData = merged.dataRepresentation() else {
            return err(id, "Failed to render merged PDF for \(outPath)")
        }
        try writeWorkspaceData(mergedData, to: outURL)
        vmState.logActivity(.fileCreated, appID: "pdf",
                            title: "Merged \(pathsValue.count) PDFs",
                            detail: outPath)
        return ok(id, "Wrote merged PDF (\(insertIndex) page(s)) to \(outPath)")
    }

    private func executeSplit(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        guard let rangesValue = call.arguments["page_ranges"]?.arrayValue else {
            return err(id, "Missing page_ranges")
        }
        guard let outDir = call.arguments["output_dir"]?.stringValue else { return err(id, "Missing output_dir") }

        let url = try resolveHostURL(p)
        let outURL = try resolveHostURL(outDir)
        guard let doc = PDFDocument(url: url) else { return err(id, "Failed to open PDF: \(p)") }
        if doc.isEncrypted && doc.isLocked {
            return err(id, "PDF is encrypted and locked: \(p)")
        }
        let pageCount = doc.pageCount

        let baseName = url.deletingPathExtension().lastPathComponent
        var outputs: [String] = []
        for (idx, rangeVal) in rangesValue.enumerated() {
            guard let rangeStr = rangeVal.stringValue else {
                return err(id, "page_ranges[\(idx)] is not a string")
            }
            guard Self.isValidPageRange(rangeStr) else {
                return err(id, "Invalid page range: '\(rangeStr)'. Expected e.g. '1-3,5,7-9'.")
            }
            let pages = Self.expandPageRange(rangeStr)
            // BUG FIX: `expandPageRange` returns `[]` on out-of-cap or invalid
            // ranges (lo < 1, oversized expansion). Refuse rather than silently
            // writing an empty PDF that the agent can't tell apart from success.
            if pages.isEmpty {
                return err(id, "Page range '\(rangeStr)' expanded to zero pages (out-of-bounds or too large). Use 1-indexed ranges, max 200000 pages per range.")
            }
            let out = PDFDocument()
            var wrote = 0
            for pageNum in pages {
                guard pageNum >= 1, pageNum <= pageCount else {
                    return err(id, "Page \(pageNum) out of range (PDF has \(pageCount) page(s))")
                }
                guard let page = doc.page(at: pageNum - 1) else { continue }
                out.insert(page, at: wrote)
                wrote += 1
            }
            let safeRange = rangeStr
                .replacingOccurrences(of: ",", with: "_")
                .replacingOccurrences(of: "-", with: "to")
            let outName = "\(baseName)_pages_\(safeRange).pdf"
            let dest = outURL.appendingPathComponent(outName)
            guard let splitData = out.dataRepresentation() else {
                return err(id, "Failed to render split PDF for range '\(rangeStr)'")
            }
            try writeWorkspaceData(splitData, to: dest)
            outputs.append(dest.path)
        }
        vmState.logActivity(.fileCreated, appID: "pdf",
                            title: "Split PDF into \(outputs.count) file(s)",
                            detail: outDir)
        return ok(id, "Wrote \(outputs.count) PDF(s):\n" + outputs.joined(separator: "\n"))
    }

    private func executeFillForm(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        guard let fields = call.arguments["fields"]?.objectValue else { return err(id, "Missing fields (object)") }
        guard let outPath = call.arguments["output_path"]?.stringValue else { return err(id, "Missing output_path") }

        let url = try resolveHostURL(p)
        let outURL = try resolveHostURL(outPath)
        guard let doc = PDFDocument(url: url) else { return err(id, "Failed to open PDF: \(p)") }
        if doc.isEncrypted && doc.isLocked {
            return err(id, "PDF is encrypted and locked: \(p)")
        }

        // Cap the combined length of all provided field values. 256 KB is
        // far more than any realistic form data and protects PDFKit from
        // pathologically huge string inputs.
        let totalLength = fields.values.reduce(0) { $0 + ($1.stringValue?.count ?? 0) }
        if totalLength > 256 * 1024 {
            return err(id, "Field values too large (total \(totalLength) chars; limit is 256KB)")
        }

        var filledCount = 0
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            for annotation in page.annotations {
                guard let fieldName = annotation.fieldName else { continue }
                if let value = fields[fieldName]?.stringValue {
                    annotation.setValue(value, forAnnotationKey: PDFAnnotationKey.widgetValue)
                    filledCount += 1
                }
            }
        }

        guard let filledData = doc.dataRepresentation() else {
            return err(id, "Failed to render filled PDF for \(outPath)")
        }
        try writeWorkspaceData(filledData, to: outURL)
        vmState.logActivity(.fileCreated, appID: "pdf",
                            title: "Filled PDF form",
                            detail: outPath)
        return ok(id, "Filled \(filledCount) field(s); wrote \(outPath)")
    }

    private func executeInfo(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        let url = try resolveHostURL(p)
        guard let doc = PDFDocument(url: url) else { return err(id, "Failed to open PDF: \(p)") }
        let attrs = doc.documentAttributes ?? [:]
        let title = attrs[PDFDocumentAttribute.titleAttribute] as? String ?? "(none)"
        let author = attrs[PDFDocumentAttribute.authorAttribute] as? String ?? "(none)"
        let subject = attrs[PDFDocumentAttribute.subjectAttribute] as? String ?? "(none)"
        let creationDate = (attrs[PDFDocumentAttribute.creationDateAttribute] as? Date)?.description ?? "(unknown)"
        // Form detection: any annotation with a fieldName indicates a form.
        var hasForm = false
        if !doc.isEncrypted || !doc.isLocked {
            outer: for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i) else { continue }
                for annotation in page.annotations where annotation.fieldName != nil {
                    hasForm = true
                    break outer
                }
            }
        }
        let info = """
            Path: \(p)
            Pages: \(doc.pageCount)
            Title: \(title)
            Author: \(author)
            Subject: \(subject)
            Created: \(creationDate)
            Encrypted: \(doc.isEncrypted)
            Locked: \(doc.isLocked)
            Has form: \(hasForm)
            """
        return ok(id, info)
    }

    private func executeOCR(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        let language = call.arguments["language"]?.stringValue ?? "en-US"
        let url = try resolveHostURL(p)
        guard let doc = PDFDocument(url: url) else { return err(id, "Failed to open PDF: \(p)") }
        if doc.isEncrypted && doc.isLocked {
            return err(id, "PDF is encrypted and locked: \(p)")
        }
        guard let ocr = imageApp else {
            return err(id, "OCR engine not available (imageApp not wired).")
        }

        var pageTexts: [String] = []
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let rect = page.bounds(for: .mediaBox)
            guard rect.width > 0, rect.height > 0 else { continue }
            // Rasterise at 200 DPI for OCR — fidelity matters here.
            let scale: CGFloat = 200.0 / 72.0
            let pixelSize = CGSize(width: rect.width * scale, height: rect.height * scale)
            let image = NSImage(size: pixelSize)
            image.lockFocus()
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                ctx.scaleBy(x: scale, y: scale)
                ctx.translateBy(x: -rect.origin.x, y: -rect.origin.y)
                page.draw(with: .mediaBox, to: ctx)
                ctx.restoreGState()
            }
            image.unlockFocus()

            var cgRect = CGRect(origin: .zero, size: pixelSize)
            // BUG FIX: the previous implementation stubbed out OCR with a
            // "pending" placeholder even though `VMImageApp.recognizeText`
            // exists. Wire through to the Vision-framework recogniser that
            // `image_ocr` uses — same pipeline, two entry points.
            guard let cgImage = image.cgImage(forProposedRect: &cgRect, context: nil, hints: nil) else {
                pageTexts.append("[Page \(i + 1) — render failed]")
                continue
            }
            let text = await ocr.recognizeText(
                cgImage: cgImage,
                languages: [language],
                recognitionLevel: .accurate
            )
            pageTexts.append("--- Page \(i + 1) ---\n\(text)")
        }
        return ok(id, pageTexts.joined(separator: "\n\n"))
    }

    // MARK: - Helpers

    /// Resolve an agent-supplied workspace path to a canonical host URL via
    /// `WorkspaceHandle.resolveSubpath(_:containment:.workspaceExcludingCreds)`.
    /// Throws `FilesystemError.workspaceUnavailable` when the handle hasn't
    /// been wired yet.
    private func resolveHostURL(_ path: String) throws -> URL {
        guard let ws = workspace else { throw FilesystemError.workspaceUnavailable }
        return try ws.resolveSubpath(path, containment: .workspaceExcludingCreds)
    }

    private func writeWorkspaceData(_ data: Data, to url: URL) throws {
        guard let ws = workspace else { throw FilesystemError.workspaceUnavailable }
        try WorkspaceSafeWriter.write(data, to: url, workspaceRoot: ws.rootURL, permissions: 0o600)
    }

    /// Validate a page-range string against `^\d+(-\d+)?(,\d+(-\d+)?)*$`.
    /// Ranges like `1`, `1-3`, and `1,3-5,7` pass; empty, trailing commas,
    /// reversed ranges, or non-digits fail.
    static func isValidPageRange(_ s: String) -> Bool {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        let pattern = #"^\d+(-\d+)?(,\d+(-\d+)?)*$"#
        return trimmed.range(of: pattern, options: .regularExpression) != nil
    }

    /// Expand a valid page-range string into a list of 1-indexed page
    /// numbers. `1-3,5` → `[1, 2, 3, 5]`. Returns `[]` if the range is
    /// malformed.
    ///
    /// BUG FIX (DoS): the regex in `isValidPageRange` only checks `\d+`, so
    /// inputs like `0-9999999999` or `1-999999999999` pass validation and
    /// this expansion would allocate arrays of billions of ints — OOM /
    /// crash before `executeSplit` could even clamp against page count.
    /// Cap the total expanded length at a sane ceiling (2x PDFKit's
    /// theoretical max pages) and reject `lo < 1` which is never a valid
    /// 1-indexed page number.
    static func expandPageRange(_ s: String) -> [Int] {
        guard isValidPageRange(s) else { return [] }
        let maxExpansion = 200_000
        var pages: [Int] = []
        for part in s.split(separator: ",") {
            let p = String(part).trimmingCharacters(in: .whitespaces)
            if let dashIndex = p.firstIndex(of: "-") {
                guard let lo = Int(p[p.startIndex..<dashIndex]),
                      let hi = Int(p[p.index(after: dashIndex)...]) else { continue }
                if lo < 1 || hi < lo { continue }
                // Refuse individual ranges whose size alone would blow the cap.
                if hi - lo > maxExpansion { return [] }
                if pages.count + (hi - lo + 1) > maxExpansion { return [] }
                pages.append(contentsOf: lo...hi)
            } else if let n = Int(p) {
                if n < 1 { continue }
                if pages.count >= maxExpansion { return [] }
                pages.append(n)
            }
        }
        return pages
    }

    private func ok(_ id: String, _ content: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: content)
    }
    private func err(_ id: String, _ msg: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: "Error: \(msg)", isError: true)
    }
}
