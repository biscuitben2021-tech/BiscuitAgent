// DaemonStateMirror.swift — Thread-safe snapshot of the daemon's task state,
// so the IPC server can answer read-only RPCs without bouncing into MainActor.
// Location: Sources/Biscuits/v2/Daemon/
//
// WHY THIS EXISTS
// ---------------
// `DaemonServer.dispatchOnMain(request:)` previously hopped EVERY incoming
// RPC into `@MainActor` via a Task spawn + DispatchSemaphore wait. The
// per-conn background thread blocked until the MainActor finished servicing
// the call. That's fine when MainActor is idle — but the daemon's MainActor
// is also where:
//
//   * Each `DaemonRunningTask` runs its tool loop (tool dispatch, model
//     calls, response parsing) — every active task pins the actor for
//     stretches of seconds at a time.
//   * Streaming model deltas land in `applyLoopState(_:)` callbacks.
//   * Sleep/wake notifications fire `pauseAll()`/`resumeAll()`.
//
// With three concurrent autonomous tasks running, MainActor contention is
// real. A `status` poll from the menu bar that shouldn't take more than a
// few microseconds gets queued behind whatever the active tasks are doing.
// At minute-long LLM streams, the GUI's status pill goes stale, and any
// other connection (e.g. a `/loop`-scheduled health checker) blocks too.
//
// The fix is structural: every read-only RPC (`status`, `listTasks`,
// `taskDetail`, `ping`) reads from a thread-safe MIRROR of the host's state.
// The mirror is updated from MainActor every time the host state changes —
// `taskDidChange` / `taskDidComplete` / `taskDidFail` / `pauseAll` / `resumeAll`
// all call `DaemonStateMirror.update*` after they mutate the live state.
//
// Reads grab the lock, copy the snapshot bytes, release. No actor hop. The
// IPC server stays responsive even while MainActor is at 100%.
//
// WHAT THIS DOES NOT REPLACE
// --------------------------
// Mutating RPCs (`submit`, `stop`, `stopAll`) still bridge to MainActor —
// they're operating on the live object graph (creating/cancelling
// `DaemonRunningTask` instances) so they need actor isolation. Those calls
// are also far rarer than the read-only polling traffic that motivates this
// type.
//
// CONSISTENCY MODEL
// -----------------
// The mirror is *eventually consistent*. A read happening between a
// MainActor mutation and the matching `mirror.update*` call sees the OLD
// state. That window is microseconds in practice because both happen on
// the same actor — but it's possible. Callers that need exact-read-after-
// write semantics (e.g. "did my just-submitted task land?") must continue
// to use the MainActor-bridged `submit` round-trip; the mirror only serves
// observability traffic.

import Foundation

// MARK: - Snapshot value type
//
// One self-contained copy of everything the read-only RPCs return. Any RPC
// that needs to reply pulls one snapshot off the mirror and reads what it
// needs. Snapshots are inexpensive to take because they're already-built
// value types — no DB hops or string formatting at read time.

struct DaemonStateSnapshotMirrored {
    /// Wire status returned by `RPC.status`. Includes resource governor data
    /// captured at the last update.
    var status: DaemonStatus
    /// Insertion-ordered task summaries returned by `RPC.listTasks`. Active
    /// first, then recently terminal. Matches `DaemonTaskHost.listTaskSummaries`.
    var summaries: [DaemonTaskSummary]
    /// Per-task detail, keyed by id. Returned by `RPC.taskDetail(id)`. Holds
    /// both running and recently-terminal tasks so post-mortem queries from
    /// the GUI still resolve.
    var details: [UUID: DaemonTaskDetail]

    /// Empty starting point used at daemon boot before the first
    /// `taskDidChange` fires. Reads against this state report a nominal
    /// running daemon with no tasks; matches what a freshly-launched
    /// daemon's MainActor would have returned before the mirror landed.
    static func bootSeed(serverStartTime: Date) -> Self {
        DaemonStateSnapshotMirrored(
            status: DaemonStatus(
                isRunning: true,
                pid: ProcessInfo.processInfo.processIdentifier,
                startedAt: serverStartTime,
                uptimeSeconds: 0,
                activeTaskCount: 0,
                completedTaskCount: 0,
                failedTaskCount: 0,
                cpuPercent: 0,
                memoryMB: 0,
                isPaused: false,
                sleepWakeCycles: 0
            ),
            summaries: [],
            details: [:]
        )
    }
}

