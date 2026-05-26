// AgentOSFilesystem.swift — Pure-Swift filesystem operations for AgentOS.
// Replaces the serial-console shell-based file I/O of LinuxBridge with
// direct FileManager + POSIX calls against the sandboxed root.
// Location: Sources/Biscuits/v2/
//
// SECURITY
// --------
// Every agent-driven read / write / stat goes through three layers:
//
//   1. Agent-path → host URL translation via `AgentOSPaths.hostURL`
//      (rejects `..` traversal, requires the resolved path to sit under
//      `AgentOSPaths.root`).
//   2. Symlink-safe containment: the standardized + symlink-resolved URL
//      must STILL sit under the root. This closes the pre-existing
//      `Data(contentsOf:)` hole where a symlink inside the root could
//      point at `~/.ssh/id_rsa`.
//   3. TOCTOU hardening: every real I/O call opens the file with
//      `O_NOFOLLOW` via POSIX `open(2)`. Even if a symlink swap races
//      between the containment check and the open, the kernel refuses
//      to follow the link and the operation returns ELOOP.
//
// Writes additionally route through `AgentOSBridge` which checks shadow
// mode; this file keeps its own shadow check so the legacy direct-file
// API (e.g. `uploadFile(from:)` called off the main thread) still
// honours dry-run mode.

import Foundation

// POSIX API brought in via Darwin.
#if canImport(Darwin)
import Darwin
#endif

@MainActor
final class AgentOSFilesystem {
    private let fm = FileManager.default
    weak var vmState: VMState?
    weak var branchTracker: BranchTracker?
    let treeCache = LinuxFileTreeCache()

    // MARK: - Containment
    //
    // `containedURL(forAgentPath:)` is the single choke point every I/O
    // method must call. Returns a canonical host URL that has passed BOTH
    // the `AgentOSPaths.hostURL` traversal check AND the symlink-safe
    // containment re-check.

