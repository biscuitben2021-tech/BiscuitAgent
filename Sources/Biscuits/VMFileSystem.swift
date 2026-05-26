import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum VMFileSystemError: LocalizedError {
    case pathEscapesSandbox(String), fileNotFound(String), fileTooLarge, invalidPath(String), operationFailed(String)
    var errorDescription: String? {
        switch self {
        case .pathEscapesSandbox(let p): return "Path '\(p)' escapes sandbox."
        case .fileNotFound(let p): return "Not found: '\(p)'."
        case .fileTooLarge: return "File exceeds size limit."
        case .invalidPath(let p): return "Invalid path: '\(p)'."
        case .operationFailed(let r): return r
        }
    }
}

actor VMFileSystem {
    let root: URL
    private let fm: FileManager
    private let maxFileSize: Int

    init(root: URL? = nil, maxFileSize: Int = 10_485_760) {
        let r = root ?? BiscuitsStorage.directory(named: "v2/VMFiles")
        self.root = r.standardizedFileURL; self.fm = .default; self.maxFileSize = maxFileSize
        // Seed the sandbox skeleton synchronously. FileManager.default is the
        // shared singleton so it's safe to use without going through the
        // actor-isolated `self.fm` here.
        for d in ["documents", "code", "downloads", "scratch", "inbox", "outbox", "images"] {
            try? FileManager.default.createDirectory(at: r.appendingPathComponent(d),
                                                     withIntermediateDirectories: true)
        }
    }

    // MARK: - Read

    func readFile(_ path: String) throws -> String {
        let url = try resolve(path)
        guard fm.fileExists(atPath: url.path) else { throw VMFileSystemError.fileNotFound(path) }
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: - Write

    func writeFile(_ path: String, content: String) throws {
        let url = try resolve(path)
        let data = Data(content.utf8)
        guard data.count <= maxFileSize else { throw VMFileSystemError.fileTooLarge }
        try ensureParent(url)
        // TOCTOU umask wrap (fix #137, drift from #91): legacy VM file store
        // (notes, code, images) had the same 0644-world-readable window
        // between atomic-rename and setAttributes. User-authored notes
        // routinely contain credentials and PII. umask(0o077) + defer.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func writeData(_ path: String, data: Data) throws {
        let url = try resolve(path)
        guard data.count <= maxFileSize else { throw VMFileSystemError.fileTooLarge }
        try ensureParent(url)
        // TOCTOU umask wrap (fix #137 sibling): binary-write path hits the
        // same atomic-write defect as `writeFile`.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func readData(_ path: String) throws -> Data {
        let url = try resolve(path)
        guard fm.fileExists(atPath: url.path) else { throw VMFileSystemError.fileNotFound(path) }
        let data = try Data(contentsOf: url)
        guard data.count <= maxFileSize else { throw VMFileSystemError.fileTooLarge }
        return data
    }

    func appendFile(_ path: String, content: String) throws {
        let url = try resolve(path)
        if fm.fileExists(atPath: url.path) {
            let h = try FileHandle(forWritingTo: url); h.seekToEndOfFile(); h.write(Data(content.utf8)); h.closeFile()
        } else { try writeFile(path, content: content) }
    }

    // MARK: - List

    func listDirectory(_ path: String?) throws -> [VMFileNode] {
        let dir = path.flatMap { try? resolve($0) } ?? root
        guard fm.fileExists(atPath: dir.path) else { throw VMFileSystemError.fileNotFound(path ?? "/") }
        return try listNodes(at: dir, depth: 1)
    }

    // MARK: - Delete / Move

    func deleteFile(_ path: String) throws {
        let url = try resolve(path)
        guard fm.fileExists(atPath: url.path) else { throw VMFileSystemError.fileNotFound(path) }
        try fm.trashItem(at: url, resultingItemURL: nil)
    }

    func moveFile(from: String, to: String) throws {
        let fURL = try resolve(from); let tURL = try resolve(to)
        guard fm.fileExists(atPath: fURL.path) else { throw VMFileSystemError.fileNotFound(from) }
        try ensureParent(tURL)
        try fm.moveItem(at: fURL, to: tURL)
    }

    func createDirectory(_ path: String) throws {
        let url = try resolve(path)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
    }

    // MARK: - Search

    func search(query: String, nameOnly: Bool = false) throws -> [(path: String, preview: String)] {
        var results: [(String, String)] = []
        let q = query.lowercased()
        try enumerate { url, rel in
            if url.lastPathComponent.lowercased().contains(q) {
                results.append((rel, url.lastPathComponent))
            }
            if !nameOnly, !url.hasDirectoryPath, let c = try? String(contentsOf: url, encoding: .utf8) {
                for (i, line) in c.components(separatedBy: .newlines).enumerated() {
                    if line.lowercased().contains(q) {
                        results.append(("\(rel):\(i+1)", String(line.prefix(200))))
                        if results.count >= 50 { return }
                    }
                }
            }
        }
        return results
    }

    // MARK: - Tree

    func fileTree() throws -> VMFileNode {
        try buildTree(at: root, depth: 4)
    }

    // MARK: - Info

    func exists(_ path: String) -> Bool { (try? resolve(path)).map { fm.fileExists(atPath: $0.path) } ?? false }

    func totalSize() -> Int64 {
        var total: Int64 = 0
        try? enumerate { url, _ in
            if let s = try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64 { total += s }
        }
        return total
    }

    // MARK: - Private

    private func resolve(_ path: String) throws -> URL {
        let cleaned = path.trimmedBiscuitsValue.replacingOccurrences(of: "\\", with: "/")
        guard !cleaned.isEmpty else { throw VMFileSystemError.invalidPath(path) }
        let resolved = root.appendingPathComponent(cleaned).standardizedFileURL
        let rootPath = root.path
        guard resolved.path == rootPath || resolved.path.hasPrefix(rootPath + "/") else {
            throw VMFileSystemError.pathEscapesSandbox(path)
        }
        return resolved
    }

    private func ensureParent(_ url: URL) throws {
        let parent = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        }
    }

    private func listNodes(at dir: URL, depth: Int) throws -> [VMFileNode] {
        guard depth > 0 else { return [] }
        return try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey], options: .skipsHiddenFiles)
            .map { url in
                let rv = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                let isDir = rv.isDirectory ?? false
                let rel = url.path.replacingOccurrences(of: root.path + "/", with: "")
                return VMFileNode(path: rel, name: url.lastPathComponent, isDirectory: isDir,
                    children: isDir ? try? listNodes(at: url, depth: depth - 1) : nil,
                    fileSize: rv.fileSize.map { Int64($0) }, modifiedAt: rv.contentModificationDate)
            }
            .sorted { l, r in l.isDirectory != r.isDirectory ? l.isDirectory : l.name < r.name }
    }

    private func buildTree(at url: URL, depth: Int) throws -> VMFileNode {
        let rel = url.path.replacingOccurrences(of: root.path, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return VMFileNode(path: rel.isEmpty ? "/" : rel, name: url.lastPathComponent, isDirectory: true,
            children: depth > 0 ? try listNodes(at: url, depth: depth) : nil)
    }

    private func enumerate(handler: (URL, String) throws -> Void) throws {
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) else { return }
        for case let url as URL in en {
            try handler(url, url.path.replacingOccurrences(of: root.path + "/", with: ""))
        }
    }
}
