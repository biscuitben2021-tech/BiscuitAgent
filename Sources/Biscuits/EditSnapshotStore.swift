import Foundation
import GRDB

// MARK: - Edit Snapshot Record

/// A single file-edit snapshot. Captures the before/after content of a file
/// whenever the agent performs a mutating operation.
struct EditSnapshot: Identifiable, Codable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "edit_snapshots"

    let id: String
    let filePath: String
    let operation: String       // write, append, delete, move, edit, insert, revert, create
    let toolName: String        // e.g. files_write, ide_edit
    let appID: String           // files, code, notes
    let contentBefore: String?  // nil for creates
    let contentAfter: String?   // nil for deletes
    let metadata: String?       // JSON-encoded extra info
    let timestamp: Date
    let conversationID: String?
    let sequenceNum: Int
    /// Conversation-fork branch tag. Nil = main / parent. When the active
    /// conversation is a fork, every edit recorded while it is active is
    /// stamped with that fork's UUID string so revert/replay can scope to
    /// just one branch.
    let branch: String?

    var fileName: String { (filePath as NSString).lastPathComponent }

    init(
        filePath: String,
        operation: String,
        toolName: String,
        appID: String,
        contentBefore: String? = nil,
        contentAfter: String? = nil,
        metadata: [String: String]? = nil,
        conversationID: String? = nil,
        sequenceNum: Int,
        branch: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = UUID().uuidString
        self.filePath = filePath
        self.operation = operation
        self.toolName = toolName
        self.appID = appID
        // Cap content for files > 256KB. Without content, revert is not
        // possible for large files. Log so the user sees it in diagnostics.
        let maxSnapshotSize = 262_144
        if let cb = contentBefore, cb.count > maxSnapshotSize {
            BiscuitsLog.storage.warning("EditSnapshotStore: contentBefore truncated for \(filePath) (\(cb.count) bytes > \(maxSnapshotSize)); revert unavailable")
            self.contentBefore = nil
        } else {
            self.contentBefore = contentBefore
        }
        if let ca = contentAfter, ca.count > maxSnapshotSize {
            BiscuitsLog.storage.warning("EditSnapshotStore: contentAfter truncated for \(filePath) (\(ca.count) bytes > \(maxSnapshotSize)); revert unavailable")
            self.contentAfter = nil
        } else {
            self.contentAfter = contentAfter
        }
        if let metadata {
            self.metadata = try? String(data: JSONEncoder().encode(metadata), encoding: .utf8)
        } else {
            self.metadata = nil
        }
        self.timestamp = timestamp
        self.conversationID = conversationID
        self.sequenceNum = sequenceNum
        self.branch = branch
    }

    /// Generates a unified diff between contentBefore and contentAfter.
    func unifiedDiff() -> String {
        let before = (contentBefore ?? "").components(separatedBy: "\n")
        let after = (contentAfter ?? "").components(separatedBy: "\n")
        return EditSnapshot.computeUnifiedDiff(old: before, new: after, fileName: fileName)
    }

    static func computeUnifiedDiff(old: [String], new: [String], fileName: String) -> String {
        var result: [String] = []
        result.append("--- a/\(fileName)")
        result.append("+++ b/\(fileName)")

        let maxLen = max(old.count, new.count)
        var i = 0
        while i < maxLen {
            // Find next change
            if i < old.count && i < new.count && old[i] == new[i] {
                i += 1
                continue
            }
            // Found a difference — build a hunk
            let contextStart = max(i - 2, 0)
            var oldEnd = i
            var newEnd = i
            // Advance through consecutive differences
            while oldEnd < old.count || newEnd < new.count {
                if oldEnd < old.count && newEnd < new.count && old[oldEnd] == new[newEnd] {
                    // Check if there are more changes within 3 lines
                    var gapEnd = oldEnd
                    while gapEnd < old.count && gapEnd < new.count && gapEnd - oldEnd < 3 {
                        if gapEnd < old.count && gapEnd < new.count && old[gapEnd] != new[gapEnd] { break }
                        gapEnd += 1
                    }
                    if gapEnd < old.count && gapEnd < new.count && old[gapEnd] != new[gapEnd] {
                        oldEnd = gapEnd; newEnd = gapEnd; continue
                    }
                    break
                }
                if oldEnd < old.count { oldEnd += 1 }
                if newEnd < new.count { newEnd += 1 }
            }
            let contextEnd = min(max(oldEnd, newEnd) + 2, maxLen)
            let hunkOldStart = contextStart + 1
            let hunkOldLen = min(contextEnd, old.count) - contextStart
            let hunkNewStart = contextStart + 1
            let hunkNewLen = min(contextEnd, new.count) - contextStart
            result.append("@@ -\(hunkOldStart),\(hunkOldLen) +\(hunkNewStart),\(hunkNewLen) @@")
            // Context before
            for j in contextStart..<i {
                if j < old.count { result.append(" \(old[j])") }
            }
            // Removed lines
            for j in i..<min(oldEnd, old.count) {
                result.append("-\(old[j])")
            }
            // Added lines
            for j in i..<min(newEnd, new.count) {
                result.append("+\(new[j])")
            }
            // Context after
            for j in max(oldEnd, newEnd)..<min(contextEnd, max(old.count, new.count)) {
                if j < old.count { result.append(" \(old[j])") }
                else if j < new.count { result.append(" \(new[j])") }
            }
            i = contextEnd
        }
        return result.isEmpty ? "(no changes)" : result.joined(separator: "\n")
    }
}

