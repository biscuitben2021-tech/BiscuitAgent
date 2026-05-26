import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Branch Tracker

/// Central registry for the workspace branching system. Tracks which files
/// the agent has modified and maps original paths to branch copies.
///
/// The agent reads from user-mounted workspace folders at `/mnt/workspace/`.
/// When it writes, `LinuxBridge` intercepts the call and routes through this
/// tracker, which creates a copy under `/root/.branches/<sessionID>/` instead
/// of touching the original. The user reviews diffs and accepts or rejects
/// per-file — only accepted files are written back to the Mac folder.
///
/// `LinuxBridge` checks `branchTracker` before every filesystem operation
/// so writes can be redirected without touching the underlying tools.
@MainActor
final class BranchTracker: ObservableObject {

    // MARK: - Published State

    /// The currently active branch session, or nil when no branching is in progress.
    @Published private(set) var activeSession: BranchSession?

    /// Files modified in the active session. Keyed by `originalPath` for O(1) lookup.
    @Published private(set) var branchedFiles: [String: BranchFile] = [:]

    /// Past sessions for history / review.
    @Published private(set) var sessions: [BranchSession] = []

    // MARK: - Dependencies

    private weak var bridge: LinuxBridge?
    private weak var folderManager: WorkspaceFolderManager?

    /// The workspace root prefix. All paths under this are subject to branching.
    static let workspacePrefix = "/mnt/workspace/"

    /// The branch storage root inside the VM.
    static let branchRoot = "/root/.branches/"

    init(bridge: LinuxBridge) {
        self.bridge = bridge
    }

    /// Inject the folder manager after init (when it's built after the tracker).
    func attach(folderManager: WorkspaceFolderManager) {
        self.folderManager = folderManager
    }

    /// POSIX shell-quote: wrap in single quotes, escape embedded single quotes
    /// as `'\''`. Required because branch paths derive from LLM-driven file
    /// ops and a filename containing `'` would otherwise break the shell
    /// quoting in `bridge.exec("mkdir -p '...'")` and execute side commands.
    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Compare current host bytes against the branch entry's `contentBefore`
    /// for the divergence-detection pre-checks on accept (CRITICAL #4, HIGH-B).
    /// `branchBefore` is `nil` for `.created` entries (no prior content was
    /// observed) and otherwise the UTF-8 text the agent saw when it branched
    /// the operation. Returns true when the host's current state still
    /// matches what was reviewed.
    ///
    /// `nil` branch-before with non-empty host bytes is a mismatch (the agent
    /// thought the file didn't exist but it does). `nil` branch-before with
    /// empty/missing host is a match.
    private static func hostBytesMatchBranchBefore(hostBytes: Data, branchBefore: String?) -> Bool {
        if let branchBefore {
            // The agent recorded UTF-8 text (possibly U+FFFD-substituted for
            // binary content). Compare against the host bytes' UTF-8 decode.
            // BUG FIX (HIGH): for binary files, the stored branchBefore was
            // decoded via String(decoding:as:UTF8.self) which substitutes
            // U+FFFD for invalid bytes. Apply the same decode to hostBytes
            // so the comparison is symmetric. This allows binary file deletes
            // to be accepted when the file hasn't changed since branch time.
            let hostString = String(decoding: hostBytes, as: UTF8.self)
            return hostString == branchBefore
        }
        // No content-before recorded: only a match when the host is empty.
        return hostBytes.isEmpty
    }

    // MARK: - Path Classification

    /// Returns true if the path falls under any mounted workspace folder.
    func isWorkspacePath(_ path: String) -> Bool {
        path.hasPrefix(Self.workspacePrefix)
    }

