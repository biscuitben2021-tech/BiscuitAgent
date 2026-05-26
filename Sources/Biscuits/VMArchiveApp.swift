// VMArchiveApp.swift — Archive tool surface (Tier 1 §1.2 of tooladd4-22-4:16plan.md).
// Location: Sources/Biscuits/v2/
//
// Exposes 4 MCP tools: `archive_list`, `archive_extract`, `archive_create_zip`,
// `archive_create_tar`. ZIPFoundation handles ZIP read/write; tar is handled
// by a pure-Swift USTAR writer/reader in this file, with gzip composed from
// the `Compression` framework. Shell-out is explicitly off the table per the
// plan.
//
// Security (the load-bearing part of this file — do not delete the checks):
//
//   1. Zip-slip protection on extract: every entry path, after
//      `resolvingSymlinksInPath()`, must remain inside the resolved
//      destination directory. The check is `pathComponents.starts(with:)`
//      against the dest URL, not string prefix (which would miss the
//      `/dest` vs `/destEvil` case).
//   2. Entry-count cap: 100,000 entries. Anything larger is a zip-bomb
//      signal (many-tiny-files variant).
//   3. Decompressed-size cap: tracked live during extract. Abort at the
//      smaller of 10 GB absolute or 100x the source size.
//   4. Symlink entries are rejected outright — don't extract them even if
//      the link target would be in-bounds. The agent should not need
//      archive-originating symlinks, and supporting them is a footgun.
//   5. Path inputs (`path`, `output_path`, `dest_dir`, every path in
//      `paths[]`) route through `WorkspaceHandle.resolveSubpath` so a
//      `..` traversal or workspace escape is refused before the tool
//      ever touches the filesystem.

import Foundation
import Compression
import ZIPFoundation
#if canImport(Darwin)
import Darwin
#endif

@MainActor
final class VMArchiveApp: VMApp, ObservableObject {
    let descriptor = VMAppDescriptor(
        id: "archive",
        name: "Archive",
        systemImage: "shippingbox",
        colorHex: "#F97316",
        category: .utility,
        isBuiltIn: true,
        isInstalled: true,
        defaultWindowSize: VMWindowFrame(x: 160, y: 80, width: 640, height: 480)
    )

    let vmState: VMState

    /// Workspace handle injected by `AppCoordinator.adoptWorkspace`. Every
    /// LLM-provided path is resolved through this before any I/O happens.
    weak var workspace: WorkspaceHandle?

    // MARK: - Security caps (plan §1.2)

    /// Hard ceiling on entries within a single archive. Encountering more
    /// than this is a zip-bomb signal (many-tiny-files variant).
    static let maxArchiveEntries = 100_000

    /// Absolute cap on total bytes written during extract. Even a legitimate
    /// software archive is unlikely to exceed this.
    static let maxDecompressedBytes: Int64 = 10 * 1024 * 1024 * 1024  // 10 GB

    /// Ratio cap: decompressed size may not exceed source-archive size times
    /// this number. Catches the compression-ratio zip-bomb variant.
    static let maxExpansionRatio: Int64 = 100

    init(vmState: VMState) {
        self.vmState = vmState
    }