// MARK: - Edit Snapshot Store

/// Persists and queries edit snapshots. Thread-safe via GRDB connection pool.
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - `database: AgentDatabase?` is `let`, and `AgentDatabase.dbPool` is
//    GRDB's `DatabasePool` which is documented as thread-safe — every
//    GRDB read/write closure runs on a managed serial queue internally.
//  - The only mutable state on this class — `lastIssuedSeq` — is read
//    and written exclusively inside `nextSequenceNum()`, which acquires
//    `sequenceLock` before touching it.
// All mutation is gated through the private `sequenceLock: NSLock` and
// GRDB's internal `DatabasePool` synchronization.
// Conversion to `actor` was considered but rejected: `EditSnapshotCapture`
// (a `@MainActor`-isolated wrapper used after every IDE/Notes/Files
// mutation) calls `record()` and `nextSequenceNum()` synchronously to
// keep the post-mutation tool-result path off the async cooperative
// thread pool. Making the store an actor would force every call site to
// `await` and add hop latency to every file-write tool path.
final class EditSnapshotStore: @unchecked Sendable {
    private let database: AgentDatabase?

    /// Serializes `nextSequenceNum()` across concurrent tool calls so two
    /// callers can't read the same DB MAX and both mint the same sequence
    /// number. The in-memory high-water mark is consulted alongside the DB
    /// read so a reserved-but-not-yet-inserted value is still reflected.
    private let sequenceLock = NSLock()
    private var lastIssuedSeq: Int = 0

    init(database: AgentDatabase?) {
        self.database = database
    }

    static var disabled: EditSnapshotStore { EditSnapshotStore(database: nil) }

    var isAvailable: Bool { database != nil }

    func record(_ snapshot: EditSnapshot) {
        guard let database else { return }
        // Privacy gate: ephemeral / incognito conversations leave no edit trail.
        // Spec #18 requires `.ephemeral` to skip EditSnapshotStore entries entirely.
        if PrivacyRegistry.shared.isPrivate(idString: snapshot.conversationID) {
            return
        }
        do {
            try database.dbPool.write { db in
                try snapshot.insert(db)
            }
        } catch {
            BiscuitsLog.storage.error("Failed to record edit snapshot: \(error.localizedDescription)")
        }
    }

    func allSnapshots(since: Date? = nil, limit: Int = 200) -> [EditSnapshot] {
        guard let database else { return [] }
        return (try? database.dbPool.read { db in
            var query = EditSnapshot.order(Column("sequenceNum").desc)
            if let since {
                query = query.filter(Column("timestamp") >= since)
            }
            return try query.limit(limit).fetchAll(db)
        }) ?? []
    }

    func snapshots(forFile path: String, limit: Int = 100) -> [EditSnapshot] {
        guard let database else { return [] }
        return (try? database.dbPool.read { db in
            try EditSnapshot
                .filter(Column("filePath") == path)
                .order(Column("sequenceNum").desc)
                .limit(limit)
                .fetchAll(db)
        }) ?? []
    }

    /// Snapshots produced while a specific chat conversation was active.
    /// This powers the chat-level Change Control timeline: every write-capable
    /// tool records through `EditSnapshotCapture`, which stamps the active
    /// conversation ID onto new snapshots.
    func snapshots(forConversation conversationID: String, limit: Int = 500) -> [EditSnapshot] {
        guard let database else { return [] }
        return (try? database.dbPool.read { db in
            try EditSnapshot
                .filter(Column("conversationID") == conversationID)
                .order(Column("sequenceNum").desc)
                .limit(limit)
                .fetchAll(db)
        }) ?? []
    }

    /// Snapshots scoped to a single fork branch. Pass `nil` to query the
    /// main / parent branch (snapshots that have no branch tag). Used by
    /// the conversation branching system so revert respects branches.
    func snapshots(forBranch branch: String?, limit: Int = 200) -> [EditSnapshot] {
        guard let database else { return [] }
        return (try? database.dbPool.read { db in
            var query = EditSnapshot.order(Column("sequenceNum").desc)
            if let branch {
                query = query.filter(Column("branch") == branch)
            } else {
                query = query.filter(Column("branch") == nil)
            }
            return try query.limit(limit).fetchAll(db)
        }) ?? []
    }