    /// BUG FIX (audit 2026-04-22 PM, HIGH): Reject any workspace-prefixed
    /// path containing a `..` segment BEFORE it enters the branch tracker's
    /// state. Defense-in-depth alongside `withResolvedHostLocation`'s post-
    /// resolution containment check — a rejected branch entry never gets the
    /// chance to reach the accept path even if a future refactor bypasses
    /// resolution.
    /// Returns true if the path is syntactically safe for branching.
    ///
    /// BUG FIX (2026-05-18 audit, HIGH-D): use
    /// `omittingEmptySubsequences: false` so this gate's checks line up
    /// with `withResolvedHostLocation`'s post-resolution checks. Prior to
    /// this, `isSafeWorkspacePath` collapsed `MyProject//file` (with
    /// double-slash) to `["MyProject", "file"]` and accepted the entry,
    /// while `withResolvedHostLocation` (which uses
    /// `omittingEmptySubsequences: false`) saw the empty component and
    /// rejected the path on accept — the branch entry was created but
    /// could never be merged, leaving the agent and tracker out of sync.
    static func isSafeWorkspacePath(_ path: String) -> Bool {
        guard path.hasPrefix(workspacePrefix) else { return false }
        let relative = String(path.dropFirst(workspacePrefix.count))
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.contains("..") { return false }
        if parts.contains(".") { return false }
        if parts.contains("") { return false }
        if parts.isEmpty { return false }
        return true
    }

    /// Returns the branch copy path for a file, or nil if the file hasn't been branched.
    func branchPathFor(_ path: String) -> String? {
        branchedFiles[path]?.branchPath
    }

    /// Returns true if the file has been marked as deleted in the current branch.
    func isBranchDeleted(_ path: String) -> Bool {
        branchedFiles[path]?.operation == .deleted
    }

    // MARK: - Session Lifecycle

    /// Start a new branch session. Called automatically when the first workspace
    /// write occurs, or explicitly by the agent.
    @discardableResult
    func startSession(conversationID: UUID? = nil, description: String? = nil) -> BranchSession {
        if let existing = activeSession { return existing }
        let session = BranchSession(conversationID: conversationID, description: description)
        activeSession = session
        sessions.append(session)
        BiscuitsLog.vm.info("Branch session started: \(session.id)")
        return session
    }

    /// Ensure a session exists, creating one if needed.
    private func ensureSession(conversationID: UUID? = nil) -> BranchSession {
        if let existing = activeSession { return existing }
        return startSession(conversationID: conversationID)
    }

    // MARK: - Branch Operations (called by LinuxBridge)

    /// Create or update a branch copy for a write operation. Returns the branch
    /// path that `LinuxBridge` should write to instead of the original.
    func branchForWrite(_ originalPath: String, contentBefore: String?, conversationID: UUID? = nil) async -> String {
        // BUG FIX (audit 2026-04-22 PM, HIGH): reject `..` traversal at the
        // entry point. The bridge should never pass an unsafe path, but this
        // is defense-in-depth — if it does, we route to a safe no-op branch
        // path under the session root instead of recording the traversal.
        if !Self.isSafeWorkspacePath(originalPath) {
            BiscuitsLog.vm.error("BranchTracker.branchForWrite refused unsafe path: \(originalPath, privacy: .public)")
            // Return a path that's still session-scoped so callers don't crash,
            // but will never resolve to a host URL on accept.
            let session = ensureSession(conversationID: conversationID)
            return Self.branchRoot + session.id.uuidString + "/_refused_"
        }
        let session = ensureSession(conversationID: conversationID)
        let branchPath = makeBranchPath(for: originalPath, sessionID: session.id)

        // Create the branch directory structure in the VM
        let branchDir = (branchPath as NSString).deletingLastPathComponent
        _ = await bridge?.exec("mkdir -p \(Self.shellQuote(branchDir))", timeout: 5)

        // BUG FIX: previously re-built the BranchFile via `BranchFile.init`
        // on every write, which reset `timestamp` to now and discarded any
        // `contentAfter` from a prior write in the same session. Audit trail
        // is load-bearing for the user-facing review UI, so preserve the
        // original record (sessionID/branchPath/operation/contentBefore/timestamp)
        // and only mutate when this is a genuinely new entry.
        // Also removes the previous `branchedFiles[originalPath]!.operation`
        // force-unwrap on the new-entry branch.
        if branchedFiles[originalPath] == nil {
            let operation: BranchFile.Operation = contentBefore == nil ? .created : .modified
            let file = BranchFile(
                sessionID: session.id,
                originalPath: originalPath,
                branchPath: branchPath,
                operation: operation,
                contentBefore: contentBefore
            )
            branchedFiles[originalPath] = file
        }
        // For an existing entry we keep the prior record intact — re-running
        // a write must not clobber the original contentBefore / operation /
        // timestamp. The caller updates contentAfter via updateContentAfter().

        BiscuitsLog.vm.info("Branch write: \(originalPath) → \(branchPath)")
        return branchPath
    }

