// LinuxFileTree.swift — Data models and cache for the Linux-driven filesystem
// All file browsing, metadata, and tree state lives here.

import Foundation

// MARK: - Linux File Node (unified with VMFileNode)

/// LinuxFileNode is the same type as VMFileNode — unified for the entire app.
/// VMFileNode now includes permissions and owner fields for Linux compatibility.
typealias LinuxFileNode = VMFileNode

// MARK: - Linux File Info (detailed stat)

struct LinuxFileInfo {
    let path: String
    let size: Int64
    let permissions: String
    let owner: String
    let group: String
    let modifiedAt: Date?
    let isSymlink: Bool
    let isDirectory: Bool
}

// MARK: - Errors

enum LinuxBridgeError: LocalizedError {
    case vmNotReady(String)
    case commandFailed(String)
    case fileNotFound(String)
    case pathEmpty

    var errorDescription: String? {
        switch self {
        case .vmNotReady(let msg): return "Linux VM not ready: \(msg)"
        case .commandFailed(let msg): return msg
        case .fileNotFound(let path): return "File not found: \(path)"
        case .pathEmpty: return "Empty path"
        }
    }
}

// MARK: - File Tree Cache

@MainActor
final class LinuxFileTreeCache {
    private struct Entry {
        let nodes: [LinuxFileNode]
        let fetchedAt: Date
    }

    private var cache: [String: Entry] = [:]
    private let staleDuration: TimeInterval

    init(staleDuration: TimeInterval = 5.0) {
        self.staleDuration = staleDuration
    }

    func get(_ path: String) -> [LinuxFileNode]? {
        guard let entry = cache[path] else { return nil }
        guard Date().timeIntervalSince(entry.fetchedAt) < staleDuration else {
            cache.removeValue(forKey: path)
            return nil
        }
        return entry.nodes
    }

    func set(_ path: String, nodes: [LinuxFileNode]) {
        cache[path] = Entry(nodes: nodes, fetchedAt: Date())
    }

    func invalidate(_ path: String) {
        cache.removeValue(forKey: path)
        // Also invalidate parent
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty { cache.removeValue(forKey: parent) }
    }

    func invalidateAll() {
        cache.removeAll()
    }

    func needsRefresh(_ path: String) -> Bool {
        get(path) == nil
    }
}

// MARK: - Parsing Helpers

enum LinuxOutputParser {

    /// Parse `ls -la --time-style=long-iso` output into LinuxFileNode array.
    /// Example line: `drwxr-xr-x  2 root root  4096 2024-01-15 10:30 documents`
    static func parseLsOutput(_ output: String, parentPath: String) -> [LinuxFileNode] {
        var nodes: [LinuxFileNode] = []
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("total ") else { continue }

            let parts = trimmed.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
            guard parts.count >= 9 else { continue }

            let perms = String(parts[0])
            let owner = String(parts[2])
            let sizeStr = String(parts[4])
            let dateStr = String(parts[5])
            let timeStr = String(parts[6])
            let name = String(parts[8...].joined(separator: " "))

            guard name != "." && name != ".." else { continue }

            let isDir = perms.hasPrefix("d")
            let isLink = perms.hasPrefix("l")
            let size = Int64(sizeStr)
            let cleanName = isLink ? name.components(separatedBy: " -> ").first ?? name : name
            let childPath = parentPath == "/" ? "/\(cleanName)" : "\(parentPath)/\(cleanName)"

            let date = parseLsDate(dateStr, timeStr)

            nodes.append(LinuxFileNode(
                path: childPath,
                name: cleanName,
                isDirectory: isDir,
                children: isDir ? nil : nil, // Children loaded lazily
                permissions: String(perms.dropFirst()), // Remove d/l/- prefix
                owner: owner,
                fileSize: isDir ? nil : size,
                modifiedAt: date
            ))
        }
        return nodes.sorted { l, r in l.isDirectory != r.isDirectory ? l.isDirectory : l.name.localizedCaseInsensitiveCompare(r.name) == .orderedAscending }
    }

    /// Parse `stat -c '%s %Y %U %G %A %F' <path>` output into LinuxFileInfo.
    static func parseStatOutput(_ output: String, path: String) -> LinuxFileInfo? {
        let parts = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 5)
        guard parts.count >= 6 else { return nil }
        let size = Int64(parts[0]) ?? 0
        let mtime = TimeInterval(parts[1]) ?? 0
        let owner = String(parts[2])
        let group = String(parts[3])
        let perms = String(parts[4])
        let ftype = String(parts[5])
        return LinuxFileInfo(
            path: path, size: size, permissions: perms,
            owner: owner, group: group,
            modifiedAt: Date(timeIntervalSince1970: mtime),
            isSymlink: ftype.contains("link"),
            isDirectory: ftype.contains("directory")
        )
    }

    private static func parseLsDate(_ dateStr: String, _ timeStr: String) -> Date? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.date(from: "\(dateStr) \(timeStr)")
    }
}
