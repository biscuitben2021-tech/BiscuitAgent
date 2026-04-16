import Foundation

/// Buckets the workspace auto-organizer and agent tools use to decide which
/// folder a new file belongs in. Every category is a first-class subfolder of
/// `/root/Workspace/`. Designed so the agent can produce any kind of output
/// and the file always lands somewhere sensible — no flat `/root/` dumps.
enum WorkspaceKind: String, Codable, CaseIterable, Identifiable {
    case chat      // Markdown transcripts of conversations
    case chart     // Visualization PNGs from viz_* tools
    case code      // Source files (swift/py/js/ts/rs/go/…)
    case document  // Markdown / text reports
    case image     // AI-generated images, screenshots
    case export    // Files marked for export

    var id: String { rawValue }

    /// Name of the subfolder inside `/root/Workspace/`.
    var folderName: String {
        switch self {
        case .chat:     return "Chats"
        case .chart:    return "Charts"
        case .code:     return "Code"
        case .document: return "Documents"
        case .image:    return "Images"
        case .export:   return "Exports"
        }
    }

    var displayName: String {
        switch self {
        case .chat:     return "Chats"
        case .chart:    return "Charts"
        case .code:     return "Code"
        case .document: return "Documents"
        case .image:    return "Images"
        case .export:   return "Exports"
        }
    }

    var systemImage: String {
        switch self {
        case .chat:     return "text.bubble"
        case .chart:    return "chart.bar"
        case .code:     return "chevron.left.forwardslash.chevron.right"
        case .document: return "doc.text"
        case .image:    return "photo"
        case .export:   return "square.and.arrow.up"
        }
    }

    // MARK: - Extension matching

    /// File extensions that should auto-route into this category when the
    /// organizer sweeps loose files, or when the agent writes a file without
    /// specifying a directory. Lowercased, no leading dot.
    var extensions: Set<String> {
        switch self {
        case .chat:
            return ["chatmd"] // Synthetic — only the ChatAutoSaver writes here.
        case .chart:
            // Chart PNGs go here when produced by viz_* tools. Bare .png
            // files from other sources route to .image instead.
            return []
        case .code:
            return [
                "swift", "py", "js", "ts", "jsx", "tsx", "mjs", "cjs",
                "go", "rs", "java", "kt", "kts", "c", "h", "cpp", "hpp",
                "cc", "hh", "m", "mm", "rb", "php", "sh", "bash", "zsh",
                "fish", "sql", "graphql", "gql", "lua", "r", "dart", "cs",
                "fs", "vb", "scala", "pl", "pm", "html", "htm", "css",
                "scss", "less", "vue", "svelte", "toml", "yaml", "yml"
            ]
        case .document:
            return [
                "md", "markdown", "mdown", "mkd", "txt", "log", "rtf",
                "csv", "tsv", "pdf", "docx", "odt", "xlsx", "xls"
            ]
        case .image:
            return [
                "png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff", "tif",
                "heic", "heif", "svg", "ico"
            ]
        case .export:
            return [] // Export files keep their original extension.
        }
    }

    /// Bucket a path by extension. Falls back to `.document` (the catch-all)
    /// so organizer never drops files on the floor.
    static func categorize(path: String) -> WorkspaceKind {
        let ext = (path as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return .document }
        // Order matters only for overlapping extension sets — today none
        // overlap so linear scan is fine.
        for kind in WorkspaceKind.allCases {
            if kind.extensions.contains(ext) { return kind }
        }
        return .document
    }
}