    /// Record that a file should be deleted when the branch is merged.
    /// Does NOT delete the original — just records the intent.
    func branchForDelete(_ originalPath: String, contentBefore: String?, conversationID: UUID? = nil) {
        // BUG FIX (audit 2026-04-22 PM, HIGH): reject `..` traversal at the
        // entry point. This was the most dangerous vector — on user accept
        // it would `removeItem(at:)` on a traversal-resolved host URL,
        // deleting an arbitrary user file outside the workspace folder.
        guard Self.isSafeWorkspacePath(originalPath) else {
            BiscuitsLog.vm.error("BranchTracker.branchForDelete refused unsafe path: \(originalPath, privacy: .public)")
            return
        }
        let session = ensureSession(conversationID: conversationID)
        let branchPath = makeBranchPath(for: originalPath, sessionID: session.id)

        let file = BranchFile(
            sessionID: session.id,
            originalPath: originalPath,
            branchPath: branchPath,
            operation: .deleted,
            contentBefore: contentBefore
        )
        branchedFiles[originalPath] = file
        BiscuitsLog.vm.info("Branch delete (recorded): \(originalPath)")
    }

    /// Update the content-after for a branch file. Called after a successful write.
    func updateContentAfter(_ originalPath: String, content: String) {
        guard var file = branchedFiles[originalPath] else { return }
        file.contentAfter = content
        branchedFiles[originalPath] = file
    }

    // MARK: - Accept / Reject

    /// Count of pending files in the active session.
    var pendingCount: Int {
        branchedFiles.values.filter { $0.status == .pending }.count
    }

