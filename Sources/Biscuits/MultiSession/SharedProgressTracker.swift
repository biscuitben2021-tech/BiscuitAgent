import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Shared Progress Tracker
//
// All parallel sessions in Multi-Session Mode share one progress file at
// `<workspace>/.biscuits/multi-session/progress.md`. The file is plain markdown
// (so a curious user can `cat` it) but machine-parseable: one `## Session
// <slug>` heading per active session, then a small set of `-` bullet lines.
//
// `SharedProgressTracker` owns the in-memory truth (`blocks`) and a debounced
// flush task that materialises the markdown to disk. Writes are debounced 150
// ms to coalesce the rapid claim-then-update cycles produced when an agent
// drafts its file plan in one tool call and then immediately corrects it in
// the next.
//
// Concurrency: actor-isolated per the project guardrails' "Heavy I/O types are actor".
// No `@unchecked Sendable`. Mutations are all on the actor; the flush task
// is fire-and-forget (`Task<Void, Never>`) and re-enters via `await flush()`
// so the actor's serial executor is the single mutation point.
//
// Phase A: the type compiles and the flush path writes the file atomically.
// No callers yet — `MultiSessionManager.announce/update/remove` integration
// is wired in Phase E.

actor SharedProgressTracker {
    // MARK: - Stored state
    //
    // All accessed only on the actor; no external sync required.

    private let workspaceRoot: URL
    private var blocks: [UUID: SessionProgressBlock] = [:]
    /// In-flight debounce task. Nil when no flush is pending.
    private var pendingWrite: Task<Void, Never>?
    /// Hard-coded debounce window. 150 ms is small enough that the user sees
    /// near-instant updates, large enough to coalesce a typical claim/update
    /// burst at the start of a session.
    private static let writeDebounceNanos: UInt64 = 150_000_000

    /// Maximum per-claim summary size. Caps unbounded growth from repeated
    /// `coord_mark_complete` notes. Head-truncates with an ellipsis marker
    /// so the most recent note context survives.
    static let claimSummaryCap: Int = 4 * 1024

    /// Truncate the summary head-first when it exceeds `claimSummaryCap`,
    /// keeping the most recent appended notes intact.
    static func cappedSummary(_ s: String) -> String {
        guard s.count > claimSummaryCap else { return s }
        let marker = "[…older notes truncated…] "
        let keep = claimSummaryCap - marker.count
        guard keep > 0 else { return String(s.suffix(claimSummaryCap)) }
        return marker + String(s.suffix(keep))
    }

    init(workspaceRoot: URL) {
        self.workspaceRoot = workspaceRoot
    }

    // MARK: - Public API
    //
    // All four mutating entry points (`announce`, `update`, `remove`, plus
    // the flush trigger) end with a `scheduleFlush()` call so the on-disk
    // file converges. `snapshot()` and `conflictingClaims(...)` are pure
    // reads — they do NOT schedule a flush.

    /// Replace the entire block for a session, or create one if missing. Used
    /// when a session announces its initial plan or rewrites it from scratch
    /// (e.g. after a re-plan). Triggers a debounced flush.
    func announce(sessionID: UUID, block: SessionProgressBlock) {
        blocks[sessionID] = block
        scheduleFlush()
    }

    /// Mutate the existing block in place via the supplied closure. Creates
    /// a default block if the session hasn't announced anything yet — the
    /// progress system stays usable even when the agent forgot to call
    /// `coord_announce_intent` first. Triggers a debounced flush.
    func update(sessionID: UUID, mutate: (inout SessionProgressBlock) -> Void) {
        var block = blocks[sessionID] ?? SessionProgressBlock(
            sessionID: sessionID,
            title: "Untitled session",
            status: .running,
            files: [],
            currentTask: nil,
            progressFraction: 0,
            progressLabel: "",
            lastUpdate: Date()
        )
        mutate(&block)
        block.lastUpdate = Date()
        blocks[sessionID] = block
        scheduleFlush()
    }

    /// Drop a session's block. Called when the user dismisses a terminal
    /// (completed/failed) session card so the markdown file doesn't grow
    /// unboundedly. Triggers a debounced flush.
    func remove(sessionID: UUID) {
        blocks.removeValue(forKey: sessionID)
        scheduleFlush()
    }

    /// Mark a single file claim as completed. Looks up the claim with the
    /// matching `path` in this session's block, sets its `completedAt` to
    /// `Date()` (no-op if already non-nil — the first completion wins),
    /// and appends `note` to the claim's `summary` when supplied.
    ///
    /// Returns `true` when the claim was found and updated, `false` when
    /// the session or path didn't exist (so the calling tool can report
    /// the right thing back to the agent).
    @discardableResult
    func markComplete(sessionID: UUID, path: String, note: String?) -> Bool {
        guard var block = blocks[sessionID] else { return false }
        guard let idx = block.files.firstIndex(where: { $0.path == path }) else { return false }
        // Idempotent: don't overwrite an existing completion timestamp.
        // A repeated `coord_mark_complete` for the same path is a no-op
        // on the timestamp but still lets the agent append a note.
        if block.files[idx].completedAt == nil {
            block.files[idx].completedAt = Date()
        }
        if let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedNote.isEmpty {
            // Append the note to the summary. We use " · " as the
            // separator so the appended chunk is visually distinct in
            // the rendered markdown and the original `summary` survives
            // intact if a future audit needs to recover it.
            //
            // Cap total summary length so a pathological agent calling
            // `coord_mark_complete` repeatedly cannot grow the in-memory
            // block (and rendered progress.md) unboundedly. Head-truncate
            // with an ellipsis marker so the most recent notes are
            // preserved — the recent context is what matters for the
            // next session reading progress.md.
            let combined: String
            if block.files[idx].summary.isEmpty {
                combined = trimmedNote
            } else {
                combined = block.files[idx].summary + " · " + trimmedNote
            }
            block.files[idx].summary = Self.cappedSummary(combined)
        }
        block.lastUpdate = Date()
        blocks[sessionID] = block
        scheduleFlush()
        return true
    }

    /// Backfill `completedAt` on every claim under `sessionID` whose
    /// timestamp is still nil. Called by `MultiSessionManager` after a
    /// session transitions to `.completed` so the rendered markdown
    /// shows real timestamps for any work the agent forgot to mark
    /// complete explicitly. `.failed` sessions do NOT call this — their
    /// open claims really weren't completed and the "(in progress)"
    /// label is the truthful render.
    ///
    /// Returns the count of claims that received a fresh timestamp (zero
    /// means every claim was already marked or the session had no claims).
    ///
    /// `onlyPaths` (when non-nil) restricts the backfill to claims whose
    /// `path` is in the given set. Used by the manager's snapshot-then-
    /// mark path to defend against the race where the NEXT turn deposits
    /// a brand-new (still-in-flight) claim between turn-completion and
    /// the backfill landing on the actor — without this gate the new
    /// claim would be marked complete the instant it's announced. Pass
    /// `nil` to keep the legacy "mark everything currently open" behaviour.
    @discardableResult
    func markAllClaimsComplete(sessionID: UUID, onlyPaths: Set<String>? = nil) -> Int {
        guard var block = blocks[sessionID] else { return 0 }
        let now = Date()
        var updated = 0
        for idx in block.files.indices where block.files[idx].completedAt == nil {
            if let onlyPaths, !onlyPaths.contains(block.files[idx].path) { continue }
            block.files[idx].completedAt = now
            updated += 1
        }
        if updated > 0 {
            block.lastUpdate = now
            blocks[sessionID] = block
            scheduleFlush()
        }
        return updated
    }

    /// Snapshot the set of file paths currently open (no `completedAt`)
    /// under `sessionID`. Used by `MultiSessionManager` to capture the
    /// list of paths the backfill should mark complete BEFORE any
    /// subsequent turn can announce new claims — so a new claim landing
    /// between turn-completion and backfill cannot be erroneously
    /// marked complete. Returns an empty set when the session has no
    /// block yet or no open claims.
    func openClaimPaths(sessionID: UUID) -> Set<String> {
        guard let block = blocks[sessionID] else { return [] }
        var out = Set<String>()
        for claim in block.files where claim.completedAt == nil {
            out.insert(claim.path)
        }
        return out
    }

    /// Snapshot of every currently-tracked block, ordered by session
    /// `lastUpdate` descending (most recent first). Read by
    /// `coord_read_progress` for the agent's situational awareness.
    func snapshot() -> [SessionProgressBlock] {
        blocks.values.sorted { $0.lastUpdate > $1.lastUpdate }
    }

    /// Return every other session's block that claims the same path. Used by
    /// the conflict policy in `coord_announce_intent` — soft mode raises a
    /// warning, hard mode rejects the announce outright.
    ///
    /// Comparison is exact-string (workspace-relative). A future iteration
    /// can add prefix-overlap handling for parent/child directory conflicts.
    func conflictingClaims(for path: String, excluding sessionID: UUID) -> [SessionProgressBlock] {
        blocks.values.filter { block in
            block.sessionID != sessionID && block.files.contains { $0.path == path }
        }
    }

    /// Atomically (a) merge the supplied claims into `sessionID`'s block
    /// (preserving prior `completedAt` timestamps for paths the agent
    /// re-announces) and (b) scan every other session for claims on the
    /// announced paths. Returns the conflict hits.
    ///
    /// BUG FIX (2026-05-18 audit, MEDIUM-I): the pre-fix path was a
    /// separate `update(sessionID:)` actor call followed by N
    /// `conflictingClaims(for:excluding:)` actor calls. Each await is a
    /// distinct serial step on the actor's executor, so two sessions A
    /// and B announcing the same path could interleave like:
    ///   1. A.update writes A's claim.
    ///   2. B.update writes B's claim.
    ///   3. A.conflictingClaims returns B (because B's write landed).
    ///   4. B.conflictingClaims returns A.
    /// Both sessions then back off (or behave cautiously), defeating the
    /// "first-writer-wins" semantic the user expects. Bundling
    /// update+scan into ONE actor entry guarantees that whichever session
    /// gets the actor first wins outright, and the second sees a real
    /// conflict against the first's already-committed claim.
    func announceAndScan(
        sessionID: UUID,
        currentTask: String,
        claims: [Claim]
    ) -> (announcedPaths: [String], conflicts: [SessionProgressBlock]) {
        // Merge: build block via the same mutator we use in `update`,
        // preserving prior completion timestamps per path.
        var block = blocks[sessionID] ?? SessionProgressBlock(
            sessionID: sessionID,
            title: "Untitled session",
            status: .running,
            files: [],
            currentTask: nil,
            progressFraction: 0,
            progressLabel: "",
            lastUpdate: Date()
        )
        block.currentTask = currentTask
        let priorCompletion: [String: Date] = block.files.reduce(into: [:]) { acc, claim in
            if let stamp = claim.completedAt { acc[claim.path] = stamp }
        }
        let merged: [Claim] = claims.map { claim in
            if claim.completedAt == nil, let prior = priorCompletion[claim.path] {
                return Claim(
                    path: claim.path,
                    intent: claim.intent,
                    task: claim.task,
                    summary: claim.summary,
                    completedAt: prior
                )
            }
            return claim
        }
        block.files = merged
        block.lastUpdate = Date()
        blocks[sessionID] = block

        // Scan in the same actor entry — no opportunity for another
        // session's announce to land between the write and the scan.
        let announcedPaths = claims.map(\.path)
        var conflictBlocks: [SessionProgressBlock] = []
        for path in announcedPaths {
            for other in blocks.values where other.sessionID != sessionID {
                if other.files.contains(where: { $0.path == path }) {
                    if !conflictBlocks.contains(where: { $0.sessionID == other.sessionID }) {
                        conflictBlocks.append(other)
                    }
                }
            }
        }
        scheduleFlush()
        return (announcedPaths, conflictBlocks)
    }

    // MARK: - Debounced flush

    /// Cancel any pending flush, then start a fresh one that waits the
    /// debounce window before calling `flush()`. Multiple rapid mutations
    /// inside the window collapse into one disk write.
    private func scheduleFlush() {
        pendingWrite?.cancel()
        pendingWrite = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.writeDebounceNanos)
            } catch {
                // Cancellation — a newer scheduleFlush() superseded us.
                return
            }
            await self?.flush()
        }
    }

    /// Materialise `blocks` to disk. Always called from the actor's
    /// executor — capturing `blocks` directly is safe because no one else
    /// can mutate it during this method.
    ///
    /// Atomic write discipline (the project guardrails "Atomic writes of sensitive data"):
    /// the progress.md content may name file paths the agent is currently
    /// editing, which is data the user wouldn't want world-readable. Drop
    /// umask to 0077 so the temp + final file are born 0600, then re-apply
    /// `setAttributes 0o600` as a belt-and-suspenders.
    private func flush() async {
        let snapshot = blocks.values.sorted { $0.lastUpdate > $1.lastUpdate }
        let markdown = Self.renderMarkdown(blocks: snapshot)
        let target = workspaceRoot
            .appendingPathComponent(".biscuits", isDirectory: true)
            .appendingPathComponent("multi-session", isDirectory: true)
            .appendingPathComponent("progress.md", isDirectory: false)

        do {
            try WorkspaceSafeWriter.writeString(
                markdown,
                to: target,
                workspaceRoot: workspaceRoot,
                permissions: 0o600
            )
        } catch {
            BiscuitsLog.storage.error(
                "SharedProgressTracker: refused progress.md flush to \(target.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    // MARK: - Markdown rendering
    //
    // Format intentionally mirrors what a human would write by hand so the
    // user can `cat` the file and immediately understand it. The agent's
    // `coord_read_progress` parses the snapshot directly from `blocks`
    // (not by re-reading the file), so the markdown is purely user-facing.

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Render the in-memory `blocks` to the user-facing markdown form.
    ///
    /// 2026-05-13 format change: each claim is now a bullet *group* with
    /// "Working on:" / "File:" / "Completed:" sub-bullets, so the user
    /// can read the file at a glance and see what is being worked on,
    /// the file path, and the completion time (or "(in progress)" when
    /// the claim is still open). The session-level metadata (status,
    /// last-update, progress%) is preserved at the top of each session
    /// heading as a small `_italic_` line so the body of the block stays
    /// focused on the per-claim rows.
    private static func renderMarkdown(blocks: [SessionProgressBlock]) -> String {
        var lines: [String] = []
        lines.append("# Multi-Session Progress")
        lines.append("")
        lines.append("<!-- Auto-generated. One block per session; one bullet group per file claim. -->")
        lines.append("")

        if blocks.isEmpty {
            lines.append("_No active sessions._")
            lines.append("")
            return lines.joined(separator: "\n")
        }

        for block in blocks {
            let shortID = String(block.sessionID.uuidString.prefix(6))
            let titleSlot = block.title.isEmpty ? "(untitled)" : block.title
            lines.append("## Session \(shortID) — \(titleSlot)")

            // Compact metadata line — small but kept on disk for users
            // who `cat` the file and want to know overall session
            // health at a glance. The per-claim rows below are the
            // primary read surface; this is the secondary.
            let pct = Int((block.progressFraction.clamped(to: 0...1)) * 100)
            let progressSlice: String
            if block.progressLabel.isEmpty {
                progressSlice = "\(pct)%"
            } else {
                progressSlice = "\(block.progressLabel) (\(pct)%)"
            }
            lines.append(
                "_status: \(block.status.rawValue) · last update: \(isoFormatter.string(from: block.lastUpdate)) · progress: \(progressSlice)_"
            )
            if let sessionTask = block.currentTask, !sessionTask.isEmpty {
                lines.append("_current task: \(sessionTask)_")
            }

            if block.files.isEmpty {
                lines.append("- _No file claims yet._")
            } else {
                for claim in block.files {
                    // Per-claim "Working on:" / "File:" / "Completed:"
                    // shape. `task` is the primary string; `summary`
                    // is appended as a parenthetical detail when the
                    // back-compat slot is populated and non-redundant.
                    let workingOn: String
                    if !claim.task.isEmpty {
                        workingOn = claim.task
                    } else if !claim.summary.isEmpty {
                        // Older capture paths only wrote `summary`;
                        // surface it as the "Working on:" line so the
                        // markdown stays human-readable.
                        workingOn = claim.summary
                    } else {
                        workingOn = "(no description supplied)"
                    }
                    lines.append("- Working on: \(workingOn)")
                    lines.append("  - File: \(claim.path)")
                    let completedSlot: String
                    if let completedAt = claim.completedAt {
                        completedSlot = isoFormatter.string(from: completedAt)
                    } else {
                        completedSlot = "(in progress)"
                    }
                    lines.append("  - Completed: \(completedSlot)")
                    // Surface intent + back-compat summary inline only
                    // when they carry information the "Working on" line
                    // didn't already — keeps the rendered file compact
                    // while preserving forensic detail when present.
                    if !claim.intent.isEmpty {
                        lines.append("  - Intent: \(claim.intent)")
                    }
                    if !claim.summary.isEmpty && claim.summary != workingOn {
                        lines.append("  - Note: \(claim.summary)")
                    }
                }
            }
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Nested types

    /// One session's entry in the shared progress file. Sendable so the
    /// snapshot() return value crosses the actor boundary cleanly.
    struct SessionProgressBlock: Sendable, Equatable {
        let sessionID: UUID
        var title: String
        var status: MultiSessionStatus
        var files: [Claim]
        var currentTask: String?
        var progressFraction: Double
        var progressLabel: String
        var lastUpdate: Date
    }

    /// One file the session has *claimed* — declared intent to read/write.
    /// Distinct from `MultiSessionFileEdit` (which records what actually
    /// happened) because the agent announces claims BEFORE the edit lands.
    ///
    /// 2026-05-13: format change to surface per-claim "what is being
    /// worked on" + "completion time" in the rendered markdown. `task`
    /// is the per-file work description the agent supplied at announce
    /// time. `summary` is kept for back-compat (some call sites still
    /// populate it from older capture paths); when both are present,
    /// `task` is rendered as the primary string and `summary` is only
    /// kept on disk for forensic inspection. `completedAt` is `nil` for
    /// in-progress claims and a `Date` when `coord_mark_complete` (or
    /// the auto-completion sweep on `.completed` sessions) sets it.
    struct Claim: Sendable, Equatable {
        let path: String
        let intent: String
        /// One-sentence "what is being worked on for this file" string
        /// supplied by the agent via `coord_announce_intent`'s per-file
        /// `task` field. Defaults to the session-level task description
        /// when the agent omits the per-file field (back-compat).
        var task: String
        /// Back-compat string from the pre-2026-05-13 `Claim` shape.
        /// Surfaced as supplementary detail in the markdown render when
        /// non-empty; `coord_mark_complete`'s `note` parameter appends
        /// here on completion.
        var summary: String
        /// Wall-clock timestamp when this claim was marked complete.
        /// `nil` until `coord_mark_complete` fires for the file (or the
        /// session enters terminal `.completed` state and the manager
        /// auto-marks remaining open claims). `.failed` sessions leave
        /// incomplete claims as `nil` — they really weren't completed.
        var completedAt: Date?

        init(
            path: String,
            intent: String,
            task: String,
            summary: String = "",
            completedAt: Date? = nil
        ) {
            self.path = path
            self.intent = intent
            self.task = task
            self.summary = summary
            self.completedAt = completedAt
        }
    }
}

// MARK: - Helpers

private extension Comparable {
    /// Clamp a value into the given closed range. Used to defend against the
    /// agent reporting a progress fraction outside 0...1 — we still render
    /// something sensible in the markdown.
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