    func readableState() -> String {
        "Archive tools: list, extract, create_zip, create_tar."
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] {
        ["archive_list", "archive_extract", "archive_create_zip", "archive_create_tar"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "archive_list",
                   description: "List the entries in an archive (.zip, .tar, .tar.gz, .tgz). Returns name, size, compressed_size, and is_dir per entry.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the archive.")
                   ], required: ["path"]), format: format),
            h.tool(name: "archive_extract",
                   description: "Extract an archive into a workspace directory. Refuses zip-slip entries, symlinks, and zip bombs.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the archive."),
                       "dest_dir": h.stringProp("Workspace-relative destination directory."),
                       "entries": [
                           "type": "array",
                           "items": ["type": "string"],
                           "description": "Optional subset of entry names to extract. Omit to extract every entry."
                       ]
                   ], required: ["path", "dest_dir"]), format: format),
            h.tool(name: "archive_create_zip",
                   description: "Create a ZIP archive from a list of workspace files/directories.",
                   schema: h.schema(properties: [
                       "paths": [
                           "type": "array",
                           "items": ["type": "string"],
                           "description": "Workspace-relative paths (files or directories) to include."
                       ],
                       "output_path": h.stringProp("Workspace-relative destination ZIP path."),
                       "compression": h.stringProp("'default' or 'none'. Default: 'default'.")
                   ], required: ["paths", "output_path"]), format: format),
            h.tool(name: "archive_create_tar",
                   description: "Create a tar archive (optionally gzip-compressed) from a list of workspace files/directories.",
                   schema: h.schema(properties: [
                       "paths": [
                           "type": "array",
                           "items": ["type": "string"],
                           "description": "Workspace-relative paths (files or directories) to include."
                       ],
                       "output_path": h.stringProp("Workspace-relative destination .tar or .tar.gz path."),
                       "gzip": h.boolProp("If true, gzip-compress the tar stream before writing. Default: false.")
                   ], required: ["paths", "output_path"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["archive_list"].contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let p = call.arguments["path"]?.stringValue ?? ""
        switch call.name {
        case "archive_list": return "List archive: \(p)"
        case "archive_extract":
            let dest = call.arguments["dest_dir"]?.stringValue ?? ""
            return "Extract archive: \(p) → \(dest)"
        case "archive_create_zip":
            return "Create ZIP: \(call.arguments["output_path"]?.stringValue ?? "")"
        case "archive_create_tar":
            return "Create tar: \(call.arguments["output_path"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        do {
            switch call.name {
            case "archive_list":         return try await executeList(call, id: id)
            case "archive_extract":      return try await executeExtract(call, id: id)
            case "archive_create_zip":   return try await executeCreateZip(call, id: id)
            case "archive_create_tar":   return try await executeCreateTar(call, id: id)
            default: return err(id, "Unknown archive tool: \(call.name)")
            }
        } catch let fsError as FilesystemError {
            return err(id, fsError.localizedDescription)
        } catch {
            return err(id, error.localizedDescription)
        }
    }

    // MARK: - archive_list

    private func executeList(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        let url = try resolveHostURL(p)
        let kind = Self.archiveKind(for: url)

        switch kind {
        case .zip:
            guard let archive = try? Archive(url: url, accessMode: .read) else {
                return err(id, "Failed to open ZIP: \(p)")
            }
            var lines: [String] = []
            var count = 0
            for entry in archive {
                count += 1
                if count > Self.maxArchiveEntries {
                    return err(id, "Archive has more than \(Self.maxArchiveEntries) entries — refusing to list.")
                }
                let isDir = entry.type == .directory
                lines.append("\(isDir ? "[dir]" : "[file]") \(entry.path)  size=\(entry.uncompressedSize)  compressed=\(entry.compressedSize)")
            }
            if lines.isEmpty { return ok(id, "(empty archive)") }
            return ok(id, lines.joined(separator: "\n"))

        case .tar, .tarGz:
            let entries = try Self.readTarEntries(at: url, gzipped: kind == .tarGz, listOnly: true)
            if entries.isEmpty { return ok(id, "(empty archive)") }
            let lines = entries.map { entry -> String in
                let tag: String
                switch entry.typeflag {
                case TarEntry.TypeFlag.directory: tag = "[dir]"
                case TarEntry.TypeFlag.symlink, TarEntry.TypeFlag.hardlink: tag = "[link]"
                default: tag = "[file]"
                }
                return "\(tag) \(entry.name)  size=\(entry.size)"
            }
            return ok(id, lines.joined(separator: "\n"))

        case .unknown:
            return err(id, "Unsupported archive format: \(p). Expected .zip, .tar, .tar.gz, or .tgz.")
        }
    }

    // MARK: - archive_extract

    private func executeExtract(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        guard let destDir = call.arguments["dest_dir"]?.stringValue else { return err(id, "Missing dest_dir") }
        let selectedEntries = call.arguments["entries"]?.arrayValue?.compactMap { $0.stringValue }

        guard let ws = workspace else { throw FilesystemError.workspaceUnavailable }
        let archiveURL = try ws.resolveSubpath(p, containment: .workspaceExcludingCreds)
        let destURL = try ws.resolveSubpath(destDir, containment: .workspaceExcludingCreds)

        // Canonicalise and create the destination through the shared writer
        // so archive extraction cannot traverse a symlinked workspace parent.
        let canonicalDest = try WorkspaceSafeWriter.prepareDirectory(at: destURL, workspaceRoot: ws.rootURL)
        let destComponents = canonicalDest.pathComponents

        let archiveSize = Self.fileSize(at: archiveURL)
        // BUG FIX: floor `archiveSize` at 1 MiB before applying the ratio so
        // a `fileSize`-failure (returns 0) or genuinely tiny archive doesn't
        // make `byteCap = 0` and reject every entry as "size cap exceeded".
        // A 100:1 ratio against a 1 KiB stat-failed archive would otherwise
        // cap extraction at 100 KiB, which is below the size of many
        // legitimate compressed text archives. The absolute
        // `maxDecompressedBytes` ceiling (10 GiB) still applies. Also guard
        // against signed overflow: `maxExpansionRatio &* archiveSize` wraps
        // silently for archives near `Int64.max / 100` and could yield
        // a negative cap, defeating the size guard entirely.
        let effectiveArchiveSize = max(archiveSize, 1_048_576)
        let ratioCap: Int64 = {
            let (product, overflow) = effectiveArchiveSize.multipliedReportingOverflow(by: Self.maxExpansionRatio)
            return overflow ? Self.maxDecompressedBytes : product
        }()
        let byteCap = min(Self.maxDecompressedBytes, ratioCap)

        let kind = Self.archiveKind(for: archiveURL)
        var extractedPaths: [String] = []
        var totalBytes: Int64 = 0
        var entryCount = 0

        switch kind {
        case .zip:
            guard let archive = try? Archive(url: archiveURL, accessMode: .read) else {
                return err(id, "Failed to open ZIP: \(p)")
            }
            for entry in archive {
                entryCount += 1
                if entryCount > Self.maxArchiveEntries {
                    return err(id, "Archive entry cap exceeded (\(Self.maxArchiveEntries)).")
                }
                if let sel = selectedEntries, !sel.contains(entry.path) { continue }
                if entry.type == .symlink {
                    // Explicit refusal — do not extract symlink entries.
                    continue
                }
                guard let safeDest = Self.validateEntryPath(
                    entry.path,
                    under: canonicalDest,
                    rootComponents: destComponents
                ) else {
                    return err(id, "Refusing zip-slip entry: \(entry.path)")
                }
                if entry.type == .directory {
                    try WorkspaceSafeWriter.prepareDirectory(at: safeDest, workspaceRoot: ws.rootURL)
                    extractedPaths.append(safeDest.path)
                    continue
                }
                // `extract` invokes our closure in chunks. Track bytes as we
                // go so we can abort mid-extraction on a zip bomb.
                var entryBytes: Int64 = 0
                let staging = FileManager.default.temporaryDirectory
                    .appendingPathComponent("biscuits-archive-\(UUID().uuidString)")
                FileManager.default.createFile(atPath: staging.path, contents: nil)
                guard let handle = try? FileHandle(forWritingTo: staging) else {
                    return err(id, "Failed to open temporary output file.")
                }
                var closed = false
                defer {
                    if !closed { try? handle.close() }
                    try? FileManager.default.removeItem(at: staging)
                }
                do {
                    _ = try archive.extract(entry, bufferSize: 65_536) { chunk in
                        entryBytes += Int64(chunk.count)
                        totalBytes += Int64(chunk.count)
                        if totalBytes > byteCap {
                            throw ArchiveExtractionError.sizeCapExceeded(totalBytes, byteCap)
                        }
                        try handle.write(contentsOf: chunk)
                    }
                    try handle.close()
                    closed = true
                    try WorkspaceSafeWriter.copyFile(
                        from: staging,
                        to: safeDest,
                        workspaceRoot: ws.rootURL,
                        permissions: 0o600
                    )
                } catch let ArchiveExtractionError.sizeCapExceeded(got, cap) {
                    return err(id, "Decompressed size \(got) bytes exceeds cap \(cap) bytes — refusing.")
                }
                extractedPaths.append(safeDest.path)
                _ = entryBytes  // Suppress unused-let warning; kept for future logging.
            }

        case .tar, .tarGz:
            let entries = try Self.readTarEntries(at: archiveURL, gzipped: kind == .tarGz, listOnly: false)
            for entry in entries {
                entryCount += 1
                if entryCount > Self.maxArchiveEntries {
                    return err(id, "Archive entry cap exceeded (\(Self.maxArchiveEntries)).")
                }
                if let sel = selectedEntries, !sel.contains(entry.name) { continue }
                if entry.typeflag == TarEntry.TypeFlag.symlink
                    || entry.typeflag == TarEntry.TypeFlag.hardlink {
                    continue
                }
                guard let safeDest = Self.validateEntryPath(
                    entry.name,
                    under: canonicalDest,
                    rootComponents: destComponents
                ) else {
                    return err(id, "Refusing zip-slip entry: \(entry.name)")
                }
                if entry.typeflag == TarEntry.TypeFlag.directory {
                    try WorkspaceSafeWriter.prepareDirectory(at: safeDest, workspaceRoot: ws.rootURL)
                    extractedPaths.append(safeDest.path)
                    continue
                }
                totalBytes += Int64(entry.data.count)
                if totalBytes > byteCap {
                    return err(id, "Decompressed size \(totalBytes) bytes exceeds cap \(byteCap) bytes — refusing.")
                }
                try WorkspaceSafeWriter.write(entry.data, to: safeDest, workspaceRoot: ws.rootURL, permissions: 0o600)
                extractedPaths.append(safeDest.path)
            }

        case .unknown:
            return err(id, "Unsupported archive format: \(p). Expected .zip, .tar, .tar.gz, or .tgz.")
        }

        vmState.logActivity(.fileCreated, appID: "archive",
                            title: "Extracted \(extractedPaths.count) entry(ies)",
                            detail: destDir)
        return ok(id, "Extracted \(extractedPaths.count) entry(ies), \(totalBytes) bytes total.")
    }

    // MARK: - archive_create_zip

    private func executeCreateZip(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let pathsValue = call.arguments["paths"]?.arrayValue, !pathsValue.isEmpty else {
            return err(id, "Missing or empty paths[]")
        }
        guard let outPath = call.arguments["output_path"]?.stringValue else {
            return err(id, "Missing output_path")
        }
        let compressionMode = call.arguments["compression"]?.stringValue ?? "default"
        let compressionMethod: CompressionMethod = (compressionMode == "none") ? .none : .deflate

        guard let ws = workspace else { throw FilesystemError.workspaceUnavailable }
        let outURL = try ws.resolveSubpath(outPath, containment: .workspaceExcludingCreds)
        try WorkspaceSafeWriter.prepareParentDirectory(for: outURL, workspaceRoot: ws.rootURL)
        let stagedZip = FileManager.default.temporaryDirectory
            .appendingPathComponent("biscuits-archive-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: stagedZip) }
        guard let archive = try? Archive(url: stagedZip, accessMode: .create) else {
            return err(id, "Failed to create ZIP at \(outPath)")
        }

        var addedCount = 0
        for value in pathsValue {
            guard let p = value.stringValue else {
                return err(id, "paths[] contains a non-string entry")
            }
            let url = try resolveHostURL(p)
            try addToZip(archive: archive, sourceURL: url, relativeTo: url.deletingLastPathComponent(),
                         compressionMethod: compressionMethod, entryCount: &addedCount)
            if addedCount > Self.maxArchiveEntries {
                return err(id, "Exceeded archive entry cap (\(Self.maxArchiveEntries)).")
            }
        }

        try WorkspaceSafeWriter.copyFile(from: stagedZip, to: outURL, workspaceRoot: ws.rootURL, permissions: 0o600)
        let size = Self.fileSize(at: outURL)
        vmState.logActivity(.fileCreated, appID: "archive",
                            title: "Created ZIP (\(addedCount) entries)",
                            detail: outPath)
        return ok(id, "Wrote ZIP to \(outPath) (\(addedCount) entries, \(size) bytes).")
    }

    private func addToZip(archive: Archive,
                          sourceURL: URL,
                          relativeTo base: URL,
                          compressionMethod: CompressionMethod,
                          entryCount: inout Int) throws {
        let fm = FileManager.default
        // BUG FIX (symlink escape): use lstat via URLResourceValues to detect
        // symlinks BEFORE following them. A workspace-owned directory can
        // contain a symlink to (e.g.) `/etc/passwd` or `~/.ssh/id_rsa`; the
        // previous code used `fileExists(isDirectory:)` which silently
        // follows the link, then on the non-directory branch called
        // `archive.addEntry(fileURL:)` which reads the linked target. That
        // effectively made `archive_create_zip` an exfiltration primitive.
        // Skip symlinks entirely — matches `AgentOSFilesystem.listDirectory`
        // and `search` which already scrub symlinks.
        let rv = try sourceURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if rv.isSymbolicLink == true {
            return
        }
        let isDirBool = rv.isDirectory ?? false
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw ArchiveBuildError.missingSource(sourceURL.path)
        }
        let entryPath = Self.relativePath(of: sourceURL, under: base)
        if isDirBool {
            // Add the directory entry (trailing slash signals dir in ZIP).
            let dirEntry = entryPath.hasSuffix("/") ? entryPath : entryPath + "/"
            let provider: Provider = { _, _ in Data() }
            try archive.addEntry(
                with: dirEntry,
                type: .directory,
                uncompressedSize: Int64(0),
                compressionMethod: compressionMethod,
                provider: provider
            )
            entryCount += 1
            // Recurse into children.
            let children = (try? fm.contentsOfDirectory(at: sourceURL, includingPropertiesForKeys: nil)) ?? []
            for child in children {
                try addToZip(archive: archive, sourceURL: child, relativeTo: base,
                             compressionMethod: compressionMethod, entryCount: &entryCount)
            }
        } else {
            try archive.addEntry(with: entryPath, fileURL: sourceURL,
                                 compressionMethod: compressionMethod)
            entryCount += 1
        }
    }

    // MARK: - archive_create_tar

    private func executeCreateTar(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let pathsValue = call.arguments["paths"]?.arrayValue, !pathsValue.isEmpty else {
            return err(id, "Missing or empty paths[]")
        }
        guard let outPath = call.arguments["output_path"]?.stringValue else {
            return err(id, "Missing output_path")
        }
        let useGzip = call.arguments["gzip"]?.boolValue ?? false

        guard let ws = workspace else { throw FilesystemError.workspaceUnavailable }
        let outURL = try ws.resolveSubpath(outPath, containment: .workspaceExcludingCreds)

        // Build the raw tar stream in memory. For very large archives this
        // could be streamed to disk in 64 KB slabs; the simple in-memory
        // path keeps the implementation auditable for Tier 1 shipping and
        // matches how the other creation paths work.
        var tarData = Data()
        var addedCount = 0
        for value in pathsValue {
            guard let p = value.stringValue else {
                return err(id, "paths[] contains a non-string entry")
            }
            let url = try resolveHostURL(p)
            try addToTar(tarData: &tarData, sourceURL: url, relativeTo: url.deletingLastPathComponent(),
                         entryCount: &addedCount)
            if addedCount > Self.maxArchiveEntries {
                return err(id, "Exceeded archive entry cap (\(Self.maxArchiveEntries)).")
            }
        }
        // USTAR standard: two zero-filled 512-byte blocks at end of file.
        tarData.append(Data(count: 1024))

        let finalData: Data
        if useGzip {
            guard let gz = Self.gzipEncode(tarData) else {
                return err(id, "gzip compression failed")
            }
            finalData = gz
        } else {
            finalData = tarData
        }

        try WorkspaceSafeWriter.write(finalData, to: outURL, workspaceRoot: ws.rootURL, permissions: 0o600)
        vmState.logActivity(.fileCreated, appID: "archive",
                            title: "Created tar\(useGzip ? ".gz" : "") (\(addedCount) entries)",
                            detail: outPath)
        return ok(id, "Wrote tar\(useGzip ? ".gz" : "") to \(outPath) (\(addedCount) entries, \(finalData.count) bytes).")
    }

    private func addToTar(tarData: inout Data, sourceURL: URL, relativeTo base: URL,
                          entryCount: inout Int) throws {
        let fm = FileManager.default
        // BUG FIX (symlink escape): see `addToZip` — same class of bug. The
        // previous `Data(contentsOf: sourceURL)` on non-directory entries
        // silently followed symlinks, allowing `archive_create_tar` to read
        // arbitrary host files via a planted workspace symlink. Skip
        // symlinks before any read/stat that follows them.
        let rv = try sourceURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if rv.isSymbolicLink == true {
            return
        }
        let isDirBool = rv.isDirectory ?? false
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw ArchiveBuildError.missingSource(sourceURL.path)
        }
        let entryName = Self.relativePath(of: sourceURL, under: base)
        if isDirBool {
            let dirName = entryName.hasSuffix("/") ? entryName : entryName + "/"
            let header = Self.makeUStarHeader(
                name: dirName,
                size: 0,
                mode: 0o755,
                mtime: Int(Date().timeIntervalSince1970),
                typeflag: TarEntry.TypeFlag.directory
            )
            tarData.append(header)
            entryCount += 1
            let children = (try? fm.contentsOfDirectory(at: sourceURL, includingPropertiesForKeys: nil)) ?? []
            for child in children {
                try addToTar(tarData: &tarData, sourceURL: child, relativeTo: base,
                             entryCount: &entryCount)
            }
        } else {
            let data = try Data(contentsOf: sourceURL)
            let attrs = try fm.attributesOfItem(atPath: sourceURL.path)
            let mtime = (attrs[.modificationDate] as? Date) ?? Date()
            let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
            let header = Self.makeUStarHeader(
                name: entryName,
                size: Int64(data.count),
                mode: permissions,
                mtime: Int(mtime.timeIntervalSince1970),
                typeflag: TarEntry.TypeFlag.regular
            )
            tarData.append(header)
            tarData.append(data)
            // Each entry is padded to a 512-byte boundary.
            let padding = (512 - (data.count % 512)) % 512
            if padding > 0 {
                tarData.append(Data(count: padding))
            }
            entryCount += 1
        }
    }

    // MARK: - Path helpers

    /// Resolve an agent-supplied workspace path to a canonical host URL.
    private func resolveHostURL(_ path: String) throws -> URL {
        guard let ws = workspace else { throw FilesystemError.workspaceUnavailable }
        return try ws.resolveSubpath(path, containment: .workspaceExcludingCreds)
    }

    /// Return the path of `url` relative to `base`, with forward slashes.
    /// Used to name entries in created archives.
    private static func relativePath(of url: URL, under base: URL) -> String {
        let urlPath = url.standardizedFileURL.path
        let basePath = base.standardizedFileURL.path
        if urlPath.hasPrefix(basePath + "/") {
            return String(urlPath.dropFirst(basePath.count + 1))
        }
        return url.lastPathComponent
    }

    /// Zip-slip check. Given an entry's declared path inside the archive,
    /// return the safe destination URL iff:
    ///   1. The entry name doesn't start with `/` (absolute path).
    ///   2. Resolving the joined path + symlinks keeps it inside the dest.
    ///   3. No `..` component remains after resolution.
    static func validateEntryPath(_ entryPath: String,
                                  under dest: URL,
                                  rootComponents: [String]) -> URL? {
        let trimmed = entryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if trimmed.hasPrefix("/") { return nil }
        // Explicit `..` anywhere in the raw input is refused — even if the
        // canonicalisation below would absorb it.
        let rawComponents = trimmed.split(separator: "/").map(String.init)
        if rawComponents.contains("..") { return nil }

        let candidate = dest.appendingPathComponent(trimmed)
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        let resolvedComponents = resolved.pathComponents
        if resolvedComponents.contains("..") { return nil }
        guard resolvedComponents.starts(with: rootComponents) else { return nil }
        return resolved
    }

    private static func fileSize(at url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: - Archive kind

    private enum ArchiveKind { case zip, tar, tarGz, unknown }

    private static func archiveKind(for url: URL) -> ArchiveKind {
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".zip") { return .zip }
        if name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz") { return .tarGz }
        if name.hasSuffix(".tar") { return .tar }
        return .unknown
    }

    // MARK: - Tar (USTAR) writer
    //
    // USTAR is POSIX tar's most compatible header format: a single 512-byte
    // header with fixed-offset fields, terminated by two zero-filled 512-byte
    // blocks. We keep this handwritten (rather than pulling in a SwiftTar
    // dependency) because the data model is small and the security surface
    // shrinks further with fewer transitive dependencies.

    static func makeUStarHeader(name: String, size: Int64, mode: Int, mtime: Int, typeflag: UInt8) -> Data {
        var header = Data(count: 512)
        // Field offsets per POSIX.1-1988 ustar:
        //   name      [  0, 100)
        //   mode      [100, 108)
        //   uid       [108, 116)
        //   gid       [116, 124)
        //   size      [124, 136)
        //   mtime     [136, 148)
        //   chksum    [148, 156)  — filled with spaces for checksum
        //   typeflag  [156, 157)
        //   linkname  [157, 257)
        //   magic     [257, 263)  — "ustar\0"
        //   version   [263, 265)  — "00"
        //   uname     [265, 297)
        //   gname     [297, 329)
        //   devmajor  [329, 337)
        //   devminor  [337, 345)
        //   prefix    [345, 500)

        writeString(&header, at: 0, length: 100, value: String(name.prefix(100)))
        writeOctal(&header, at: 100, length: 8, value: Int64(mode & 0o7777))
        writeOctal(&header, at: 108, length: 8, value: 0)
        writeOctal(&header, at: 116, length: 8, value: 0)
        writeOctal(&header, at: 124, length: 12, value: size)
        writeOctal(&header, at: 136, length: 12, value: Int64(mtime))
        // Checksum placeholder (8 spaces).
        for i in 148..<156 { header[i] = 0x20 }
        header[156] = typeflag
        writeString(&header, at: 257, length: 6, value: "ustar")
        writeString(&header, at: 263, length: 2, value: "00")

        // Checksum: sum of all bytes (with checksum field treated as 8 spaces).
        var sum: Int = 0
        for b in header { sum &+= Int(b) }
        writeOctal(&header, at: 148, length: 7, value: Int64(sum))
        header[155] = 0x20  // trailing space after 6-digit octal + null

        return header
    }

    private static func writeString(_ data: inout Data, at offset: Int, length: Int, value: String) {
        let bytes = Array(value.utf8.prefix(length))
        for i in 0..<bytes.count { data[offset + i] = bytes[i] }
    }

    private static func writeOctal(_ data: inout Data, at offset: Int, length: Int, value: Int64) {
        // USTAR wants 0-padded octal, trailing null. Length includes the null.
        let octal = String(value, radix: 8)
        let padLen = max(0, length - 1 - octal.count)
        let padded = String(repeating: "0", count: padLen) + octal + "\0"
        let bytes = Array(padded.utf8)
        for i in 0..<min(length, bytes.count) { data[offset + i] = bytes[i] }
    }

    // MARK: - Tar reader

    struct TarEntry {
        enum TypeFlag {
            static let regular: UInt8 = 0x30           // '0'
            static let regularAlt: UInt8 = 0x00        // legacy '0'
            static let hardlink: UInt8 = 0x31          // '1'
            static let symlink: UInt8 = 0x32           // '2'
            static let directory: UInt8 = 0x35         // '5'
        }
        let name: String
        let size: Int64
        let typeflag: UInt8
        /// File contents. Empty for directories and list-only reads.
        let data: Data
    }

    static func readTarEntries(at url: URL, gzipped: Bool, listOnly: Bool) throws -> [TarEntry] {
        let raw = try Data(contentsOf: url)
        let body: Data
        if gzipped {
            guard let inflated = gunzipDecode(raw) else {
                throw ArchiveBuildError.gzipFailed
            }
            body = inflated
        } else {
            body = raw
        }
        var entries: [TarEntry] = []
        var offset = 0
        while offset + 512 <= body.count {
            let header = body.subdata(in: offset..<(offset + 512))
            // Empty header = end of archive.
            if header.allSatisfy({ $0 == 0 }) { break }
            guard let entry = parseTarHeader(header, bodyBytes: body, bodyOffset: offset, listOnly: listOnly) else {
                break
            }
            entries.append(entry.0)
            if entries.count > maxArchiveEntries {
                throw ArchiveBuildError.entryCapExceeded(maxArchiveEntries)
            }
            offset = entry.1
        }
        return entries
    }

    /// Parse a single 512-byte header and return the entry plus the new
    /// offset (past the header + data + padding). Returns nil on malformed
    /// input.
    private static func parseTarHeader(_ header: Data, bodyBytes: Data, bodyOffset: Int,
                                       listOnly: Bool) -> (TarEntry, Int)? {
        let name = readString(header, at: 0, length: 100)
        guard !name.isEmpty else { return nil }
        guard let sizeOctal = readOctal(header, at: 124, length: 12) else { return nil }
        let typeflag = header[156]

        // CRITICAL: validate `sizeOctal` and arithmetic against overflow / trap.
        //   - The 12-byte octal field can hold values up to (8^12)-1 ≈ 549 GB,
        //     enough to overflow Int on 32-bit platforms and produce values
        //     far larger than any legitimate tar entry.
        //   - `Int(sizeOctal)` of a negative or absurd value causes a Swift
        //     overflow trap on the `+` below.
        //   - Hard-cap entries at 2 GiB so a malformed archive can't OOM
        //     the host. Tar entries beyond that are degenerate for our use
        //     cases (the agent isn't unpacking disk images via this tool).
        let maxEntrySize: UInt64 = 2 * 1024 * 1024 * 1024  // 2 GiB
        guard sizeOctal <= maxEntrySize else { return nil }
        // Convert via UInt64 → Int safely. On 64-bit (the only platform we
        // ship to) the cap above guarantees `Int(sizeOctal)` fits.
        let sizeInt = Int(sizeOctal)
        guard sizeInt >= 0 else { return nil }

        // Check `bodyOffset + 512` and the subsequent arithmetic against
        // Int overflow using `addingReportingOverflow`.
        let (headerEnd, headerOverflow) = bodyOffset.addingReportingOverflow(512)
        if headerOverflow { return nil }
        let (dataEnd, dataOverflow) = headerEnd.addingReportingOverflow(sizeInt)
        if dataOverflow { return nil }
        let padding = ((512 - (sizeInt % 512)) % 512)
        let (padded, paddedOverflow) = dataEnd.addingReportingOverflow(padding)
        if paddedOverflow { return nil }
        guard dataEnd <= bodyBytes.count, padded <= bodyBytes.count else {
            return nil
        }
        let data: Data
        if listOnly || typeflag == TarEntry.TypeFlag.directory
                   || typeflag == TarEntry.TypeFlag.symlink
                   || typeflag == TarEntry.TypeFlag.hardlink {
            data = Data()
        } else {
            data = bodyBytes.subdata(in: headerEnd..<dataEnd)
        }
        let entry = TarEntry(name: name, size: Int64(sizeOctal), typeflag: typeflag, data: data)
        return (entry, padded)
    }

    private static func readString(_ data: Data, at offset: Int, length: Int) -> String {
        let slice = data.subdata(in: offset..<(offset + length))
        // Cut at the first NUL byte.
        var end = slice.count
        for (i, b) in slice.enumerated() where b == 0 { end = i; break }
        let trimmed = slice.prefix(end)
        return String(decoding: trimmed, as: UTF8.self)
    }

    private static func readOctal(_ data: Data, at offset: Int, length: Int) -> Int64? {
        let slice = data.subdata(in: offset..<(offset + length))
        let str = String(decoding: slice, as: UTF8.self)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
        guard !str.isEmpty else { return 0 }
        return Int64(str, radix: 8)
    }

    // MARK: - gzip (Compression framework wrapper)

    /// Gzip-compress `data`. Uses `Compression.zlib` and wraps the raw
    /// zlib stream with a minimal gzip header + trailer so the output is a
    /// standard .gz stream readable by `gunzip`, `tar zxvf`, etc.
    static func gzipEncode(_ data: Data) -> Data? {
        // RFC 1952 gzip header: 10 bytes.
        //   ID1=0x1f, ID2=0x8b, CM=8 (deflate), FLG=0, MTIME=0, XFL=0, OS=0x03 (Unix)
        var out = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])

        let src = [UInt8](data)
        // Destination buffer can need up to src.count * 1.001 + 12 bytes in
        // the worst case. A 2x headroom buffer is simpler and safe.
        let destCapacity = max(src.count * 2 + 64, 64)
        let destBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: destCapacity)
        defer { destBuffer.deallocate() }
        let written = src.withUnsafeBufferPointer { srcBuf -> Int in
            guard let srcBase = srcBuf.baseAddress else { return 0 }
            return compression_encode_buffer(
                destBuffer, destCapacity,
                srcBase, src.count,
                nil, COMPRESSION_ZLIB
            )
        }
        guard written > 0 else { return nil }
        out.append(destBuffer, count: written)

        // CRC32 + ISIZE (size mod 2^32), little-endian.
        let crc = crc32(of: src)
        let isize = UInt32(truncatingIfNeeded: data.count)
        var crcLE = crc.littleEndian
        var isizeLE = isize.littleEndian
        withUnsafeBytes(of: &crcLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &isizeLE) { out.append(contentsOf: $0) }
        return out
    }

    /// Gunzip (decompress) a standard gzip stream. Strips the 10-byte gzip
    /// header + 8-byte trailer, feeds the raw deflate stream to
    /// `Compression.zlib`.
    static func gunzipDecode(_ data: Data) -> Data? {
        guard data.count >= 18 else { return nil }
        guard data[0] == 0x1f, data[1] == 0x8b, data[2] == 0x08 else { return nil }
        var offset = 10
        let flags = data[3]
        // FEXTRA — 2-byte length + extras
        if flags & 0x04 != 0 {
            guard offset + 2 <= data.count else { return nil }
            let xlen = Int(data[offset]) | (Int(data[offset + 1]) << 8)
            offset += 2 + xlen
            if offset > data.count { return nil }
        }
        // FNAME — null-terminated
        if flags & 0x08 != 0 {
            while offset < data.count, data[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FCOMMENT — null-terminated
        if flags & 0x10 != 0 {
            while offset < data.count, data[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FHCRC — 2 bytes
        if flags & 0x02 != 0 { offset += 2 }

        let deflateEnd = data.count - 8
        guard offset < deflateEnd else { return nil }
        let deflateBytes = data.subdata(in: offset..<deflateEnd)

        // Expansion buffer starts at 4x; grow up to the 10 GB cap if needed.
        var capacity = max(deflateBytes.count * 4, 4096)
        while capacity < Int(maxDecompressedBytes) {
            let destBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            defer { destBuffer.deallocate() }
            let src = [UInt8](deflateBytes)
            let written = src.withUnsafeBufferPointer { srcBuf -> Int in
                guard let srcBase = srcBuf.baseAddress else { return 0 }
                return compression_decode_buffer(
                    destBuffer, capacity,
                    srcBase, src.count,
                    nil, COMPRESSION_ZLIB
                )
            }
            if written == 0 {
                // 0 means buffer too small (documented behaviour).
                capacity *= 2
                continue
            }
            return Data(bytes: destBuffer, count: written)
        }
        return nil
    }

    /// Reference implementation of CRC32 (IEEE polynomial 0xEDB88320).
    /// Used by gzipEncode to compute the trailer CRC.
    static func crc32(of bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for b in bytes {
            crc ^= UInt32(b)
            for _ in 0..<8 {
                crc = (crc & 1 != 0) ? (crc >> 1) ^ 0xEDB88320 : crc >> 1
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    // MARK: - ok/err

    private func ok(_ id: String, _ content: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: content)
    }
    private func err(_ id: String, _ msg: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: "Error: \(msg)", isError: true)
    }
}

// MARK: - Local errors

private enum ArchiveExtractionError: Error {
    case sizeCapExceeded(Int64, Int64)
}

private enum ArchiveBuildError: Error, LocalizedError {
    case missingSource(String)
    case gzipFailed
    case entryCapExceeded(Int)

    var errorDescription: String? {
        switch self {
        case .missingSource(let p): return "Source path does not exist: \(p)"
        case .gzipFailed: return "gzip compression failed"
        case .entryCapExceeded(let cap): return "Archive entry cap exceeded (\(cap))"
        }
    }
}