    /// Accept a single file — write the branch content back to the user's Mac folder.
    ///
    /// BUG FIX (2026-05-18 audit, CRITICAL #4 + HIGH-B): pre-check the host
    /// destination before committing the branch.
    ///   * `.created`: refuse if the destination already exists. The agent
    ///     told us this was a NEW file; if the user manually created a file
    ///     at the same path between branch time and accept time, silently
    ///     overwriting it would destroy unreviewed work.
    ///   * `.modified`: compare the current host bytes against
    ///     `file.contentBefore`. If they diverge, the user (or another
    ///     process) modified the file since the agent branched it; surface
    ///     a 3-way merge prompt rather than overwriting unreviewed bytes.
    ///   * `.moved`: refuse if the move destination already exists with
    ///     content that wasn't part of the branch.
    ///   * `.deleted`: compare the current host bytes against
    ///     `file.contentBefore`. If they diverge, the user has edited the
    ///     file since the diff was reviewed; refuse the delete so the new
    ///     bytes aren't silently destroyed.
    /// All four pre-checks honour the branching system's core promise:
    /// "originals stay untouched until you accept; on accept, you get
    /// exactly what you reviewed."
    func acceptFile(_ id: UUID) async throws {
        guard let (path, file) = branchedFiles.first(where: { $0.value.id == id }) else {
            throw BranchError.fileNotFound
        }
        guard file.status == .pending else { return }

        switch file.operation {
        case .created:
            // Read the branch copy from the VM — byte-accurate so binary
            // files (PNG/PDF/ZIP/SQLite) don't get U+FFFD-corrupted on the
            // round-trip. (R2 fix.)
            guard let bytes = try? await bridge?.readFileBytes(file.branchPath) else {
                throw BranchError.readFailed(file.branchPath)
            }
            // CRITICAL #4: refuse to overwrite an existing host file on a
            // `.created` accept. The agent claimed this was new; if the
            // user manually created a file at the same path while the
            // agent was working, accepting would destroy the user's bytes.
            if let existing = try readHostBytesIfPresent(originalPath: file.originalPath),
               !existing.isEmpty {
                throw BranchError.hostFileExistsForCreate(file.originalPath)
            }
            try writeToHostFile(originalPath: file.originalPath, data: bytes)

        case .modified:
            guard let bytes = try? await bridge?.readFileBytes(file.branchPath) else {
                throw BranchError.readFailed(file.branchPath)
            }
            // CRITICAL #4: compare current host bytes against the bytes the
            // agent saw when it branched the modify. If the host diverged
            // (user edited the file, another tool wrote to it, etc.), the
            // diff the user reviewed is no longer accurate — surface for
            // a manual 3-way merge instead of overwriting unseen edits.
            if let currentHost = try readHostBytesIfPresent(originalPath: file.originalPath),
               !Self.hostBytesMatchBranchBefore(hostBytes: currentHost, branchBefore: file.contentBefore) {
                throw BranchError.hostFileChangedSinceBranch(file.originalPath)
            }
            try writeToHostFile(originalPath: file.originalPath, data: bytes)

        case .deleted:
            // HIGH-B: compare the current host bytes against contentBefore.
            // If the user edited the file in their editor between branch time
            // and accept time, those edits will die silently with the delete.
            // Refuse and require the user to re-review.
            if let currentHost = try readHostBytesIfPresent(originalPath: file.originalPath),
               !Self.hostBytesMatchBranchBefore(hostBytes: currentHost, branchBefore: file.contentBefore) {
                throw BranchError.hostFileChangedSinceBranch(file.originalPath)
            }
            // Delete the original file on the Mac
            try deleteHostFile(originalPath: file.originalPath)

        case .moved:
            // BUG FIX: previously the read used `try?` and the delete used
            // `try?`, so a read failure silently flipped status to .accepted
            // (data loss — branch copy deleted, nothing written to host),
            // and a delete failure left the file duplicated on disk with no
            // signal to the user. Also previously `movedToPath == nil`
            // collapsed to re-writing the original path with no delete,
            // turning a "moved" record into a misleading no-op.
            guard let destination = file.movedToPath else {
                throw BranchError.readFailed("move with no destination: \(file.originalPath)")
            }
            guard let bytes = try? await bridge?.readFileBytes(file.branchPath) else {
                throw BranchError.readFailed(file.branchPath)
            }
            // CRITICAL #4: refuse to overwrite the move destination if it
            // already has bytes that weren't part of the branch — i.e. the
            // destination existed on the host AT MOVE-ACCEPT TIME and the
            // bytes don't match the agent's branched content. Without this
            // check, a `.moved` accept could silently destroy a host file
            // at the destination path.
            if let existingDest = try readHostBytesIfPresent(originalPath: destination),
               !existingDest.isEmpty, existingDest != bytes {
                throw BranchError.moveDestinationOccupied(destination)
            }
            // Also re-check the SOURCE path hasn't diverged — same
            // contentBefore semantics as `.modified`. If a user edited the
            // source file between branch and accept, those edits would be
            // lost on the subsequent delete.
            if let currentSource = try readHostBytesIfPresent(originalPath: file.originalPath),
               !Self.hostBytesMatchBranchBefore(hostBytes: currentSource, branchBefore: file.contentBefore) {
                throw BranchError.hostFileChangedSinceBranch(file.originalPath)
            }
            try writeToHostFile(originalPath: destination, data: bytes)
            // Only delete the source after the destination write succeeded.
            // If delete fails, surface it — the user will see a duplicated
            // file and can resolve manually rather than silently losing the
            // signal.
            try deleteHostFile(originalPath: file.originalPath)
        }

        // Update status
        var updated = file
        updated.status = .accepted
        branchedFiles[path] = updated

        // Clean up branch copy
        _ = await bridge?.exec("rm -f \(Self.shellQuote(file.branchPath))", timeout: 5)

        BiscuitsLog.vm.info("Branch accepted: \(file.originalPath)")
    }

    /// Reject a single file — discard the branch copy, keep the original.
    func rejectFile(_ id: UUID) async {
        guard let (path, file) = branchedFiles.first(where: { $0.value.id == id }) else { return }
        guard file.status == .pending else { return }

        var updated = file
        updated.status = .rejected
        branchedFiles[path] = updated

        // Clean up branch copy
        _ = await bridge?.exec("rm -f \(Self.shellQuote(file.branchPath))", timeout: 5)
        BiscuitsLog.vm.info("Branch rejected: \(file.originalPath)")
    }