    /// Resolve an agent-visible path to a canonical host URL, refusing any
    /// path that escapes the AgentOS root via symlinks or `..` components.
    ///
    /// **Credentials vault:** the Credentials/ subpath is ALWAYS refused
    /// from this entry point — even if the caller passed `/Credentials/foo`
    /// explicitly, and even if a planted symlink resolves into Credentials.
    /// The host-process seatbelt profile can't confine this code path (the
    /// sandbox only applies to subprocess shells), so a symlink escalation
    /// via `files_write /workspace/trap` where `trap` is a symlink to
    /// `$ROOT/Credentials/secrets.enc` could otherwise overwrite the vault
    /// or — on read — return the encrypted blob to the LLM. All legitimate
    /// Credentials access routes through `CredentialStore` directly, not
    /// through the agent-facing filesystem bridge.
    private func containedURL(forAgentPath agentPath: String) throws -> URL {
        // Layer 1: AgentOSPaths rejects traversal and absolute escapes.
        let candidate = try AgentOSPaths.hostURL(forAgentPath: agentPath)

        // Layer 2: resolve symlinks in the path AND rebase the root so both
        // paths are canonicalised to the same form. Without this, a root
        // like `/Users/.../AgentOS` that is itself reached via a symlink
        // would false-positive on every containment check.
        let rootCanonical = AgentOSPaths.root.resolvingSymlinksInPath().standardizedFileURL
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL

        // `pathComponents` comparison is more robust than string prefix
        // because it guards against `/Users/bob/AgentOS` vs
        // `/Users/bob/AgentOS-other`: the second would slip past a naïve
        // `hasPrefix("/Users/bob/AgentOS")`.
        let rootComps = rootCanonical.pathComponents
        let resolvedComps = resolved.pathComponents
        guard resolvedComps.starts(with: rootComps) else {
            throw FilesystemError.outsideWorkspace(agentPath)
        }
        // Final traversal guard — if the resolved path contains a ".."
        // after canonicalisation (which should never happen but
        // `standardizedFileURL` has edge cases on non-existent paths),
        // refuse rather than risk it.
        guard !resolvedComps.contains("..") else {
            throw FilesystemError.pathTraversal(agentPath)
        }
        // Credentials vault deny — defense in depth. Blocks both an explicit
        // `/Credentials/...` path and a planted symlink whose resolved target
        // lands inside the vault directory. Matches the SBPL deny on the
        // sandboxed shell side so both code paths agree.
        //
        // BUG FIX: macOS APFS / HFS+ default volumes are case-insensitive on
        // disk but Swift String comparison is case-sensitive. A path like
        // `/credentials/secrets.enc` (lowercase) opens the SAME inode as
        // `/Credentials/secrets.enc` but `resolvedComps.starts(with: ["Credentials"])`
        // returned false, leaking the entire vault past this deny. Compare the
        // component tail with `caseInsensitiveCompare` so any case fold lands
        // on the same gate. The path AFTER the canonical root is what the
        // attacker controls; only those tail components need the case-fold —
        // the parent root path is locked in by `setRoot` so case there is fixed.
        //
        // HIGH fix (H1, 2026-05-18 core-services audit): also normalise to
        // NFC (precomposed) before the case-fold. APFS opens the same inode
        // for both NFC and NFD ("Crédentials" composed vs. "Cre" + combining
        // acute + "dentials" decomposed), but `caseInsensitiveCompare`
        // operates on the bytes — a decomposed component compared against
        // the literal `"Credentials"` returns `.orderedAscending` (no match)
        // and the deny silently passes. NFC-normalise both sides so APFS's
        // case-insensitive + normalisation-insensitive open behaviour is
        // faithfully reflected in the gate.
        let rootDepth = rootComps.count
        let tailComps = Array(resolvedComps.dropFirst(rootDepth))
        if let firstTail = tailComps.first {
            let normalised = firstTail.precomposedStringWithCanonicalMapping
            if normalised.caseInsensitiveCompare("Credentials") == .orderedSame {
                throw FilesystemError.credentialsLocked(agentPath)
            }
        }
        // Sensitive workspace-metadata deny — keep in sync with
        // WorkspaceHandle.isSensitiveMetadata. Closes the dual-path gap where
        // `.biscuits/api.json` (plaintext provider key) and
        // `.biscuits/master.key` (decrypts the entire credentials vault) would
        // otherwise be LLM-reachable via every files_* / document_create_* /
        // notes_* / code_* / archive_* / image_* tool that routes through this
        // layer. See bug-audit-2026-05-06 H1 and bug-audit-2026-05-08 C1.
        //
        // BUG FIX: same case-insensitive logic as Credentials above —
        // `/.BISCUITS/MASTER.KEY` opens the same inode on APFS as
        // `/.biscuits/master.key` but the prior `==` comparison missed it.
        // HIGH fix (H1): NFC-normalise the same way to defeat NFD bypasses.
        // BUG FIX (2026-05-19 audit, MEDIUM): previously required exactly
        // two tail components. A descendant path (`.biscuits/master.key/...`
        // under a future migration, or a hardlink that resolves through a
        // nested intermediate) would slip past the deny because the count
        // wouldn't equal 2. Match prefix-style: deny anything AT OR UNDER
        // `.biscuits/api.json` or `.biscuits/master.key`. Keep in sync with
        // `WorkspaceHandle.isSensitiveMetadata` (project_workspace_containment
        // dual-path rule).
        if tailComps.count >= 2 {
            let p0 = tailComps[0].precomposedStringWithCanonicalMapping
            let p1 = tailComps[1].precomposedStringWithCanonicalMapping
            if p0.caseInsensitiveCompare(".biscuits") == .orderedSame,
               (p1.caseInsensitiveCompare("api.json") == .orderedSame ||
                p1.caseInsensitiveCompare("master.key") == .orderedSame ||
                // HIGH fix (deep-bug-hunt): add migration_log.json to the
                // deny list to match WorkspaceHandle.isSensitiveMetadata.
                // Closes the dual-path drift where this file was reachable
                // via agent paths despite being denied on the WorkspaceHandle
                // path. Contains source/destination path triples + prior
                // install layout that constitutes reconnaissance material.
                p1.caseInsensitiveCompare("migration_log.json") == .orderedSame) {
                throw FilesystemError.credentialsLocked(agentPath)
            }
        }
        return resolved
    }

