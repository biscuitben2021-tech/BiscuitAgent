import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Workspace Safe Writer
//
// Shared write primitive for host-process writes into user-controlled
// workspace trees. `WorkspaceHandle.resolveSubpath` and
// `AgentOSFilesystem.containedURL` handle path resolution for their callers,
// but several app-owned stores still receive already-formed host URLs. This
// utility gives those sinks one canonical, symlink-safe write path:
//
//   1. derive a workspace-relative destination from a canonical workspace root
//   2. create parent directories without accepting symlink path components
//   3. write a unique temp sibling with O_NOFOLLOW_ANY
//   4. lstat the final target and refuse symlink overwrite before rename

enum WorkspaceSafeWriter {
    enum WriterError: LocalizedError {
        case outsideWorkspace(path: String, root: String)
        case invalidDestination(String)
        case symlinkRefused(String)
        case notADirectory(String)
        case posix(operation: String, path: String, errno: Int32)

        var errorDescription: String? {
            switch self {
            case .outsideWorkspace(let path, let root):
                return "Refusing to write '\(path)' because it is outside workspace root '\(root)'."
            case .invalidDestination(let path):
                return "Invalid workspace write destination: \(path)"
            case .symlinkRefused(let path):
                return "Refusing to write through symlinked workspace path: \(path)"
            case .notADirectory(let path):
                return "Workspace write parent is not a directory: \(path)"
            case .posix(let operation, let path, let errno):
                return "\(operation)(\(path)) failed: \(String(cString: strerror(errno)))"
            }
        }
    }

    private struct PreparedTarget {
        let root: URL
        let parent: URL
        let leaf: String
        let relativeParentComponents: [String]

        var target: URL {
            parent.appendingPathComponent(leaf, isDirectory: false).standardizedFileURL
        }
    }

    static func write(
        _ data: Data,
        to destination: URL,
        workspaceRoot: URL,
        permissions: mode_t = 0o600
    ) throws {
        let prepared = try preparedTargetInfo(for: destination, workspaceRoot: workspaceRoot)
        let target = prepared.target
        let tempName = ".\(prepared.leaf).tmp-\(UUID().uuidString)"

        #if canImport(Darwin)
        let parentFD = try openParentDirectory(prepared)
        defer { _ = Darwin.close(parentFD) }

        let flags: Int32 = O_WRONLY | O_CREAT | O_EXCL | O_TRUNC | O_NOFOLLOW | O_CLOEXEC
        let fd = Darwin.openat(parentFD, tempName, flags, permissions)
        guard fd >= 0 else {
            throw posixError("openat", "\(prepared.parent.path)/\(tempName)")
        }
        var isClosed = false
        defer {
            if !isClosed {
                _ = Darwin.close(fd)
            }
        }

        do {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var remaining = raw.count
                var pointer = base
                while remaining > 0 {
                    let written = Darwin.write(fd, pointer, remaining)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw posixError("write", "\(prepared.parent.path)/\(tempName)")
                    }
                    if written == 0 {
                        throw WriterError.posix(operation: "write", path: "\(prepared.parent.path)/\(tempName)", errno: EIO)
                    }
                    remaining -= written
                    pointer = pointer.advanced(by: written)
                }
            }
            if Darwin.close(fd) != 0 {
                isClosed = true
                throw posixError("close", "\(prepared.parent.path)/\(tempName)")
            }
            isClosed = true