    /// Accept all pending files.
    func acceptAll() async throws {
        let pending = branchedFiles.values.filter { $0.status == .pending }
        // BUG FIX: previously a single `acceptFile` failure threw out of the
        // loop and `finalizeSession` was never called, leaving the session
        // active with a mix of .accepted and .pending files — confusing for
        // the user and impossible to retry cleanly. Collect failures and
        // finalize the session based on what actually landed:
        //   - all accepted → .merged
        //   - none accepted → leave session active for retry
        //   - partial      → leave session active for retry, throw first error
        var firstError: Error?
        for file in pending {
            do {
                try await acceptFile(file.id)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        let stillPending = branchedFiles.values.contains { $0.status == .pending }
        if !stillPending {
            finalizeSession(as: .merged)
        }
        if let firstError {
            throw firstError
        }
    }

    /// Reject all pending files.
    func rejectAll() async {
        let pending = branchedFiles.values.filter { $0.status == .pending }
        for file in pending {
            await rejectFile(file.id)
        }
        finalizeSession(as: .discarded)
    }

    /// Discard the entire active session and clean up.
    func discardSession() async {
        guard let session = activeSession else { return }
        // Clean up the entire branch directory (session UUID is safe, but
        // quote defensively for consistency).
        let branchDir = Self.branchRoot + session.id.uuidString
        _ = await bridge?.exec("rm -rf \(Self.shellQuote(branchDir))", timeout: 10)
        finalizeSession(as: .discarded)
    }

    private func finalizeSession(as status: BranchSession.Status) {
        guard var session = activeSession else { return }
        session.status = status
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx] = session
        }
        activeSession = nil
        branchedFiles.removeAll()
        BiscuitsLog.vm.info("Branch session finalized: \(session.id) → \(status.rawValue)")
    }

    // MARK: - Path Helpers

    /// Build the branch copy path from an original workspace path.
    /// "/mnt/workspace/MyProject/src/main.swift" with session abc →
    /// "/root/.branches/abc/MyProject/src/main.swift"
    private func makeBranchPath(for originalPath: String, sessionID: UUID) -> String {
        let relative = String(originalPath.dropFirst(Self.workspacePrefix.count))
        return Self.branchRoot + sessionID.uuidString + "/" + relative
    }

    // MARK: - Host File Operations

    /// Write raw bytes back to the user's Mac folder by resolving the workspace
    /// folder bookmark and using FileManager on the host side. Byte-accurate:
    /// preserves binary file contents end-to-end (PNG/PDF/ZIP/SQLite). (R2.)
    ///
    /// BUG FIX (2026-05-18 audit, CRITICAL #2): bracket the actual write with
    /// `startAccessingSecurityScopedResource()` / `stopAccessing…` rather than
    /// letting `resolveHostLocation`'s defer fire before the write runs. Once
    /// the entitlement flips to sandboxed (the open-source release plan), the
    /// scope must be held for the duration of the actual I/O — releasing it
    /// at function return means `WorkspaceSafeWriter.write` would run against
    /// a revoked URL and fail with EPERM. Today the app is unsandboxed so
    /// this is dormant, but the moment the entitlement flips every accept of
    /// a branched file would silently fail.
    private func writeToHostFile(originalPath: String, data: Data) throws {
        try withResolvedHostLocation(for: originalPath) { location in
            // BUG FIX (HIGH): preserve existing file permissions. The old
            // hardcoded 0o666 (after umask → 0o644) would silently widen a
            // file the user had chmodded to 0o600. lstat the existing file
            // first; if present, reuse its mode bits.
            let existingPerms: UInt16
            if let attrs = try? FileManager.default.attributesOfItem(atPath: location.url.path),
               let posix = attrs[.posixPermissions] as? NSNumber {
                existingPerms = posix.uint16Value
            } else {
                existingPerms = 0o644 // sensible default for new files
            }
            try WorkspaceSafeWriter.write(
                data,
                to: location.url,
                workspaceRoot: location.root,
                permissions: existingPerms
            )
        }
    }