// MARK: - Mirror
//
// NSLock-guarded state holder. The host writes; the IPC server reads.
//
// Concurrency contract:
//   - Writers (DaemonTaskHost, MainActor) hold the lock for the duration
//     of the swap. The lock is released before any callback fires so we
//     can't deadlock even if a writer ends up calling a reader synchronously.
//   - Readers (DaemonServer per-conn threads) acquire the lock, copy the
//     snapshot value, release the lock, and return the COPY to the caller.
//     No reference to the mirror's state escapes the lock.
//
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - Mutable state: `snapshot: DaemonStateSnapshotMirrored` (a struct).
//    Every other field (`lock`) is immutable.
//  - Synchronization: NSLock held during every read and write — readers
//    copy the snapshot under the lock and return the copy. The snapshot
//    is composed of `Codable` standard types so copies are independent.
//  - Callers: writers run on MainActor (DaemonTaskHost); readers run on
//    per-connection IPC threads from DaemonServer. Both converge on the
//    same NSLock.

final class DaemonStateMirror: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: DaemonStateSnapshotMirrored

    init(serverStartTime: Date) {
        self.snapshot = DaemonStateSnapshotMirrored.bootSeed(serverStartTime: serverStartTime)
    }

    // MARK: - Read API (used by DaemonServer per-conn threads)

    /// Cheap read of the entire snapshot. Use when the caller needs more
    /// than one field; otherwise prefer the targeted accessors below.
    func currentSnapshot() -> DaemonStateSnapshotMirrored {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    /// Wire-format daemon status. Recomputes uptime against the current
    /// wall-clock so the reported value stays fresh between mirror updates
    /// (the host pushes a new status every state change, but `RPC.status`
    /// from a long-idle daemon would otherwise report stale uptime).
    func currentStatus() -> DaemonStatus {
        lock.lock(); defer { lock.unlock() }
        var status = snapshot.status
        status = DaemonStatus(
            isRunning: status.isRunning,
            pid: status.pid,
            startedAt: status.startedAt,
            uptimeSeconds: Date().timeIntervalSince(status.startedAt),
            activeTaskCount: status.activeTaskCount,
            completedTaskCount: status.completedTaskCount,
            failedTaskCount: status.failedTaskCount,
            cpuPercent: status.cpuPercent,
            memoryMB: status.memoryMB,
            isPaused: status.isPaused,
            sleepWakeCycles: status.sleepWakeCycles
        )
        return status
    }

    /// Insertion-ordered task summaries. Empty array on a fresh daemon.
    func currentSummaries() -> [DaemonTaskSummary] {
        lock.lock(); defer { lock.unlock() }
        return snapshot.summaries
    }

    /// Detail for a specific task. Returns nil if no task with that id has
    /// been mirrored yet (which means either the id is unknown OR the daemon
    /// just submitted and the mirror hasn't been updated yet — the caller
    /// should fall back to a MainActor-bridged read for that case if exact
    /// freshness is required).
    func currentDetail(taskID: UUID) -> DaemonTaskDetail? {
        lock.lock(); defer { lock.unlock() }
        return snapshot.details[taskID]
    }

    // MARK: - Write API (used by DaemonTaskHost on MainActor)

    /// Replace the entire mirror snapshot atomically. Called by the host's
    /// `republishMirror()` helper after every state-changing operation.
    func replace(_ newSnapshot: DaemonStateSnapshotMirrored) {
        lock.lock()
        snapshot = newSnapshot
        lock.unlock()
    }

    /// Update only the `status` portion of the snapshot. Faster than
    /// `replace(_:)` for status-only changes (resource governor sample, sleep
    /// state, etc).
    func updateStatus(_ status: DaemonStatus) {
        lock.lock()
        snapshot.status = status
        lock.unlock()
    }

    /// Patch one task's summary + detail. Used by `taskDidChange` /
    /// `taskDidComplete` / `taskDidFail` so we don't have to rebuild the
    /// entire snapshot on every state transition.
    ///
    /// The summary is upserted into `summaries` preserving insertion order:
    /// if the id is already present, its slot is updated in place; if not,
    /// it's appended at the end.
    func upsertTask(summary: DaemonTaskSummary, detail: DaemonTaskDetail) {
        lock.lock()
        defer { lock.unlock() }
        if let idx = snapshot.summaries.firstIndex(where: { $0.id == summary.id }) {
            snapshot.summaries[idx] = summary
        } else {
            snapshot.summaries.append(summary)
        }
        snapshot.details[summary.id] = detail
    }

    /// Remove a task from the mirror (used by `stopAll` to clear cleared
    /// tasks). Most state transitions keep the task around in the
    /// terminal-history slot; this is the explicit-remove escape hatch.
    func removeTask(taskID: UUID) {
        lock.lock()
        snapshot.summaries.removeAll { $0.id == taskID }
        snapshot.details.removeValue(forKey: taskID)
        lock.unlock()
    }

    /// Wholesale-replace the summaries and details maps. Used by
    /// `republishMirror()` so the host can rebuild everything at once after
    /// a mutating call (`submit`, `stopAll`, sleep/wake).
    func replaceTasks(summaries: [DaemonTaskSummary], details: [UUID: DaemonTaskDetail]) {
        lock.lock()
        snapshot.summaries = summaries
        snapshot.details = details
        lock.unlock()
    }
}
