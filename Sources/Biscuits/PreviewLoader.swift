import Foundation
import AppKit
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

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
    private static let hexDumpByteLimit = 4_096

    private init() {}

    // MARK: - Kind detection

    nonisolated func kind(forExtension ext: String) -> PreviewKind {
        let e = ext.lowercased()
        if Self.imageExtensions.contains(e) { return .image }
        if e == "pdf" { return .pdf }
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
        guard let fileData = readPrefix(from: url, maxBytes: textPreviewByteLimit),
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