    /// Delete a file on the user's Mac folder.
    ///
    /// BUG FIX (2026-05-18 audit, CRITICAL #2): same bracketing as
    /// `writeToHostFile` — hold the security-scoped handle across the
    /// `removeItem` call so the deletion actually runs while the scope
    /// is active, not after the helper's defer has released it.
    private func deleteHostFile(originalPath: String) throws {
        try withResolvedHostLocation(for: originalPath) { location in
            guard FileManager.default.fileExists(atPath: location.url.path) else { return }
            try FileManager.default.removeItem(at: location.url)
        }
    }

    /// Read the current host bytes (with O_NOFOLLOW) for an `.originalPath`,
    /// brokering the security-scoped resource lifetime. Returns `nil` when
    /// the host file is missing — callers use that signal to distinguish
    /// "agent claimed a create but the destination already has bytes" from
    /// "agent claimed a modify but the destination was wiped." Refuses to
    /// follow symlinks (`O_NOFOLLOW` on `open(2)`) so an attacker that
    /// plants a symlink under the mounted host root cannot trick us into
    /// reading bytes from outside the workspace folder.
    private func readHostBytesIfPresent(originalPath: String) throws -> Data? {
        var result: Data? = nil
        try withResolvedHostLocation(for: originalPath) { location in
            #if canImport(Darwin)
            let fd = Darwin.open(location.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 {
                let err = errno
                if err == ENOENT { return }
                if err == ELOOP {
                    throw BranchError.readFailed("symlink refused: \(originalPath)")
                }
                throw BranchError.readFailed("open errno=\(err): \(originalPath)")
            }
            defer { _ = Darwin.close(fd) }
            var buffer = Data()
            let chunkSize = 65_536
            var chunk = [UInt8](repeating: 0, count: chunkSize)
            while true {
                let n = chunk.withUnsafeMutableBufferPointer { ptr in
                    Darwin.read(fd, ptr.baseAddress, chunkSize)
                }
                if n < 0 {
                    throw BranchError.readFailed("read errno=\(errno): \(originalPath)")
                }
                if n == 0 { break }
                buffer.append(chunk, count: n)
            }
            result = buffer
            #else
            if FileManager.default.fileExists(atPath: location.url.path) {
                result = try? Data(contentsOf: location.url)
            }
            #endif
        }
        return result
    }

    /// Run `body` with the security-scoped handle for the bookmark held open
    /// across the call. Throws `bookmarkResolutionFailed` when the path can't
    /// be mapped to a host URL. The bookmark's scope is stopped (exactly once)
    /// when `body` returns or throws — same semantics as a `defer` block on
    /// the I/O, but bracketed AROUND the I/O rather than around resolution.
    private func withResolvedHostLocation<T>(
        for vmPath: String,
        _ body: (_ location: (url: URL, root: URL)) throws -> T
    ) throws -> T {
        guard let fm = folderManager else { throw BranchError.bookmarkResolutionFailed }
        guard vmPath.hasPrefix(Self.workspacePrefix) else { throw BranchError.bookmarkResolutionFailed }
        let relativeToWorkspace = String(vmPath.dropFirst(Self.workspacePrefix.count))

        let components = relativeToWorkspace.split(
            separator: "/",
            omittingEmptySubsequences: false
        ).map(String.init)
        if components.contains("..") { throw BranchError.bookmarkResolutionFailed }
        if components.contains(".") { throw BranchError.bookmarkResolutionFailed }
        if components.contains("") { throw BranchError.bookmarkResolutionFailed }
        if components.isEmpty { throw BranchError.bookmarkResolutionFailed }

        for folder in fm.folders {
            // BUG FIX (HIGH): match against folder.mountPoint (the sanitized
            // VM-side path segment) instead of folder.displayName. When the
            // display name contains characters stripped by sanitizeForMountSegment
            // (e.g. trailing dots, slashes), the agent's paths use the sanitized
            // segment but the comparison here used the raw displayName — every
            // hasPrefix check failed and acceptFile threw bookmarkResolutionFailed.
            let mountSegment = folder.mountPoint
                .replacingOccurrences(of: Self.workspacePrefix, with: "")
            let folderName = mountSegment.isEmpty ? folder.displayName : mountSegment
            guard relativeToWorkspace.hasPrefix(folderName + "/") || relativeToWorkspace == folderName else {
                continue
            }
            // Refuse to resolve the bare folder root for the same reason
            // `resolveHostURL` does — `removeItem(at: hostRoot)` would wipe
            // the user's entire mounted folder on a `files_delete` of the
            // folder name itself.
            if relativeToWorkspace == folderName {
                BiscuitsLog.vm.error("BranchTracker.withResolvedHostLocation: refused to resolve folder root for \(vmPath, privacy: .public)")
                throw BranchError.bookmarkResolutionFailed
            }
            guard let hostRoot = fm.resolveBookmark(folder) else { continue }
            // Hold the security-scoped resource across `body`. Releasing it
            // ONLY at the end via a single `defer` guarantees the bookmark
            // is active while the caller's I/O runs.
            defer { hostRoot.stopAccessingSecurityScopedResource() }

            let relativeToFolder = String(relativeToWorkspace.dropFirst(folderName.count + 1))
            let hostURL = hostRoot.appendingPathComponent(relativeToFolder)
            let resolvedHostURL = hostURL.resolvingSymlinksInPath().standardizedFileURL
            let resolvedRoot = hostRoot.resolvingSymlinksInPath().standardizedFileURL
            let hostComps = resolvedHostURL.pathComponents
            let rootComps = resolvedRoot.pathComponents
            guard hostComps.starts(with: rootComps) else {
                BiscuitsLog.vm.error("BranchTracker.withResolvedHostLocation: containment violation for \(vmPath, privacy: .public)")
                throw BranchError.bookmarkResolutionFailed
            }
            if hostComps == rootComps {
                BiscuitsLog.vm.error("BranchTracker.withResolvedHostLocation: refused root-equal resolution for \(vmPath, privacy: .public)")
                throw BranchError.bookmarkResolutionFailed
            }
            return try body((resolvedHostURL, resolvedRoot))
        }
        throw BranchError.bookmarkResolutionFailed
    }

    // Map a VM workspace path back to a host Mac URL is performed inline
    // by `withResolvedHostLocation(for:)` so the security-scoped resource
    // brackets the actual I/O (CRITICAL #2). The prior `resolveHostURL` /
    // `resolveHostLocation` helpers stopped the scope before returning the
    // URL, which would silently fail under sandboxing — they were removed
    // in the 2026-05-18 audit fix.
}

// MARK: - Errors

enum BranchError: LocalizedError {
    case fileNotFound
    case readFailed(String)
    case bookmarkResolutionFailed
    case noActiveSession
    /// The host file at `originalPath` already exists with content the agent
    /// did NOT see when it branched a `.created` entry. Accepting would
    /// overwrite bytes the user hasn't reviewed — surface to the user as
    /// "host file appeared since branch start; resolve manually."
    case hostFileExistsForCreate(String)
    /// The host file at `originalPath` no longer matches `contentBefore` —
    /// i.e. the user (or another process) modified the file between branch
    /// time and accept time. Surface as a 3-way merge prompt so the user
    /// can decide which side wins.
    case hostFileChangedSinceBranch(String)
    /// The agent recorded a `.moved` operation but the host destination is
    /// already occupied with content that wasn't in the branch — accepting
    /// would silently overwrite the existing destination.
    case moveDestinationOccupied(String)

    var errorDescription: String? {
        switch self {
        case .fileNotFound: return "Branch file not found"
        case .readFailed(let p): return "Failed to read branch file: \(p)"
        case .bookmarkResolutionFailed: return "Could not resolve workspace folder bookmark"
        case .noActiveSession: return "No active branch session"
        case .hostFileExistsForCreate(let p):
            return "Host file appeared since branch start at \(p); review manually before merging."
        case .hostFileChangedSinceBranch(let p):
            return "Host file at \(p) changed since the agent branched it; re-review before merging."
        case .moveDestinationOccupied(let p):
            return "Move destination \(p) is already occupied on the host; resolve manually."
        }
    }
}