    /// Per-file snapshots filtered by branch. Same nil semantics as
    /// `snapshots(forBranch:)`.
    func snapshots(forFile path: String, branch: String?, limit: Int = 100) -> [EditSnapshot] {
        guard let database else { return [] }
        return (try? database.dbPool.read { db in
            var query = EditSnapshot
                .filter(Column("filePath") == path)
                .order(Column("sequenceNum").desc)
            if let branch {
                query = query.filter(Column("branch") == branch)
            } else {
                query = query.filter(Column("branch") == nil)
            }
            return try query.limit(limit).fetchAll(db)
        }) ?? []
    }

    /// Delete every snapshot belonging to a fork branch. Used when the user
    /// discards a fork — undoes the file edits the fork made by replaying the
    /// pre-edit `contentBefore` for each affected file in reverse order.
    func discardBranch(_ branch: String) -> [EditSnapshot] {
        guard let database else { return [] }
        let toRevert = snapshots(forBranch: branch, limit: 10_000)
        do {
            try database.dbPool.write { db in
                _ = try EditSnapshot
                    .filter(Column("branch") == branch)
                    .deleteAll(db)
            }
        } catch {
            BiscuitsLog.storage.error("Failed to discard branch \(branch): \(error.localizedDescription)")
        }
        return toRevert
    }

    func snapshot(id: String) -> EditSnapshot? {
        guard let database else { return nil }
        return try? database.dbPool.read { db in
            try EditSnapshot.fetchOne(db, key: id)
        }
    }

    func snapshot(atSequence seq: Int) -> EditSnapshot? {
        guard let database else { return nil }
        return try? database.dbPool.read { db in
            try EditSnapshot
                .filter(Column("sequenceNum") == seq)
                .fetchOne(db)
        }
    }

    /// Returns the file content at a point just before the given sequence number.
    /// When `branch` is non-nil, the lookup is restricted to that branch so
    /// fork edits don't bleed into the parent (and vice-versa).
    func contentAt(filePath: String, beforeSequence seq: Int, branch: String? = nil) -> String? {
        guard let database else { return nil }
        return try? database.dbPool.read { db in
            // Find the most recent snapshot for this file before the given sequence
            var query = EditSnapshot
                .filter(Column("filePath") == filePath)
                .filter(Column("sequenceNum") < seq)
            if let branch {
                query = query.filter(Column("branch") == branch)
            }
            let snapshot = try query
                .order(Column("sequenceNum").desc)
                .fetchOne(db)
            return snapshot?.contentAfter ?? snapshot?.contentBefore
        }
    }

    func search(query: String, limit: Int = 50) -> [EditSnapshot] {
        guard let database else { return [] }
        return (try? database.dbPool.read { db in
            let pattern = "%\(query)%"
            return try EditSnapshot
                .filter(
                    Column("filePath").like(pattern) ||
                    Column("toolName").like(pattern) ||
                    Column("operation").like(pattern)
                )
                .order(Column("sequenceNum").desc)
                .limit(limit)
                .fetchAll(db)
        }) ?? []
    }

    func snapshotCount() -> Int {
        guard let database else { return 0 }
        return (try? database.dbPool.read { db in
            try EditSnapshot.fetchCount(db)
        }) ?? 0
    }

    func prune(olderThan date: Date) {
        guard let database else { return }
        do {
            try database.dbPool.write { db in
                _ = try EditSnapshot
                    .filter(Column("timestamp") < date)
                    .deleteAll(db)
            }
        } catch {
            BiscuitsLog.storage.error("Failed to prune edit snapshots: \(error.localizedDescription)")
        }
    }

    func clearAll() {
        guard let database else { return }
        do {
            try database.dbPool.write { db in
                _ = try EditSnapshot.deleteAll(db)
            }
        } catch {
            BiscuitsLog.storage.error("Failed to clear edit snapshots: \(error.localizedDescription)")
        }
    }

    func nextSequenceNum() -> Int {
        sequenceLock.lock()
        defer { sequenceLock.unlock() }
        guard let database else {
            lastIssuedSeq += 1
            return lastIssuedSeq
        }
        let dbMax: Int
        do {
            dbMax = try database.dbPool.read { db in
                try Int.fetchOne(db, sql: "SELECT MAX(sequenceNum) FROM edit_snapshots") ?? 0
            }
        } catch {
            BiscuitsLog.storage.warning("EditSnapshotStore: nextSequenceNum DB read failed: \(error.localizedDescription)")
            // Fall back to lastIssuedSeq only — avoids resetting to 0
            // which would issue duplicate sequence numbers.
            lastIssuedSeq += 1
            return lastIssuedSeq
        }
        // Max of DB and any in-memory reservations that haven't been committed
        // yet. Prevents two concurrent tool calls from both reading the same
        // MAX and inserting duplicate sequenceNum rows, which would corrupt
        // revert/replay ordering.
        let next = max(dbMax, lastIssuedSeq) + 1
        lastIssuedSeq = next
        return next
    }
}
