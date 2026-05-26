import Foundation
import AppKit
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers
import ZIPFoundation

/// What kind of preview a given file should get.
enum PreviewKind: Equatable {
    case image
    case pdf
    case markdown
    case text(language: String?)
    case video
    case audio
    case model3D(isUSDZ: Bool)
    case archive
    case hexDump
    /// Office Open XML word-processing document (.docx). Loaded via
    /// NSAttributedString and rendered through the markdown pane.
    case docx
    /// Rich Text Format (.rtf). Loaded via NSAttributedString and rendered
    /// through the markdown pane.
    case rtf
    /// Excel Open XML workbook (.xlsx). Parsed minimally into a tab-separated
    /// table and rendered through the text pane.
    case xlsx
    /// PowerPoint Open XML deck (.pptx). Parsed minimally into a per-slide
    /// outline and rendered through the text pane.
    case pptx
    /// Local HTML / SVG file rendered through `WebsitePreviewPane` (WKWebView).
    /// Lets the user see the actual rendered website / vector graphic without
    /// having to handoff to Safari.
    case website
}

/// The fully resolved preview ready for a SwiftUI pane.
enum PreviewPayload {
    case image(NSImage, pixelSize: CGSize)
    case pdf(URL)
    case markdown(AttributedString, raw: String)
    case text(String, language: String?)
    case video(URL)
    case audio(URL)
    case model3D(URL)
    case archive(name: String, size: Int64)
    case hexDump(String)
    /// Rendered HTML / SVG. Carries the file URL through unchanged — the
    /// WebView mounts in `WebsitePreviewPane` and reads the bytes itself
    /// (so big files don't get pulled into memory by the loader).
    case website(URL)
    case error(String)
}