    // MARK: - POSIX read helpers
    //
    // The kernel's `O_NOFOLLOW` is our belt-and-braces defence against a
    // TOCTOU window where an attacker swaps a regular file for a symlink
    // between `containedURL` (which resolves symlinks) and the open call.
    // If the file is a symlink at open-time, `open(2)` returns ELOOP and
    // we refuse with `FilesystemError.symlinkRefused`.

    /// Read the entire contents of `url` with O_NOFOLLOW. Returns raw bytes.
    /// Throws `symlinkRefused` on ELOOP and `fileNotFound` on ENOENT so
    /// callers can map errors back to the agent-facing path.
    private func readBytesNoFollow(_ url: URL, agentPath: String) throws -> Data {
        let path = url.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            switch err {
            case ELOOP:
                throw FilesystemError.symlinkRefused(agentPath)
            case ENOENT:
                throw LinuxBridgeError.fileNotFound(agentPath)
            default:
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(err),
                    userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(err))]
                )
            }
        }
        defer { close(fd) }

        // Read in 64 KB chunks. We don't cap total size here because some
        // legitimate file reads (a 10 MB log, a 4 MB PDF) are larger than
        // any reasonable chunk boundary; the caller ultimately truncates
        // for display.
        var buffer = Data()
        let chunkSize = 65_536
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let n = chunk.withUnsafeMutableBufferPointer { ptr in
                read(fd, ptr.baseAddress, chunkSize)
            }
            if n < 0 {
                let err = errno
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(err),
                    userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(err))]
                )
            }
            if n == 0 { break }
            buffer.append(chunk, count: n)
        }
        return buffer
    }

    /// `lstat`-based symlink refusal. Used before path-based I/O
    /// (`copyItem`, `moveItem`, `attributesOfItem`) that silently follows
    /// symlinks. The window between this check and the subsequent call is
    /// still open to a real-time attacker, but:
    ///   (1) the sandbox profile denies writes outside the workspace root,
    ///       so an attacker would need to already be inside the workspace;
    ///   (2) shrinking the window to one `lstat` -> one syscall is
    ///       meaningfully better than the previous multi-millisecond
    ///       `containedURL` -> `FileManager.copyItem` gap.
    /// For the strongest guarantee we'd have to port these callers to
    /// fd-based `fcopyfile` / `renameatx_np`, but the existing `O_NOFOLLOW`
    /// read path plus this pre-op lstat covers the realistic threat.
    private func refuseIfSymlink(_ url: URL, agentPath: String) throws {
        var st = stat()
        let result = url.path.withCString { path -> Int32 in
            lstat(path, &st)
        }
        if result != 0 {
            let err = errno
            if err == ENOENT {
                // Caller decides whether a missing file is fatal.
                return
            }
            throw NSError(
                domain: NSPOSIXErrorDomain, code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(err))]
            )
        }
        // S_IFMT = file-type bits; S_IFLNK = symlink.
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw FilesystemError.symlinkRefused(agentPath)
        }
    }

    // MARK: Read

    /// Raw read bypassing branch interception. Used by BranchTracker itself.
    ///
    /// Important: `Data(contentsOf:)` is BANNED here because it silently
    /// follows symlinks. The old implementation allowed an agent that could
    /// write inside the root to plant a symlink → `~/.ssh/id_rsa` and then
    /// `files_read /home/attack` would return its own user's private key.
    func readFileRaw(_ agentPath: String) async throws -> String {
        let url = try containedURL(forAgentPath: agentPath)
        let data = try readBytesNoFollow(url, agentPath: agentPath)
        return String(decoding: data, as: UTF8.self)
    }

    /// Byte-accurate read for files whose contents may be binary (PNG, PDF,
    /// ZIP, SQLite, …). The String-returning variant substitutes U+FFFD for
    /// every invalid UTF-8 byte and silently corrupts any binary pipeline.
    /// Use THIS for any path that then feeds back into a write on the host
    /// filesystem (branch accept, move across volumes, etc.). (R2 fix.)
    func readFileBytes(_ agentPath: String) async throws -> Data {
        let url = try containedURL(forAgentPath: agentPath)
        return try readBytesNoFollow(url, agentPath: agentPath)
    }

    func readFile(_ agentPath: String) async throws -> String {
        if let tracker = branchTracker, tracker.isWorkspacePath(agentPath) {
            if tracker.isBranchDeleted(agentPath) {
                throw LinuxBridgeError.fileNotFound(agentPath)
            }
            if let branchPath = tracker.branchPathFor(agentPath) {
                return try await readFileRaw(branchPath)
            }
        }
        return try await readFileRaw(agentPath)
    }

    // MARK: Write

    func writeFile(_ agentPath: String, content: String) async throws {
        if let tracker = branchTracker, tracker.isWorkspacePath(agentPath) {
            let contentBefore = try? await readFileRaw(agentPath)
            let branchPath = await tracker.branchForWrite(agentPath, contentBefore: contentBefore)
            try writeRaw(branchPath, content: content)
            tracker.updateContentAfter(agentPath, content: content)
            treeCache.invalidateAll()
            return
        }
        try writeRaw(agentPath, content: content)
    }

    /// Write the given content to an agent-facing path. Uses
    /// `FileManager.createFile` via the resolved URL; the containment check
    /// has already rejected any path that would write outside the root.
    /// `options: .atomic` on the data-write ensures a crash mid-write
    /// doesn't leave a partially-written file behind.
    ///
    /// Note: we don't have to add `O_NOFOLLOW` here because
    /// `Data.write(to:options:)` writes to a tempfile and rename()s it
    /// into place — the destination path is traversed as a directory, not
    /// opened through a possibly-hostile symlink. The containment check
    /// already refused the destination if any of its directory components
    /// was a symlink out of the root.
    private func writeRaw(_ agentPath: String, content: String) throws {
        let url = try containedURL(forAgentPath: agentPath)
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // TOCTOU umask wrap (fix #136, drift from #91 pattern): `Data.write`'s
        // tempfile is born at the process umask (0022 → 0644) before the
        // rename. Agent-authored file content routinely contains URL-with-
        // token fragments, paraphrased credentials, and pasted PII lifted
        // from upstream tool outputs — the file must never be world-readable
        // for any window. Narrow umask for the write, restore on every exit
        // path, and belt-and-suspenders `setAttributes` for any pre-existing
        // file being overwritten.
        do {
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try Data(content.utf8).write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        treeCache.invalidateAll()
    }

    func appendFile(_ agentPath: String, content: String) async throws {
        if let tracker = branchTracker, tracker.isWorkspacePath(agentPath) {
            let existing = (try? await readFile(agentPath)) ?? ""
            try await writeFile(agentPath, content: existing + content)
            return
        }
        let url = try containedURL(forAgentPath: agentPath)
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) {
            // Open in append mode with O_NOFOLLOW so an attacker-planted
            // symlink at the target path can't redirect our writes. Matches
            // the read-path hardening above.
            let fd = open(url.path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                let err = errno
                if err == ELOOP {
                    throw FilesystemError.symlinkRefused(agentPath)
                }
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(err),
                    userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(err))]
                )
            }
            defer { close(fd) }
            let data = Data(content.utf8)
            try data.withUnsafeBytes { buf in
                var written = 0
                // BUG FIX: belt-and-braces against empty-Data `buf.baseAddress`
                // being nil. The loop guard already excludes the empty case
                // (`buf.count == 0` means we never enter), but if a future edit
                // ever loosens that guard, the force-unwrap would trap. Cache
                // the base once outside the loop and skip cleanly when empty.
                guard let base = buf.baseAddress else { return }
                while written < buf.count {
                    let n = write(fd, base.advanced(by: written), buf.count - written)
                    if n < 0 {
                        let err = errno
                        // MEDIUM fix (M3, 2026-05-18 core-services audit):
                        // surface partial-write info so the LLM and the
                        // user know the on-disk file is in a torn state
                        // (the previous N bytes already landed). Append
                        // semantics are non-atomic by design; the only
                        // recovery signal is making the error message
                        // explicit so a follow-up `files_read` is
                        // interpreted correctly.
                        let partial = written > 0 ? " — partial write of \(written) bytes already landed on disk before failure" : ""
                        throw NSError(
                            domain: NSPOSIXErrorDomain,
                            code: Int(err),
                            userInfo: [NSLocalizedDescriptionKey: "\(String(cString: strerror(err)))\(partial)"]
                        )
                    }
                    // BUG FIX: write(2) can defensively return 0 on some
                    // pathological filesystem conditions. Without this guard the
                    // loop would spin forever because `written` wouldn't progress.
                    // For regular files this is treated as a short-write error
                    // since `buf.count - written > 0` here.
                    if n == 0 {
                        let partial = written > 0 ? " — partial write of \(written) bytes already landed on disk before failure" : ""
                        throw NSError(
                            domain: NSPOSIXErrorDomain,
                            code: Int(EIO),
                            userInfo: [NSLocalizedDescriptionKey: "write(2) returned 0 with \(buf.count - written) bytes remaining — short write\(partial)"]
                        )
                    }
                    written += n
                }
            }
        } else {
            // TOCTOU umask wrap (fix #136 sibling): creation path on append
            // hits the same atomic-write defect as `writeRaw`. Narrow umask
            // for the create, restore on every exit path.
            do {
                let oldMask = umask(0o077)
                defer { umask(oldMask) }
                try Data(content.utf8).write(to: url, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        treeCache.invalidateAll()
    }

    // MARK: Delete / move / mkdir

    func deleteFile(_ agentPath: String) async throws {
        if let tracker = branchTracker, tracker.isWorkspacePath(agentPath) {
            let contentBefore = try? await readFileRaw(agentPath)
            tracker.branchForDelete(agentPath, contentBefore: contentBefore)
            return
        }
        let url = try containedURL(forAgentPath: agentPath)
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        treeCache.invalidateAll()
    }

    func moveFile(from src: String, to dst: String) async throws {
        if let tracker = branchTracker,
           tracker.isWorkspacePath(src) || tracker.isWorkspacePath(dst) {
            // BUG FIX (audit 15, MEDIUM): read/write raw bytes on the
            // branch-tracked path. The previous implementation round-tripped
            // through `readFile(...) -> String` + `writeFile(...,content:)`,
            // which decodes bytes as UTF-8 via `String(decoding:as:)` and
            // substitutes U+FFFD for every invalid byte. PNG/PDF/ZIP/SQLite/
            // tarball/.pyc contents (every non-text file the agent might
            // legitimately move under a branch-tracked folder) were silently
            // corrupted at move time — the file hash no longer matched and
            // the "moved" file was replacement-character soup.
            let srcURL = try containedURL(forAgentPath: src)
            let bytes = try readBytesNoFollow(srcURL, agentPath: src)
            // BUG FIX (HIGH): compute contentBefore for the destination so
            // branchForWrite correctly classifies the operation as .modified
            // (not .created) when dst already exists. Without this, accepting
            // a move-over-existing-file fails because the .created pre-check
            // refuses to overwrite.
            let dstContentBefore: String?
            if tracker.isWorkspacePath(dst) {
                let dstURL = try? containedURL(forAgentPath: dst)
                if let dstURL, let dstBytes = try? readBytesNoFollow(dstURL, agentPath: dst) {
                    dstContentBefore = String(decoding: dstBytes, as: UTF8.self)
                } else {
                    dstContentBefore = nil
                }
            } else {
                dstContentBefore = nil
            }
            let branchPath = await tracker.branchForWrite(dst, contentBefore: dstContentBefore)
            try writeDataRaw(branchPath, data: bytes)
            // Best-effort: mirror the String-path's content-after hint so
            // the branch UI shows a summary when the bytes happen to be text.
            if let str = String(data: bytes, encoding: .utf8) {
                tracker.updateContentAfter(dst, content: str)
            }
            if tracker.isWorkspacePath(src) {
                // Preserve the contentBefore hint best-effort (unchanged from
                // the previous implementation; binary bytes still won't
                // render in the branch review, but at least the move itself
                // is no longer lossy).
                tracker.branchForDelete(src, contentBefore: String(data: bytes, encoding: .utf8))
            }
            treeCache.invalidateAll()
            return
        }
        let srcURL = try containedURL(forAgentPath: src)
        let dstURL = try containedURL(forAgentPath: dst)
        // Symlink refusal on both ends: a symlinked src would move the link
        // itself (harmless) but a symlinked dst could point outside the
        // workspace. Belt-and-braces check both.
        try refuseIfSymlink(srcURL, agentPath: src)
        try refuseIfSymlink(dstURL, agentPath: dst)
        try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dstURL.path) { try fm.removeItem(at: dstURL) }
        try fm.moveItem(at: srcURL, to: dstURL)
        treeCache.invalidateAll()
    }

    /// Byte-accurate write for paths that should not round-trip through a
    /// Public binary-write entry point. Mirrors `writeFile(_:content:)` but
    /// accepts a raw `Data` payload so callers producing PDF / DOCX / XLSX /
    /// PPTX / image bytes can use the same containment + 0o600 + tree-cache
    /// invalidation path that the string write goes through.
    func writeFileData(_ agentPath: String, data: Data) async throws {
        try writeDataRaw(agentPath, data: data)
    }

    /// Swift `String`. Used by `moveFile` on the branch-tracked path so
    /// binary files (images, archives, databases) aren't mangled by UTF-8
    /// substitution. Containment is re-checked via `containedURL`.
    private func writeDataRaw(_ agentPath: String, data: Data) throws {
        let url = try containedURL(forAgentPath: agentPath)
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // TOCTOU umask wrap (fix #136 sibling): branch-tracked binary writes
        // (PNG/PDF/ZIP/SQLite/etc.) must be birthed 0600 for the same reason
        // as `writeRaw` — the bytes may include credentials embedded in
        // images (QR codes) or metadata, and the file must never be world-
        // readable even briefly.
        do {
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        treeCache.invalidateAll()
    }

    func createDirectory(_ agentPath: String) async throws {
        let url = try containedURL(forAgentPath: agentPath)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        treeCache.invalidateAll()
    }

    // MARK: List / exists / search / info

    func listDirectory(_ agentPath: String?) async throws -> [LinuxFileNode] {
        let path = agentPath ?? "/home"
        if let cached = treeCache.get(path) { return cached }
        let url = try containedURL(forAgentPath: path)
        // HIGH fix (deep-bug-hunt): deny listing the .biscuits directory
        // itself. containedURL allows it (tail count is 1, so neither the
        // Credentials deny nor the master.key deny fires), but listing
        // its contents reveals the names of sensitive metadata files
        // (master.key, api.json, migration_log.json). Virtual paths like
        // /Files, /Skills, /ChatHistory that resolve INTO .biscuits/ are
        // still allowed because their tail starts with "files"/"skills"/etc.
        let rootCanonical = AgentOSPaths.root.resolvingSymlinksInPath().standardizedFileURL
        let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL
        let rootDepth = rootCanonical.pathComponents.count
        let resolvedComps = resolvedURL.pathComponents
        if resolvedComps.count == rootDepth + 1 {
            let directChild = resolvedComps[rootDepth].precomposedStringWithCanonicalMapping
            if directChild.caseInsensitiveCompare(".biscuits") == .orderedSame {
                throw FilesystemError.credentialsLocked(path)
            }
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw LinuxBridgeError.fileNotFound(path)
        }
        let children = (try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [
            .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey
        ])).compactMap { childURL -> LinuxFileNode? in
            let rv = (try? childURL.resourceValues(forKeys: [
                .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey
            ]))
            // Skip symbolic links entirely when listing. The agent shouldn't
            // see them — they're a footgun (it'll try to read through them
            // and hit our `symlinkRefused` error, leading to confusing
            // "file not found" messages). Real directory entries only.
            if rv?.isSymbolicLink == true { return nil }
            // CRITICAL: hide the credentials vault and internal metadata from
            // every listing — even when the parent path is the workspace root.
            // `containedURL` correctly refuses `Credentials/foo` paths, but
            // when we list the root we get `Credentials/` itself as a child.
            // the project guardrails mandates the vault is "invisible at the share level
            // (physical exclusion)". Filtering here applies the same rule to
            // the GUI Files panel AND the agent's `files_list` tool.
            let name = childURL.lastPathComponent
            let nfc = name.precomposedStringWithCanonicalMapping
            if nfc.caseInsensitiveCompare("Credentials") == .orderedSame { return nil }
            if nfc.caseInsensitiveCompare(".biscuits") == .orderedSame { return nil }
            let isChildDir = rv?.isDirectory ?? false
            let size = rv?.fileSize.map { Int64($0) }
            let mtime = rv?.contentModificationDate
            return LinuxFileNode(
                path: AgentOSPaths.agentPath(forHostURL: childURL),
                name: name,
                isDirectory: isChildDir,
                children: nil,
                permissions: "rw-r--r--",
                owner: NSUserName(),
                fileSize: size,
                modifiedAt: mtime
            )
        }
        let sorted = children.sorted { a, b in
            a.isDirectory != b.isDirectory ? a.isDirectory :
                a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        treeCache.set(path, nodes: sorted)
        return sorted
    }

    func exists(_ agentPath: String) async -> Bool {
        guard let url = try? containedURL(forAgentPath: agentPath) else { return false }
        return fm.fileExists(atPath: url.path)
    }

    func search(query: String, agentPath: String?, nameOnly: Bool)
        async throws -> [(path: String, preview: String)] {
        let rootURL = try containedURL(forAgentPath: agentPath ?? "/")
        var results: [(path: String, preview: String)] = []
        guard let enumerator = fm.enumerator(at: rootURL, includingPropertiesForKeys: [
            .isDirectoryKey, .isSymbolicLinkKey
        ]) else {
            return []
        }
        // HIGH fix (H2, 2026-05-18 core-services audit): pre-filter the
        // enumerator on the SENSITIVE component names BEFORE running the
        // round-trip through `agentPath(forHostURL:)` → `containedURL`.
        // The round-trip was the single defense-in-depth check, but
        // `agentPath` historically could mis-classify a sibling-workspace
        // path (see CRITICAL fix C2 above) and a not-yet-deployed regression
        // would re-open that gap. Up-front skip on the raw URL pathComponents
        // makes the Credentials/.biscuits filter independent of the agent-
        // path classifier entirely, so any future error in that translation
        // can't leak `secret.enc` filename matches or AES-GCM ciphertext
        // bytes (the binary ciphertext can incidentally match search queries
        // when interpreted as UTF-8, signalling vault contents to the LLM).
        let rootCanonical = AgentOSPaths.root.resolvingSymlinksInPath().standardizedFileURL
        let rootDepth = rootCanonical.pathComponents.count
        // Whether the agent's search-root is itself a virtual path that
        // resolves into `.biscuits/` (e.g. `/Files`, `/Skills`,
        // `/ChatHistory`). If so, walking the enumerator into `.biscuits`
        // is BY DESIGN — the pre-filter must NOT skip those results, only
        // direct enumeration from outside the virtual tree.
        let searchRootComps = rootURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let searchRootInsideBiscuits: Bool = {
            guard searchRootComps.count > rootDepth else { return false }
            let firstAfterRoot = searchRootComps[rootDepth].precomposedStringWithCanonicalMapping
            return firstAfterRoot.caseInsensitiveCompare(".biscuits") == .orderedSame
        }()
        for case let url as URL in enumerator {
            guard results.count < 50 else { break }
            let rv = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if rv?.isDirectory == true { continue }
            // Skip symlinks — see listDirectory rationale.
            if rv?.isSymbolicLink == true { continue }
            // Up-front sensitive-path skip (H2). Use the canonicalised
            // pathComponents — same canonicalisation `containedURL` performs.
            // NFC-normalise tail components so an NFD-encoded "Credentials"
            // can't escape the filter the same way NFC bypasses defeated H1.
            let resolvedComps = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            if resolvedComps.count > rootDepth {
                let tail = resolvedComps.dropFirst(rootDepth)
                let first = (tail.first ?? "").precomposedStringWithCanonicalMapping
                if first.caseInsensitiveCompare("Credentials") == .orderedSame {
                    continue
                }
                // Skip `.biscuits/` UNLESS the agent intentionally requested
                // a virtual path that lives inside it (Files/Skills/ChatHistory).
                // Without the carve-out, a legitimate `files_search agentPath:"/Files"`
                // would silently return zero results.
                if !searchRootInsideBiscuits,
                   first.caseInsensitiveCompare(".biscuits") == .orderedSame {
                    continue
                }
            }
            if nameOnly {
                if url.lastPathComponent.localizedCaseInsensitiveContains(query) {
                    // Defense-in-depth: route through `containedURL` so the
                    // Credentials deny / .biscuits/master.key deny applies
                    // to name results too (the pre-filter above is the
                    // primary guard; this catches any future path where the
                    // pre-filter is bypassed).
                    guard (try? containedURL(
                        forAgentPath: AgentOSPaths.agentPath(forHostURL: url)
                    )) != nil else { continue }
                    results.append((AgentOSPaths.agentPath(forHostURL: url), url.lastPathComponent))
                }
            } else {
                // Re-resolve + re-verify containment so an enumerator that
                // descends into a folder whose symlink was created mid-scan
                // can't sneak in a result from outside the root.
                guard let safe = try? containedURL(
                    forAgentPath: AgentOSPaths.agentPath(forHostURL: url)
                ) else { continue }
                guard let data = try? readBytesNoFollow(
                    safe, agentPath: AgentOSPaths.agentPath(forHostURL: url)
                ) else { continue }
                guard let text = String(data: data, encoding: .utf8),
                      let range = text.range(of: query, options: .caseInsensitive) else {
                    continue
                }
                let line = text[text.lineRange(for: range)].trimmingCharacters(in: .whitespacesAndNewlines)
                results.append((AgentOSPaths.agentPath(forHostURL: url), String(line.prefix(200))))
            }
        }
        return results
    }

    func fileInfo(_ agentPath: String) async throws -> LinuxFileInfo {
        let url = try containedURL(forAgentPath: agentPath)
        // `attributesOfItem` follows symlinks; refuse to stat through a
        // link so an agent can't probe host files outside the workspace.
        try refuseIfSymlink(url, agentPath: agentPath)
        let attrs = try fm.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? Int64) ?? 0
        let mtime = attrs[.modificationDate] as? Date
        let owner = (attrs[.ownerAccountName] as? String) ?? NSUserName()
        let group = (attrs[.groupOwnerAccountName] as? String) ?? ""
        let perms = (attrs[.posixPermissions] as? NSNumber).map {
            String(format: "%o", $0.uint16Value & 0o777)
        } ?? "644"
        let typeRaw = attrs[.type] as? FileAttributeType
        let isDir = typeRaw == .typeDirectory
        let isLink = typeRaw == .typeSymbolicLink
        return LinuxFileInfo(
            path: agentPath, size: size, permissions: perms,
            owner: owner, group: group, modifiedAt: mtime,
            isSymlink: isLink, isDirectory: isDir
        )
    }

    // MARK: Bulk

    func uploadFile(from localURL: URL, toAgentPath agentPath: String) async throws {
        let dst = try containedURL(forAgentPath: agentPath)
        // Refuse to overwrite or copy-into a symlinked destination — it
        // could point outside the workspace root.
        try refuseIfSymlink(dst, agentPath: agentPath)
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
        try fm.copyItem(at: localURL, to: dst)
        treeCache.invalidateAll()
    }

    func downloadFile(fromAgentPath agentPath: String) async throws -> URL {
        let src = try containedURL(forAgentPath: agentPath)
        // `FileManager.copyItem` follows symlinks on the source. If the
        // agent has planted a symlink into `~/.ssh/id_rsa` the previous
        // copy would exfiltrate the private key to the downloads folder.
        // Refuse any symlinked source.
        try refuseIfSymlink(src, agentPath: agentPath)
        let name = ".download_\(UUID().uuidString)_\(src.lastPathComponent)"
        let dst = AgentOSPaths.downloads.appendingPathComponent(name)
        try fm.createDirectory(at: AgentOSPaths.downloads, withIntermediateDirectories: true)
        try fm.copyItem(at: src, to: dst)
        return dst
    }

    func cleanupDownload(_ url: URL) {
        try? fm.removeItem(at: url)
    }

    func totalSize() -> String {
        guard let attrs = try? fm.attributesOfFileSystem(forPath: AgentOSPaths.root.path),
              let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value,
              let total = (attrs[.systemSize] as? NSNumber)?.int64Value else {
            return "N/A"
        }
        let used = total - free
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        return "\(fmt.string(fromByteCount: used))/\(fmt.string(fromByteCount: total))"
    }
}