            try refuseFinalSymlink(parentFD: parentFD, leaf: prepared.leaf, displayPath: target.path)
            if Darwin.renameat(parentFD, tempName, parentFD, prepared.leaf) != 0 {
                throw posixError("renameat", "\(prepared.parent.path)/\(tempName) -> \(target.path)")
            }
        } catch {
            _ = Darwin.unlinkat(parentFD, tempName, 0)
            throw error
        }
        #else
        let dir = target.deletingLastPathComponent()
        let temp = dir.appendingPathComponent(tempName, isDirectory: false)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: temp, options: .withoutOverwriting)
        try refuseFinalSymlink(at: target)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        try FileManager.default.moveItem(at: temp, to: target)
        #endif
    }

    static func writeString(
        _ string: String,
        to destination: URL,
        workspaceRoot: URL,
        permissions: mode_t = 0o600
    ) throws {
        try write(Data(string.utf8), to: destination, workspaceRoot: workspaceRoot, permissions: permissions)
    }

    static func copyFile(
        from source: URL,
        to destination: URL,
        workspaceRoot: URL,
        permissions: mode_t = 0o600,
        refuseSourceSymlink: Bool = true
    ) throws {
        if refuseSourceSymlink {
            try refuseFinalSymlink(at: source)
        }
        #if canImport(Darwin)
        let prepared = try preparedTargetInfo(for: destination, workspaceRoot: workspaceRoot)
        let target = prepared.target
        let tempName = ".\(prepared.leaf).tmp-\(UUID().uuidString)"

        let sourceFlags: Int32 = refuseSourceSymlink
            ? (O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            : (O_RDONLY | O_CLOEXEC)
        let srcFD = Darwin.open(source.path, sourceFlags)
        guard srcFD >= 0 else {
            throw posixError("open", source.path)
        }
        var sourceClosed = false
        defer {
            if !sourceClosed {
                _ = Darwin.close(srcFD)
            }
        }

        let parentFD = try openParentDirectory(prepared)
        defer { _ = Darwin.close(parentFD) }

        let destFlags: Int32 = O_WRONLY | O_CREAT | O_EXCL | O_TRUNC | O_NOFOLLOW | O_CLOEXEC
        let dstFD = Darwin.openat(parentFD, tempName, destFlags, permissions)
        guard dstFD >= 0 else {
            throw posixError("openat", "\(prepared.parent.path)/\(tempName)")
        }
        var destClosed = false
        defer {
            if !destClosed {
                _ = Darwin.close(dstFD)
            }
        }

        do {
            var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            while true {
                let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.read(srcFD, base, raw.count)
                }
                if bytesRead < 0 {
                    if errno == EINTR { continue }
                    throw posixError("read", source.path)
                }
                if bytesRead == 0 { break }

                try buffer.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var remaining = bytesRead
                    var pointer = base
                    while remaining > 0 {
                        let written = Darwin.write(dstFD, pointer, remaining)
                        if written < 0 {
                            if errno == EINTR { continue }
                            throw posixError("write", "\(prepared.parent.path)/\(tempName)")
                        }
                        if written == 0 {
                            throw WriterError.posix(operation: "write", path: "\(prepared.parent.path)/\(tempName)", errno: EIO)
                        }
                        remaining -= written
                        pointer = pointer.advanced(by: written)
                    }
                }
            }

            if Darwin.close(srcFD) != 0 {
                sourceClosed = true
                throw posixError("close", source.path)
            }
            sourceClosed = true

            if Darwin.close(dstFD) != 0 {
                destClosed = true
                throw posixError("close", "\(prepared.parent.path)/\(tempName)")
            }
            destClosed = true

            try refuseFinalSymlink(parentFD: parentFD, leaf: prepared.leaf, displayPath: target.path)
            if Darwin.renameat(parentFD, tempName, parentFD, prepared.leaf) != 0 {
                throw posixError("renameat", "\(prepared.parent.path)/\(tempName) -> \(target.path)")
            }
        } catch {
            _ = Darwin.unlinkat(parentFD, tempName, 0)
            throw error
        }
        #else
        let data = try Data(contentsOf: source)
        try write(data, to: destination, workspaceRoot: workspaceRoot, permissions: permissions)
        #endif
    }

    @discardableResult
    static func prepareParentDirectory(for destination: URL, workspaceRoot: URL) throws -> URL {
        let target = try preparedTarget(for: destination, workspaceRoot: workspaceRoot)
        return target.deletingLastPathComponent()
    }

    @discardableResult
    static func prepareDirectory(at directory: URL, workspaceRoot: URL) throws -> URL {
        let root = workspaceRoot.resolvingSymlinksInPath().standardizedFileURL
        let rawDirectory = directory.standardizedFileURL
        if rawDirectory.pathComponents == workspaceRoot.standardizedFileURL.pathComponents {
            try ensureExistingDirectoryNoSymlink(root)
            return root
        }
        let resolvedDirectory = directory.resolvingSymlinksInPath().standardizedFileURL
        if resolvedDirectory.pathComponents == root.pathComponents {
            try ensureExistingDirectoryNoSymlink(root)
            return root
        }
        let components = try relativeComponents(for: directory, workspaceRoot: workspaceRoot, canonicalRoot: root)
        return try ensureContainedDirectory(components: components, canonicalRoot: root)
    }

    private static func preparedTarget(for destination: URL, workspaceRoot: URL) throws -> URL {
        try preparedTargetInfo(for: destination, workspaceRoot: workspaceRoot).target
    }

    private static func preparedTargetInfo(for destination: URL, workspaceRoot: URL) throws -> PreparedTarget {
        let root = workspaceRoot.resolvingSymlinksInPath().standardizedFileURL
        let relative = try relativeComponents(for: destination, workspaceRoot: workspaceRoot, canonicalRoot: root)
        guard let leaf = relative.last, !leaf.isEmpty else {
            throw WriterError.invalidDestination(destination.path)
        }

        let parent = try ensureContainedDirectory(
            components: Array(relative.dropLast()),
            canonicalRoot: root
        )
        let target = parent.appendingPathComponent(leaf, isDirectory: false).standardizedFileURL
        guard target.pathComponents.starts(with: root.pathComponents) else {
            throw WriterError.outsideWorkspace(path: target.path, root: root.path)
        }
        guard !target.pathComponents.contains("..") else {
            throw WriterError.invalidDestination(target.path)
        }
        return PreparedTarget(
            root: root,
            parent: parent,
            leaf: leaf,
            relativeParentComponents: Array(relative.dropLast())
        )
    }

    private static func relativeComponents(
        for destination: URL,
        workspaceRoot: URL,
        canonicalRoot: URL
    ) throws -> [String] {
        let rawRoot = workspaceRoot.standardizedFileURL.pathComponents
        let rawDestination = destination.standardizedFileURL.pathComponents
        let canonicalRootComponents = canonicalRoot.pathComponents

        let relative: ArraySlice<String>
        if rawDestination.starts(with: rawRoot) {
            relative = rawDestination.dropFirst(rawRoot.count)
        } else {
            let resolvedDestination = destination.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard resolvedDestination.starts(with: canonicalRootComponents) else {
                throw WriterError.outsideWorkspace(path: destination.path, root: canonicalRoot.path)
            }
            relative = resolvedDestination.dropFirst(canonicalRootComponents.count)
        }

        let components = Array(relative)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw WriterError.invalidDestination(destination.path)
        }
        return components
    }

    private static func ensureContainedDirectory(
        components: [String],
        canonicalRoot: URL
    ) throws -> URL {
        var current = canonicalRoot
        let rootComponents = canonicalRoot.pathComponents
        try ensureExistingDirectoryNoSymlink(current)

        for component in components {
            current = current.appendingPathComponent(component, isDirectory: true)
            try ensureExistingDirectoryNoSymlink(current)
            let resolved = current.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.pathComponents.starts(with: rootComponents),
                  !resolved.pathComponents.contains("..") else {
                throw WriterError.outsideWorkspace(path: resolved.path, root: canonicalRoot.path)
            }
            current = resolved
        }
        return current
    }

    private static func ensureExistingDirectoryNoSymlink(_ url: URL) throws {
        #if canImport(Darwin)
        var st = stat()
        if Darwin.lstat(url.path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw WriterError.symlinkRefused(url.path)
            }
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw WriterError.notADirectory(url.path)
            }
            return
        }
        let err = errno
        guard err == ENOENT else {
            throw WriterError.posix(operation: "lstat", path: url.path, errno: err)
        }
        if Darwin.mkdir(url.path, 0o777) != 0 {
            let mkdirErr = errno
            if mkdirErr != EEXIST {
                throw WriterError.posix(operation: "mkdir", path: url.path, errno: mkdirErr)
            }
        }
        var after = stat()
        guard Darwin.lstat(url.path, &after) == 0 else {
            throw posixError("lstat", url.path)
        }
        if (after.st_mode & S_IFMT) == S_IFLNK {
            throw WriterError.symlinkRefused(url.path)
        }
        guard (after.st_mode & S_IFMT) == S_IFDIR else {
            throw WriterError.notADirectory(url.path)
        }
        #else
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        #endif
    }

    private static func refuseFinalSymlink(at url: URL) throws {
        #if canImport(Darwin)
        var st = stat()
        if Darwin.lstat(url.path, &st) != 0 {
            let err = errno
            if err == ENOENT { return }
            throw WriterError.posix(operation: "lstat", path: url.path, errno: err)
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw WriterError.symlinkRefused(url.path)
        }
        #endif
    }

    #if canImport(Darwin)
    private static func openParentDirectory(_ prepared: PreparedTarget) throws -> Int32 {
        let rootFlags: Int32 = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var currentFD = Darwin.open(prepared.root.path, rootFlags)
        guard currentFD >= 0 else {
            throw posixError("open", prepared.root.path)
        }

        do {
            for component in prepared.relativeParentComponents {
                let nextFlags: Int32 = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                var nextFD = Darwin.openat(currentFD, component, nextFlags)
                if nextFD < 0, errno == ENOENT {
                    if Darwin.mkdirat(currentFD, component, 0o777) != 0, errno != EEXIST {
                        throw posixError("mkdirat", component)
                    }
                    nextFD = Darwin.openat(currentFD, component, nextFlags)
                }
                guard nextFD >= 0 else {
                    throw posixError("openat", component)
                }
                _ = Darwin.close(currentFD)
                currentFD = nextFD
            }
            return currentFD
        } catch {
            _ = Darwin.close(currentFD)
            throw error
        }
    }

    private static func refuseFinalSymlink(parentFD: Int32, leaf: String, displayPath: String) throws {
        var st = stat()
        if Darwin.fstatat(parentFD, leaf, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let err = errno
            if err == ENOENT { return }
            throw WriterError.posix(operation: "fstatat", path: displayPath, errno: err)
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw WriterError.symlinkRefused(displayPath)
        }
    }

    private static func posixError(_ operation: String, _ path: String) -> WriterError {
        WriterError.posix(operation: operation, path: path, errno: errno)
    }
    #endif
}