/// Centralised, off-main-thread loader that powers `FilePreviewView` and the
/// gallery thumbnails. The previous Images app crashed because it called
/// `NSImage(contentsOf:)` synchronously on the main actor for huge images,
/// which both blocked the UI and decoded full-resolution pixel data into
/// memory. This actor uses `CGImageSourceCreateThumbnailAtIndex` with
/// `kCGImageSourceThumbnailMaxPixelSize`, which decodes at the requested size
/// regardless of original resolution — fixing both the freeze and the OOM.
actor PreviewLoader {
    static let shared = PreviewLoader()

    private var cache: [URL: PreviewPayload] = [:]
    private var cacheOrder: [URL] = []
    private let cacheLimit = 64
    private static let textPreviewByteLimit = 1_048_576
    /// Markdown gets rendered as a single `Text(AttributedString)` inside a
    /// ScrollView; TextKit's AttributedString pipeline hits hard limits well
    /// before the 1 MB text cap and causes the window to render as a blank
    /// white rectangle. Cap the *rendered* document at 128 KB — that's well
    /// over any reasonable agent output while keeping SwiftUI layout stable.
    private static let markdownRenderByteLimit = 131_072
    private static let hexDumpByteLimit = 4_096

    private init() {}

    // MARK: - Kind detection

    nonisolated func kind(forExtension ext: String) -> PreviewKind {
        let e = ext.lowercased()
        if Self.imageExtensions.contains(e) { return .image }
        if e == "pdf" { return .pdf }
        if e == "docx" { return .docx }
        if e == "rtf"  { return .rtf }
        if e == "xlsx" { return .xlsx }
        if e == "pptx" { return .pptx }
        if Self.websiteExtensions.contains(e) { return .website }
        if Self.markdownExtensions.contains(e) { return .markdown }
        if Self.videoExtensions.contains(e) { return .video }
        if Self.audioExtensions.contains(e) { return .audio }
        if e == "usdz" { return .model3D(isUSDZ: true) }
        if Self.model3DExtensions.contains(e) { return .model3D(isUSDZ: false) }
        if Self.archiveExtensions.contains(e) { return .archive }
        if let lang = Self.textLanguage(forExtension: e) { return .text(language: lang) }
        if Self.textExtensions.contains(e) { return .text(language: nil) }
        // Unknown — fall back to a hex dump so the view never crashes
        return .hexDump
    }

    nonisolated func kind(for url: URL) -> PreviewKind {
        kind(forExtension: url.pathExtension)
    }

    // MARK: - Loading

    /// Loads a preview off the main thread. `thumbnail = true` returns a
    /// 256-pixel decode suitable for grid cells. `maxDimension` controls the
    /// non-thumbnail decode size for image previews.
    func load(url: URL, kind: PreviewKind, thumbnail: Bool = false, maxDimension: CGFloat = 1600) async -> PreviewPayload {
        if !thumbnail, let hit = cache[url] { return hit }

        let result: PreviewPayload = await Task.detached(priority: .userInitiated) {
            await Self.loadDetached(url: url, kind: kind, thumbnail: thumbnail, maxDimension: maxDimension)
        }.value

        if !thumbnail { insertCached(url: url, payload: result) }
        return result
    }

    private static func loadDetached(url: URL, kind: PreviewKind, thumbnail: Bool, maxDimension: CGFloat) async -> PreviewPayload {
        switch kind {
        case .image:
            return loadImage(url: url, thumbnail: thumbnail, maxDimension: maxDimension)
        case .pdf:
            // PDFView reads its own bytes — just hand it the URL.
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                return .error("Cannot read \(url.lastPathComponent)")
            }
            return .pdf(url)
        case .markdown:
            return loadMarkdown(url: url)
        case .text(let lang):
            return loadText(url: url, language: lang)
        case .video:
            return .video(url)
        case .audio:
            return .audio(url)
        case .model3D:
            return .model3D(url)
        case .archive:
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return .archive(name: url.lastPathComponent, size: size)
        case .hexDump:
            return loadHexDump(url: url)
        case .docx:
            return await loadAttributed(url: url, documentType: .officeOpenXML)
        case .rtf:
            return await loadAttributed(url: url, documentType: .rtf)
        case .xlsx:
            return loadXLSXOutline(url: url)
        case .pptx:
            return loadPPTXOutline(url: url)
        case .website:
            // The WebView reads the bytes itself via loadFileURL — we just
            // hand the URL through. Verify readability so a non-existent
            // path surfaces a friendly error instead of a blank pane.
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                return .error("Cannot read \(url.lastPathComponent)")
            }
            return .website(url)
        }
    }

    // MARK: - Image (the OOM fix)

    private static func loadImage(url: URL, thumbnail: Bool, maxDimension: CGFloat) -> PreviewPayload {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return .error("Unable to open image: \(url.lastPathComponent)")
        }
        let maxPixels: Int = thumbnail ? 256 : Int(maxDimension)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            return .error("Image decode failed: \(url.lastPathComponent)")
        }
        let pixelSize = CGSize(width: cg.width, height: cg.height)
        let nsImage = NSImage(cgImage: cg, size: pixelSize)
        return .image(nsImage, pixelSize: pixelSize)
    }

    // MARK: - Markdown

    private static func loadMarkdown(url: URL) -> PreviewPayload {
        guard let fileData = readPrefix(from: url, maxBytes: markdownRenderByteLimit),
              let raw = decodedText(from: fileData.data) else {
            return .error("Cannot read \(url.lastPathComponent)")
        }
        let renderedRaw = truncatedText(raw, totalBytes: fileData.totalBytes, truncated: fileData.truncated)
        let attr: AttributedString
        if let parsed = try? AttributedString(
            markdown: renderedRaw,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            attr = parsed
        } else {
            attr = AttributedString(renderedRaw)
        }
        return .markdown(attr, raw: renderedRaw)
    }

    // MARK: - Text / code

    private static func loadText(url: URL, language: String?) -> PreviewPayload {
        guard let fileData = readPrefix(from: url, maxBytes: textPreviewByteLimit),
              let text = decodedText(from: fileData.data) else {
            return .error("Cannot read \(url.lastPathComponent)")
        }
        let renderedText = truncatedText(text, totalBytes: fileData.totalBytes, truncated: fileData.truncated)
        return .text(renderedText, language: language)
    }

    // MARK: - Hex dump

    private static func loadHexDump(url: URL) -> PreviewPayload {
        guard let fileData = readPrefix(from: url, maxBytes: hexDumpByteLimit) else {
            return .error("Cannot read \(url.lastPathComponent)")
        }
        var out = ""
        var offset = 0
        let bytes = Array(fileData.data)
        while offset < bytes.count {
            let lineEnd = min(offset + 16, bytes.count)
            let chunk = bytes[offset..<lineEnd]
            let hex = chunk.map { String(format: "%02x", $0) }.joined(separator: " ")
            // Right-pad to 47 cols (16 bytes * 3 chars - 1 trailing space)
            let hexPadded = hex.padding(toLength: 47, withPad: " ", startingAt: 0)
            let ascii = String(chunk.map { (b: UInt8) -> Character in
                (b >= 32 && b < 127) ? Character(UnicodeScalar(b)) : "."
            })
            // Pure Swift string building — no NSString UTF-8 force-unwrap.
            out += String(format: "%08x  ", offset) + hexPadded + "  |" + ascii + "|\n"
            offset = lineEnd
        }
        if fileData.truncated {
            let remainingBytes = max(fileData.totalBytes - bytes.count, 0)
            out += "\n…\(remainingBytes) more bytes truncated"
        }
        return .hexDump(out)
    }

    private static func readPrefix(from url: URL, maxBytes: Int) -> (data: Data, totalBytes: Int, truncated: Bool)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        let totalBytes = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.intValue ?? 0
        let maxRead = maxBytes + 1
        guard let chunk = try? handle.read(upToCount: maxRead) else { return nil }

        let truncated = chunk.count > maxBytes || (totalBytes > maxBytes && totalBytes > 0)
        let prefix = truncated ? Data(chunk.prefix(maxBytes)) : chunk
        return (prefix, totalBytes, truncated)
    }

    private static func decodedText(from data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .isoLatin1) { return text }
        return nil
    }

    private static func truncatedText(_ text: String, totalBytes: Int, truncated: Bool) -> String {
        guard truncated else { return text }
        let sizeSuffix = totalBytes > 0 ? " (\(totalBytes) bytes total)" : ""
        return text + "\n\n[Preview truncated\(sizeSuffix)]"
    }

    // MARK: - DOCX / RTF (NSAttributedString)

    /// Load a DOCX or RTF as an `AttributedString` and surface as a markdown
    /// payload so the existing MarkdownPreviewPane renders it. NSAttributedString
    /// already understands officeOpenXML and rtf — no third-party parsers
    /// required. We hop to the main actor only for the AppKit-driven decode
    /// because NSAttributedString's document-type initializers must run on the
    /// main thread for some paths (HTML, attachment-bearing RTF).
    @MainActor
    private static func loadAttributed(url: URL, documentType: NSAttributedString.DocumentType) -> PreviewPayload {
        guard let data = try? Data(contentsOf: url) else {
            return .error("Cannot read \(url.lastPathComponent)")
        }
        // Cap input at 2 MB. NSAttributedString's officeOpenXML / RTF parser
        // is a heavy synchronous decoder; this method runs on the MainActor
        // (the Apple decoder requires it for HTML/attachment paths), and an
        // agent-authored 8 MB malformed OOXML/RTF blob could stall the main
        // thread for seconds — blanking the chat pane during streaming
        // (the project guardrails anti-pattern #5). 2 MB is well above any practical
        // text-document preview while keeping the layout pipeline responsive.
        let cap = 2 * 1024 * 1024
        let trimmed = data.count > cap ? data.prefix(cap) : data
        let opts: [NSAttributedString.DocumentReadingOptionKey: Any] = [
            .documentType: documentType
        ]
        guard let ns = try? NSAttributedString(data: trimmed, options: opts, documentAttributes: nil) else {
            return .error("Could not decode \(url.lastPathComponent)")
        }
        // Cap rendered length to keep the markdown pane responsive.
        let renderable: NSAttributedString
        if ns.length > 80_000 {
            let slice = ns.attributedSubstring(from: NSRange(location: 0, length: 80_000))
            let mut = NSMutableAttributedString(attributedString: slice)
            mut.append(NSAttributedString(string: "\n\n[Preview truncated — full document is \(ns.length) characters]"))
            renderable = mut
        } else {
            renderable = ns
        }
        let attr = AttributedString(renderable)
        let raw = renderable.string
        return .markdown(attr, raw: raw)
    }

    // MARK: - XLSX outline (minimal Office Open XML parse)

    /// Render an XLSX as a tab-separated text grid by reading the first sheet's
    /// shared strings + sheetData. The full reference implementation lives in
    /// Apple's docs; for preview we only need cell values, not formatting.
    /// Returns a `.text` payload (no language tag, monospace).
    private static func loadXLSXOutline(url: URL) -> PreviewPayload {
        guard let entries = readZIPEntries(url: url, names: ["xl/sharedStrings.xml", "xl/worksheets/sheet1.xml"]) else {
            return .error("Cannot read \(url.lastPathComponent)")
        }
        let sharedStrings = parseSharedStrings(xml: entries["xl/sharedStrings.xml"] ?? "")
        let table = parseSheet(xml: entries["xl/worksheets/sheet1.xml"] ?? "", strings: sharedStrings)
        var lines: [String] = []
        for row in table.prefix(500) {
            lines.append(row.joined(separator: "\t"))
        }
        if table.count > 500 {
            lines.append("\n[Preview truncated — \(table.count) rows total]")
        }
        if lines.isEmpty {
            return .text("[Empty workbook]", language: nil)
        }
        return .text(lines.joined(separator: "\n"), language: nil)
    }

    /// Render a PPTX as a per-slide outline (slide N: <title>\n  • bullet…).
    /// Reads ppt/slides/slideN.xml for each slide.
    private static func loadPPTXOutline(url: URL) -> PreviewPayload {
        guard let archive = try? Archive(url: url, accessMode: .read) else {
            return .error("Cannot read \(url.lastPathComponent)")
        }
        var slides: [(Int, String)] = []
        for entry in archive {
            // Match ppt/slides/slide<N>.xml — exclude rels.
            let path = entry.path
            guard path.hasPrefix("ppt/slides/slide"),
                  path.hasSuffix(".xml"),
                  !path.contains("_rels") else { continue }
            let suffix = path.dropFirst("ppt/slides/slide".count).dropLast(".xml".count)
            guard let n = Int(suffix) else { continue }
            var data = Data()
            _ = try? archive.extract(entry) { chunk in data.append(chunk) }
            guard let xml = String(data: data, encoding: .utf8) else { continue }
            slides.append((n, xml))
        }
        slides.sort { $0.0 < $1.0 }
        if slides.isEmpty {
            return .text("[No slides found]", language: nil)
        }
        var out: [String] = []
        for (n, xml) in slides {
            let texts = extractAllText(xml: xml)
            let title = texts.first ?? "(untitled)"
            out.append("Slide \(n): \(title)")
            for body in texts.dropFirst() {
                out.append("  • \(body)")
            }
            out.append("")
        }
        return .text(out.joined(separator: "\n"), language: nil)
    }

    // -- helpers for OOXML preview --

    /// Read a subset of UTF-8 entries out of a zip archive.
    private static func readZIPEntries(url: URL, names: [String]) -> [String: String]? {
        guard let archive = try? Archive(url: url, accessMode: .read) else { return nil }
        var out: [String: String] = [:]
        for name in names {
            guard let entry = archive[name] else { continue }
            var data = Data()
            _ = try? archive.extract(entry) { chunk in data.append(chunk) }
            if let s = String(data: data, encoding: .utf8) { out[name] = s }
        }
        return out
    }

    /// Pull <t> contents out of every <si> element in a sharedStrings.xml.
    /// Order matters — referenced by index from sheet cells. Each <si> may
    /// contain a single <t> OR rich-text <r><t>…</t></r> runs that we
    /// concatenate.
    private static func parseSharedStrings(xml: String) -> [String] {
        var result: [String] = []
        var cursor = xml.startIndex
        while let siStart = xml.range(of: "<si>", range: cursor..<xml.endIndex)?.upperBound,
              let siEnd = xml.range(of: "</si>", range: siStart..<xml.endIndex)?.lowerBound {
            let siBody = String(xml[siStart..<siEnd])
            // Walk every <t…>…</t> inside this <si>.
            var combined = ""
            var inner = siBody.startIndex
            while let tOpen = siBody.range(of: "<t", range: inner..<siBody.endIndex),
                  let tagEnd = siBody.range(of: ">", range: tOpen.upperBound..<siBody.endIndex),
                  let tClose = siBody.range(of: "</t>", range: tagEnd.upperBound..<siBody.endIndex) {
                combined += unescapeXML(String(siBody[tagEnd.upperBound..<tClose.lowerBound]))
                inner = tClose.upperBound
            }
            result.append(combined)
            cursor = siEnd
        }
        return result
    }

    /// Parse a sheet's <row><c>…</c></row> grid into a 2D `[[String]]`.
    private static func parseSheet(xml: String, strings: [String]) -> [[String]] {
        var rows: [[String]] = []
        var idx = xml.startIndex
        while let rowOpen = xml.range(of: "<row", range: idx..<xml.endIndex),
              let rowClose = xml.range(of: "</row>", range: rowOpen.upperBound..<xml.endIndex) {
            let rowBody = String(xml[rowOpen.upperBound..<rowClose.lowerBound])
            var cells: [String] = []
            var p = rowBody.startIndex
            while let cOpen = rowBody.range(of: "<c", range: p..<rowBody.endIndex) {
                // The <c …> tag's attributes (incl. t="s") run up to the next ">".
                guard let tagEnd = rowBody.range(of: ">", range: cOpen.upperBound..<rowBody.endIndex) else { break }
                let openTag = String(rowBody[cOpen.lowerBound..<tagEnd.upperBound])
                let isSharedString = openTag.contains("t=\"s\"")
                let isInlineString = openTag.contains("t=\"inlineStr\"")
                let isBoolean = openTag.contains("t=\"b\"")
                // Self-closing cell?
                if openTag.hasSuffix("/>") {
                    cells.append("")
                    p = tagEnd.upperBound
                    continue
                }
                guard let cClose = rowBody.range(of: "</c>", range: tagEnd.upperBound..<rowBody.endIndex) else { break }
                let body = String(rowBody[tagEnd.upperBound..<cClose.lowerBound])
                // Extract <v>…</v> for numeric / shared / boolean. <is><t>…</t></is> for inline string.
                let valueText: String = {
                    if isInlineString {
                        if let isOpen = body.range(of: "<is>"),
                           let isClose = body.range(of: "</is>", range: isOpen.upperBound..<body.endIndex) {
                            let isBody = String(body[isOpen.upperBound..<isClose.lowerBound])
                            if let tOpen = isBody.range(of: "<t"),
                               let tEnd = isBody.range(of: ">", range: tOpen.upperBound..<isBody.endIndex),
                               let tClose = isBody.range(of: "</t>", range: tEnd.upperBound..<isBody.endIndex) {
                                return unescapeXML(String(isBody[tEnd.upperBound..<tClose.lowerBound]))
                            }
                        }
                        return ""
                    }
                    guard let vOpen = body.range(of: "<v>"),
                          let vClose = body.range(of: "</v>", range: vOpen.upperBound..<body.endIndex) else {
                        return ""
                    }
                    let raw = unescapeXML(String(body[vOpen.upperBound..<vClose.lowerBound]))
                    if isSharedString, let i = Int(raw), i >= 0, i < strings.count {
                        return strings[i]
                    }
                    if isBoolean { return raw == "1" ? "TRUE" : "FALSE" }
                    return raw
                }()
                cells.append(valueText)
                p = cClose.upperBound
            }
            rows.append(cells)
            idx = rowClose.upperBound
        }
        return rows
    }

    /// Pull every <a:t>…</a:t> text out of a slide XML in document order.
    private static func extractAllText(xml: String) -> [String] {
        var out: [String] = []
        var idx = xml.startIndex
        while let open = xml.range(of: "<a:t", range: idx..<xml.endIndex),
              let tagEnd = xml.range(of: ">", range: open.upperBound..<xml.endIndex) {
            // Self-closing? skip.
            if xml[xml.index(before: tagEnd.upperBound)] == ">" && xml[xml.index(tagEnd.upperBound, offsetBy: -2, limitedBy: xml.startIndex) ?? xml.startIndex] == "/" {
                idx = tagEnd.upperBound
                continue
            }
            guard let close = xml.range(of: "</a:t>", range: tagEnd.upperBound..<xml.endIndex) else { break }
            let body = String(xml[tagEnd.upperBound..<close.lowerBound])
            let text = unescapeXML(body).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { out.append(text) }
            idx = close.upperBound
        }
        return out
    }

    private static func unescapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
         .replacingOccurrences(of: "&lt;", with: "<")
         .replacingOccurrences(of: "&gt;", with: ">")
         .replacingOccurrences(of: "&quot;", with: "\"")
         .replacingOccurrences(of: "&apos;", with: "'")
    }

    // MARK: - Cache

    private func insertCached(url: URL, payload: PreviewPayload) {
        if cache[url] == nil {
            cacheOrder.append(url)
        }
        cache[url] = payload
        while cacheOrder.count > cacheLimit {
            let evict = cacheOrder.removeFirst()
            cache.removeValue(forKey: evict)
        }
    }

    func clearCache() {
        cache.removeAll()
        cacheOrder.removeAll()
    }

    // MARK: - Extension tables

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff", "tif", "heic", "heif", "ico", "icns"
    ]
    private static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]
    private static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv"]
    private static let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "aac", "flac", "ogg", "opus"]
    private static let model3DExtensions: Set<String> = ["obj", "stl", "scn", "dae", "ply"]
    private static let archiveExtensions: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar"]
    /// Extensions that route through `WebsitePreviewPane`. SVG goes here too
    /// so users see the rendered vector instead of XML source — the text
    /// pane is still reachable by inspecting the file bytes.
    private static let websiteExtensions: Set<String> = ["html", "htm", "xhtml", "svg"]
    private static let textExtensions: Set<String> = [
        "txt", "log", "rtf", "csv", "tsv", "ini", "cfg", "conf", "env",
        "license", "readme", "todo", "changelog"
    ]

    private static func textLanguage(forExtension ext: String) -> String? {
        switch ext {
        case "swift": return "swift"
        case "py": return "python"
        case "js", "mjs", "cjs": return "javascript"
        case "ts", "tsx": return "typescript"
        case "jsx": return "javascript"
        case "json": return "json"
        case "yaml", "yml": return "yaml"
        case "toml": return "toml"
        case "xml", "plist": return "xml"
        case "html", "htm": return "html"
        case "css", "scss", "less": return "css"
        case "rs": return "rust"
        case "go": return "go"
        case "java", "kt": return "java"
        case "c", "h", "cpp", "hpp", "cc", "hh", "m", "mm": return "c"
        case "rb": return "ruby"
        case "php": return "php"
        case "sh", "bash", "zsh", "fish": return "shell"
        case "sql": return "sql"
        case "graphql", "gql": return "graphql"
        case "lua": return "lua"
        case "r": return "r"
        case "dart": return "dart"
        default: return nil
        }
    }
}
