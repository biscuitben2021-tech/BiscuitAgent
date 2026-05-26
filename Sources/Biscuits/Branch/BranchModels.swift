import Foundation

// MARK: - Workspace Folder Bookmark

/// A user-selected Mac folder that is mounted into the agent's VM workspace.
/// The bookmark data provides persistent, security-scoped access across app
/// launches so the user only needs to pick the folder once.
struct WorkspaceFolderBookmark: Identifiable, Codable, Equatable {
    let id: UUID
    /// User-facing label, e.g. "MyProject". Defaults to the folder name.
    var displayName: String
    /// Security-scoped bookmark data for persistent folder access.
    var bookmarkData: Data
    /// VM path where this folder is mounted, e.g. "/mnt/workspace/MyProject".
    var mountPoint: String
    /// When the user added this folder.
    let addedAt: Date

    init(
        id: UUID = UUID(),
        displayName: String,
        bookmarkData: Data,
        mountPoint: String? = nil,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.displayName = displayName
        self.bookmarkData = bookmarkData
        // BUG FIX: sanitize displayName before interpolating into a VM path.
        // A folder name containing `/`, `..`, or NUL would otherwise produce
        // a mountPoint that escapes the `/mnt/workspace/` prefix and is
        // accepted by `BranchTracker.isSafeWorkspacePath` (which only sees
        // the resulting mountPoint, not the original name). Replace
        // path-significant characters with `_` so the mountPoint is always
        // a single component under the workspace prefix.
        if let explicit = mountPoint {
            self.mountPoint = explicit
        } else {
            let sanitized = Self.sanitizeForMountSegment(displayName)
            self.mountPoint = "/mnt/workspace/\(sanitized)"
        }
        self.addedAt = addedAt
    }

    /// Strip path-significant characters from a folder display name so it
    /// can safely become a single VM-path segment. `/`, `\`, NUL, and `..`
    /// are the load-bearing ones; we also collapse leading/trailing dots
    /// to avoid accidental traversal segments.
    ///
    /// BUG FIX (2026-05-18 audit, LOW-D): also strip trailing dots and
    /// trailing whitespace. `foo.` collapses to `foo` on case-insensitive
    /// filesystems (collision with a sibling `foo`) and is otherwise an
    /// unusual mount segment. Same logic for trailing spaces — Windows
    /// filesystems silently trim them, and visually-distinct mount
    /// segments are friendlier in the UI.
    private static func sanitizeForMountSegment(_ raw: String) -> String {
        var s = raw
        for bad in ["/", "\\", "\0"] {
            s = s.replacingOccurrences(of: bad, with: "_")
        }
        // Collapse any sequence of dots to a single underscore — `..` and
        // longer runs are never legitimate as a segment.
        while s.contains("..") {
            s = s.replacingOccurrences(of: "..", with: "_")
        }
        // Strip leading dots so the mount segment is never hidden /
        // misinterpreted as a relative-path indicator.
        while s.hasPrefix(".") { s.removeFirst() }
        // Strip trailing dots and trailing whitespace (2026-05-18 audit).
        while let last = s.last, last == "." || last.isWhitespace {
            s.removeLast()
        }
        if s.isEmpty { s = "folder" }
        return s
    }
}

// MARK: - Branch Session

/// One unit of branched work. Created when the agent starts modifying
/// workspace files, closed when the user accepts/rejects all changes.
struct BranchSession: Identifiable, Codable, Equatable {
    let id: UUID
    let createdAt: Date
    var status: Status
    /// The conversation that triggered this branch session.
    var conversationID: UUID?
    /// Optional description of what this branch session is about.
    var description: String?

    enum Status: String, Codable, Equatable {
        case active
        case merged
        case discarded
    }

    init(
        id: UUID = UUID(),
        conversationID: UUID? = nil,
        description: String? = nil
    ) {
        self.id = id
        self.createdAt = Date()
        self.status = .active
        self.conversationID = conversationID
        self.description = description
    }
}

// MARK: - Branch File

/// Tracks a single file that the agent modified in a branch session.
/// The original file on the user's Mac stays untouched until the user
/// explicitly accepts the change.
struct BranchFile: Identifiable, Codable, Equatable {
    let id: UUID
    let sessionID: UUID
    /// Path to the original file in the VM workspace mount.
    /// e.g. "/mnt/workspace/MyProject/src/main.swift"
    let originalPath: String
    /// Path to the agent's branch copy in the VM.
    /// e.g. "/root/.branches/<sessionID>/MyProject/src/main.swift"
    let branchPath: String
    /// What the agent did to this file.
    var operation: Operation
    /// Original content at the time of branching (nil for creates).
    var contentBefore: String?
    /// Branch copy content (nil for deletes).
    var contentAfter: String?
    /// User's decision on this file.
    var status: ReviewStatus
    let timestamp: Date
    /// Destination path for move operations.
    var movedToPath: String?

    enum Operation: String, Codable, Equatable {
        case created
        case modified
        case deleted
        case moved
    }

    enum ReviewStatus: String, Codable, Equatable {
        case pending
        case accepted
        case rejected
    }

    init(
        sessionID: UUID,
        originalPath: String,
        branchPath: String,
        operation: Operation,
        contentBefore: String? = nil,
        contentAfter: String? = nil,
        movedToPath: String? = nil
    ) {
        self.id = UUID()
        self.sessionID = sessionID
        self.originalPath = originalPath
        self.branchPath = branchPath
        self.operation = operation
        self.contentBefore = contentBefore
        self.contentAfter = contentAfter
        self.status = .pending
        self.timestamp = Date()
        self.movedToPath = movedToPath
    }

    /// Relative path from the workspace root, for display.
    /// "/mnt/workspace/MyProject/src/main.swift" → "MyProject/src/main.swift"
    var relativePath: String {
        let prefix = "/mnt/workspace/"
        if originalPath.hasPrefix(prefix) {
            return String(originalPath.dropFirst(prefix.count))
        }
        return originalPath
    }

    /// Just the filename for compact display.
    var fileName: String {
        (originalPath as NSString).lastPathComponent
    }
}
