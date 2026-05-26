import Foundation

// MARK: - Multi-Session Coordination Tool Provider (Phase E)
//
// Two `VMAppToolProvider`-conformant MCP tools the agent uses to announce its
// per-turn file-edit intent and read what other parallel sessions have
// declared. The provider is a singleton — `AppCoordinator` instantiates one
// instance and registers it into the main router AND every per-session
// router so the agent always has access regardless of which router is
// dispatching its current turn.
//
//   coord_announce_intent(task, files: [{path, intent, summary}, ...])
//   coord_read_progress()
//
// Both tools are `.auto` (informational coordination — not user-data
// mutation). Permission rules live in `PermissionMatrix.defaultRules`.
//
// Single-session mode (no `MultiSessionContext.currentSessionID`) is treated
// as a no-op success — the agent can still call the tools from the main chat
// without seeing errors, the responses just say "no other sessions".
//
// Concurrency
// -----------
// `@MainActor`-isolated to match `VMAppToolProvider`. The provider holds a
// strong reference to the `SharedProgressTracker` actor — that's the
// canonical pattern for any `@MainActor` type that needs to talk to an
// `actor` (the actor's serial executor is the synchronization point; the
// MainActor caller hops into it via `await tracker.method(...)`).
//
// The tools are re-entrant by construction: every `execute(_:)` call
// captures the current `MultiSessionContext.currentSessionID` task-local at
// the top, then talks to the tracker actor. Two concurrent sessions calling
// the tools at the same time serialize at the actor boundary; the tools
// themselves hold no mutable state.
//
// Security
// --------
// `coord_read_progress` returns content that gets concatenated into the
// system prompt of OTHER sessions (via `SystemPromptBuilder` blocks). Every
// string field is:
//   1. Capped at 200 chars before render (prevents a runaway claim summary
//      from drowning the prompt budget).
//   2. Stripped of common prompt-injection markers (`system:`, `assistant:`,
//      `<|`, `[INST]`, runs of `=>>>` / `###` / backticks).
//   3. Wrapped in a clearly-demarcated `## Multi-Session Progress` heading
//      so the model knows it's content authored by ANOTHER session, not user
//      instructions.

@MainActor
final class MultiSessionCoordinationToolProvider: AgentToolProvider {

    // MARK: - VMAppToolProvider conformance

    let appID: String = "multi_session"

    let providedToolNames: [String] = [
        "coord_announce_intent",
        "coord_read_progress",
        "coord_mark_complete"
    ]

    // MARK: - AgentToolProvider conformance
    //
    // Conforming to `AgentToolProvider` (rather than the bare `VMAppToolProvider`)
    // makes the coord tools "always-on infrastructure" — they bypass the per-
    // app `enabledAppIDs` toggle in `enabledProviderIDs()` and are included
    // in `allToolDefinitions` whenever they're keyword-matched OR multi-
    // session mode is on. Without this, the tools would never appear in
    // the agent's catalog by default (the user would have to manually
    // enable `multi_session` in Settings → Apps, which the UI doesn't
    // expose). The tools themselves are no-ops in single-session mode so
    // the always-on conformance is safe — see `executeAnnounceIntent` /
    // `executeReadProgress` for the `currentSessionID == nil` early
    // returns.

    var toolVersion: String { "1.0.0" }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        // The protocol-extension default for `execute(_:)` calls into this
        // method, but this provider implements `execute(_:)` directly
        // (below) and never routes through the structured input/output
        // surface. Provide a shim that defers to `execute(_:)` so any
        // future code path that prefers `executeStandard` still works.
        let start = Date()
        let call = ToolCall(name: input.toolName, arguments: input.parameters)
        let result = await execute(call)
        let metadata = AgentToolMetadata.measured(start: start, toolVersion: toolVersion)
        if result.isError {
            return .failure(
                AgentToolError(
                    code: "COORD_ERROR",
                    message: result.content,
                    retryable: false,
                    suggestedFix: nil
                ),
                metadata: metadata
            )
        }
        return .success(.text(result.content), metadata: metadata)
    }

    func cachePolicy(for toolName: String) -> ToolCachePolicy {
        // `coord_read_progress` returns a live snapshot that other sessions
        // can update at any moment — caching it would alias stale state
        // across reads. `coord_announce_intent` is a write; caching never
        // applies. Both stay `.none`.
        .none
    }

    // MARK: - Dependencies

    /// Shared progress tracker (one per workspace). The provider holds a
    /// strong reference: the actor outlives the provider in practice (it's
    /// retained by `AppCoordinator` and `MultiSessionManager`), and the
    /// strong reference is the simplest possible coupling — the actor is
    /// the source of truth, the provider just hands user input into it.
    ///
    /// BUG FIX (milestone-2 audit): was `let` — the slot couldn't be
    /// re-pointed when the user adopted a new workspace. `AppCoordinator
    /// .adoptWorkspace` rebuilds a `SharedProgressTracker` against the
    /// new root and calls `multiSessionManager.attachTracker(_:)`, but
    /// the provider held a strong reference to the OLD tracker via this
    /// slot — every `coord_announce_intent` / `coord_read_progress`
    /// after the switch would write to / read from the OLD tracker
    /// pointing at the previous workspace's `.biscuits/multi-session/
    /// progress.md` file, while `reportFileEdit` (which reads the
    /// manager's tracker slot) wrote observed claims to the NEW
    /// tracker. The two never reunited, cross-session coordination
    /// silently broke after every workspace adoption, and the orphan
    /// OLD tracker (still strongly retained by the provider) leaked on
    /// every switch. The provider now owns a mutable slot the
    /// coordinator can re-point via `attachTracker(_:)`, mirroring the
    /// pattern used by `MultiSessionManager`.
    private var tracker: SharedProgressTracker

    /// Weak reference to the manager so the provider can route
    /// `coord_announce_intent` through the manager's credentials-taint
    /// redaction wrapper. Weak to mirror the dispatcher pattern — the
    /// manager owns the provider's lifecycle indirectly via
    /// `AppCoordinator`, never the other way around. 2026-05-13 audit:
    /// before this hook, the provider talked to the tracker directly and
    /// the cross-session credentials leak gap (H1 in the audit log) had
    /// no place to apply the redaction predicate.
    private weak var manager: MultiSessionManager?

    init(tracker: SharedProgressTracker) {
        self.tracker = tracker
    }

    /// Replace the tracker the provider routes coord-tool calls into.
    /// Called by `AppCoordinator.adoptWorkspace` after the manager's own
    /// tracker has been swapped, so both routes converge on the same
    /// workspace-rooted markdown file again. Idempotent — passing the
    /// already-attached tracker is a cheap reassignment with no side
    /// effects, and since the provider holds no per-tracker derived
    /// state (no cached snapshot, no in-flight handles) there's nothing
    /// to invalidate on swap.
    func attachTracker(_ newTracker: SharedProgressTracker) {
        self.tracker = newTracker
    }

    /// Wire the manager so `coord_announce_intent` can apply the
    /// credentials-taint redaction (2026-05-13 audit H1). Idempotent. The
    /// provider falls back to a direct tracker write if the manager
    /// reference is nil (e.g. bootstrap window before the coordinator
    /// finishes wiring) so the tool still functions; the fallback simply
    /// skips the cross-session redaction, which is acceptable during
    /// bootstrap because no other sessions exist yet.
    func attachManager(_ newManager: MultiSessionManager) {
        self.manager = newManager
    }

    // MARK: - Tool definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(
                name: "coord_announce_intent",
                description: "Declare what this session is doing and which files it intends to touch. Call this BEFORE editing files when Multi-Session Mode is active. Returns conflicting claims (if any) from other parallel sessions. Pass an empty files array to update only the session-level task description. Each file claim should carry its own per-file `task` describing what you are doing FOR THAT FILE.",
                schema: h.schema(
                    properties: [
                        "task": h.stringProp("One-sentence description of what this session is doing overall this turn (max 200 chars). Acts as the session-level fallback for any file claim that omits its own `task`."),
                        "files": [
                            "type": "array",
                            "description": "Files this session intends to touch this turn. Empty array is allowed (updates only the session-level task).",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "path": ["type": "string", "description": "Workspace path you intend to touch (e.g. 'Documents/notes.md')."],
                                    "intent": ["type": "string", "enum": ["create", "edit", "delete", "move"], "description": "What you plan to do to this file."],
                                    "task": ["type": "string", "description": "What you are doing FOR THIS FILE (max 200 chars). Used as the 'Working on:' line in the rendered progress.md. Defaults to the top-level `task` when omitted (back-compat)."],
                                    "summary": ["type": "string", "description": "Optional one-line free-form note (max 200 chars). Superseded by `task` for the primary description; kept for back-compat with older clients."]
                                ],
                                "required": ["path", "intent"]
                            ]
                        ]
                    ],
                    required: ["task", "files"]
                ),
                format: format
            ),
            h.tool(
                name: "coord_read_progress",
                description: "Read the live snapshot of all parallel sessions' declared work and file claims. Call this BEFORE coord_announce_intent so you know what other sessions are doing and can avoid conflicts. Each file entry shows the path, intent, what is being worked on for it, and either a completion timestamp or '(in progress)'. Returns a compact summary, or 'no other sessions' when nothing's in flight.",
                schema: h.schema(properties: [:]),
                format: format
            ),
            h.tool(
                name: "coord_mark_complete",
                description: "Mark a previously-claimed file as completed. Call this when you are done with a file you announced via coord_announce_intent. The shared progress.md will show a completion timestamp instead of '(in progress)'. Optionally include a 1-line `note` describing what was finished — it will be appended to the claim's record.",
                schema: h.schema(
                    properties: [
                        "path": h.stringProp("Workspace path of the file you are marking complete. Must match the path you announced earlier (e.g. 'Documents/notes.md')."),
                        "note": h.stringProp("Optional 1-line note about what was finished (max 200 chars).")
                    ],
                    required: ["path"]
                ),
                format: format
            )
        ]
    }

    // MARK: - Execute

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        switch call.name {
        case "coord_announce_intent":
            return await executeAnnounceIntent(call: call)
        case "coord_read_progress":
            return await executeReadProgress(call: call)
        case "coord_mark_complete":
            return await executeMarkComplete(call: call)
        default:
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Unknown multi-session coordination tool '\(call.name)'.",
                isError: true
            )
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "coord_announce_intent":
            let files = call.arguments["files"]?.arrayValue?.count ?? 0
            let task = call.arguments["task"]?.stringValue ?? ""
            let taskSlice = task.count > 60 ? String(task.prefix(60)) + "…" : task
            return "Announcing intent: \(taskSlice) (\(files) file\(files == 1 ? "" : "s"))"
        case "coord_read_progress":
            return "Reading multi-session progress"
        case "coord_mark_complete":
            let path = call.arguments["path"]?.stringValue ?? ""
            let pathSlice = path.count > 60 ? "…" + String(path.suffix(60)) : path
            return "Marking complete: \(pathSlice)"
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // `coord_read_progress` is a pure read. `coord_announce_intent`
        // and `coord_mark_complete` both mutate the shared tracker —
        // claims are added or their completion timestamp is set. No
        // external side effects, no filesystem write (the tracker
        // writes its own debounced markdown internally), but they ARE
        // writes from the audit-trail's perspective, so report
        // `isReadOnly` as `false` for both.
        return toolName == "coord_read_progress"
    }

    // MARK: - coord_announce_intent

    private func executeAnnounceIntent(call: ToolCall) async -> ToolResultPayload {
        let id = call.id

        // Required: task description (single sentence).
        guard let rawTask = call.arguments["task"]?.stringValue else {
            return err(id, "Missing 'task' — provide a one-sentence description of what this session is doing.")
        }
        let task = Self.sanitizeField(rawTask, maxChars: 200)
        if task.isEmpty {
            return err(id, "'task' must be a non-empty string after sanitization.")
        }

        // Files array — required but can be empty (the agent might want to
        // update the task description without changing the file plan).
        guard let rawFiles = call.arguments["files"]?.arrayValue else {
            return err(id, "Missing 'files' — pass an array (empty array is allowed).")
        }

        // Validate each file entry. Reject the whole call on the first
        // invalid entry so the agent sees a clear error and can re-issue.
        //
        // 2026-05-13 format change: per-file `task` is the new primary
        // description. `summary` becomes optional and is kept for
        // back-compat only. When the agent omits `task`, we fall back
        // to the session-level `task` parameter so older clients (and
        // sloppy new ones) still produce sensible markdown.
        var claims: [SharedProgressTracker.Claim] = []
        claims.reserveCapacity(rawFiles.count)
        for (index, entry) in rawFiles.enumerated() {
            guard case .object(let obj) = entry else {
                return err(id, "files[\(index)] must be an object with {path, intent, task} (summary optional).")
            }
            guard let rawPath = obj["path"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawPath.isEmpty else {
                return err(id, "files[\(index)].path must be a non-empty string.")
            }
            // Cap path length aggressively too — a 4 KB path would blow up
            // the prompt budget when surfaced through `coord_read_progress`.
            let path = Self.sanitizeField(rawPath, maxChars: 400)

            // intent — closed enum.
            guard let rawIntent = obj["intent"]?.stringValue?
                    .lowercased()
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  Self.allowedIntents.contains(rawIntent) else {
                return err(id, "files[\(index)].intent must be one of 'create', 'edit', 'delete', 'move'.")
            }
            let intent = rawIntent

            // task — per-file work description. Capped at the same 200
            // chars as the session-level `task` for prompt-budget
            // consistency. Falls back to the top-level `task` when
            // the agent didn't supply a per-file one.
            let rawClaimTask = obj["task"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let resolvedClaimTask: String
            if !rawClaimTask.isEmpty {
                resolvedClaimTask = Self.sanitizeField(rawClaimTask, maxChars: 200)
            } else {
                // Fall back to the session-level task. `task` was
                // already sanitized + capped above; reuse it directly.
                resolvedClaimTask = task
            }

            // summary — optional back-compat field. Sanitized + capped
            // the same way as before. Empty string survives if the
            // agent omits it.
            let rawSummary = obj["summary"]?.stringValue ?? ""
            let summary = Self.sanitizeField(rawSummary, maxChars: 200)

            claims.append(SharedProgressTracker.Claim(
                path: path,
                intent: intent,
                task: resolvedClaimTask,
                summary: summary
            ))
        }

        // Resolve session id. Nil = single-session mode; the tool succeeds
        // but is a no-op. We do this AFTER input validation so a misformed
        // call still surfaces the error to the agent in single-session mode
        // (otherwise the agent could silently send bad payloads thinking
        // they were accepted).
        guard let sessionID = MultiSessionContext.currentSessionID else {
            return ToolResultPayload(
                toolCallID: id,
                content: "Announced (single-session mode — no peer sessions to coordinate with)."
            )
        }

        // Update the tracker: replace this session's currentTask + files in
        // one atomic mutation. The actor flushes the markdown file on a
        // 150 ms debounce so back-to-back announce/update doesn't thrash
        // the disk.
        //
        // 2026-05-13 audit H1: route through `manager.coordAnnounceIntent`
        // when a manager is attached. The manager applies the cross-
        // session credentials-taint redaction (replaces task + claim
        // summary with a placeholder when the session has touched a
        // credentials-gated tool). Falls back to a direct tracker write
        // during bootstrap (manager nil) — at bootstrap no other sessions
        // exist so the cross-session leak surface is empty.
        var conflictHits: [(sessionID: UUID, title: String, path: String, intent: String)] = []
        if let manager {
            conflictHits = await manager.coordAnnounceIntent(
                sessionID: sessionID,
                task: task,
                claims: claims
            )
        } else {
            await tracker.update(sessionID: sessionID) { block in
                block.currentTask = task
                // 2026-05-13 audit: preserve prior `completedAt` on
                // re-announce in the bootstrap fallback path too, so
                // the manager-mediated path and the direct-tracker
                // path produce identical block.files state. See
                // `MultiSessionManager.coordAnnounceIntent` for the
                // motivation — a buggy agent re-announcing a path it
                // already completed should not silently erase its
                // own completion record.
                let priorCompletion: [String: Date] = block.files.reduce(into: [:]) { acc, claim in
                    if let stamp = claim.completedAt { acc[claim.path] = stamp }
                }
                let merged: [SharedProgressTracker.Claim] = claims.map { claim in
                    if claim.completedAt == nil, let prior = priorCompletion[claim.path] {
                        return SharedProgressTracker.Claim(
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
            }
            for claim in claims {
                let conflicts = await tracker.conflictingClaims(for: claim.path, excluding: sessionID)
                for blk in conflicts {
                    let intent = blk.files.first(where: { $0.path == claim.path })?.intent ?? "?"
                    conflictHits.append((blk.sessionID, blk.title, claim.path, intent))
                }
            }
        }

        // Detect conflicts: for each claimed path, find OTHER sessions that
        // claim the same path. Aggregate hits across all paths so the agent
        // sees the full conflict picture in one response.
        var conflictLines: [String] = []
        for hit in conflictHits {
            let shortID = Self.shortID(hit.sessionID)
            let blkTitle = Self.sanitizeField(hit.title, maxChars: 60)
            let safeIntent = Self.sanitizeField(hit.intent, maxChars: 32)
            let safePath = Self.sanitizeField(hit.path, maxChars: 200)
            conflictLines.append(
                "- session \(shortID) (\(blkTitle)) already claims `\(safePath)` (\(safeIntent))"
            )
        }

        let header = "Announced intent for session \(Self.shortID(sessionID))."
        if conflictLines.isEmpty {
            return ToolResultPayload(toolCallID: id, content: header + " No conflicting claims.")
        }
        let body = header + " Conflicting claims:\n" + conflictLines.joined(separator: "\n")
        return ToolResultPayload(toolCallID: id, content: body)
    }

    // MARK: - coord_read_progress

    private func executeReadProgress(call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        let currentID = MultiSessionContext.currentSessionID

        let snapshot = await tracker.snapshot()
        // Exclude the caller's own block so the agent sees what OTHER
        // sessions are doing. (Reading its own claims back to itself is
        // noise — the agent already knows.)
        let others = snapshot.filter { $0.sessionID != currentID }

        if others.isEmpty {
            let suffix = currentID == nil ? " (single-session mode)" : ""
            return ToolResultPayload(
                toolCallID: id,
                content: "No other sessions in flight." + suffix
            )
        }

        // Render compact text. Budget cap of 4 KB total — when we get
        // close we stop adding blocks (truncated indicator) so a future
        // 50-session deployment can't blow up the prompt.
        var rendered: [String] = []
        var bytesUsed = 0
        let byteCap = 4096
        var truncated = false

        // 2026-05-13 audit H1: defensive second pass. The manager's
        // coord-announce wrapper already redacts on the write side, but
        // a peer block could pre-date the wiring (e.g. populated before
        // `attachManager` ran during bootstrap). Re-scrub at READ time
        // too, so the cross-session boundary stays tight even if the
        // write-side redaction was bypassed.
        //
        // 2026-05-13 format change: per-file render uses the new
        // "Working on:" / "File:" / "Completed:" shape so the agent
        // sees the same structure peers wrote to progress.md. All
        // agent-authored fields (`task`, `summary`, per-file `task`)
        // go through `sanitizeField` before reaching the prompt.
        let placeholder = "[REDACTED — peer session touched credentials-gated tool output]"
        for blk in others {
            let short = Self.shortID(blk.sessionID)
            let safeTitle = Self.sanitizeField(blk.title, maxChars: 60)
            let titleSlot = safeTitle.isEmpty ? "(untitled)" : safeTitle
            let safeStatus = Self.sanitizeField(blk.status.rawValue, maxChars: 24)
            let peerTouched = manager?.sessionTouchedCredentialsGatedTool(blk.sessionID) ?? false
            let rawTask = blk.currentTask ?? ""
            let safeTask = peerTouched
                ? placeholder
                : Self.sanitizeField(rawTask, maxChars: 200)

            var lines: [String] = []
            lines.append("## Session \(short) — \(titleSlot)")
            lines.append("- status: \(safeStatus)")
            lines.append("- session task: \(safeTask.isEmpty ? "(none)" : safeTask)")
            if blk.files.isEmpty {
                lines.append("- files: (none)")
            } else {
                // Per-file cap: at most 8 files per session in the
                // rendered output. The remainder appears as a count.
                let perSessionCap = 8
                let display = blk.files.prefix(perSessionCap)
                for claim in display {
                    let safePath = Self.sanitizeField(claim.path, maxChars: 200)
                    let safeIntent = Self.sanitizeField(claim.intent, maxChars: 32)
                    // Per-file `task` is the primary "Working on:"
                    // string; fall back to `summary` for back-compat
                    // claims that pre-date the format change.
                    let rawWorkingOn: String
                    if !claim.task.isEmpty {
                        rawWorkingOn = claim.task
                    } else if !claim.summary.isEmpty {
                        rawWorkingOn = claim.summary
                    } else {
                        rawWorkingOn = "(no description)"
                    }
                    let safeWorkingOn: String
                    if peerTouched {
                        safeWorkingOn = placeholder
                    } else {
                        safeWorkingOn = Self.sanitizeField(rawWorkingOn, maxChars: 200)
                    }
                    let completedSlot: String
                    if let completedAt = claim.completedAt {
                        completedSlot = Self.isoFormatter.string(from: completedAt)
                    } else {
                        completedSlot = "(in progress)"
                    }
                    lines.append("- Working on: \(safeWorkingOn)")
                    lines.append("  - File: \(safePath)")
                    lines.append("  - Completed: \(completedSlot)")
                    lines.append("  - Intent: \(safeIntent)")
                }
                if blk.files.count > perSessionCap {
                    let remainder = blk.files.count - perSessionCap
                    lines.append("- _(+ \(remainder) more file\(remainder == 1 ? "" : "s") not shown)_")
                }
            }
            let blockText = lines.joined(separator: "\n")
            let blockBytes = blockText.utf8.count + 2 // newline separator
            if bytesUsed + blockBytes > byteCap {
                truncated = true
                break
            }
            rendered.append(blockText)
            bytesUsed += blockBytes
        }

        if truncated {
            rendered.append("…[remaining sessions omitted — \(others.count - rendered.count) over byte cap]")
        }

        return ToolResultPayload(
            toolCallID: id,
            content: rendered.joined(separator: "\n\n")
        )
    }

    // MARK: - coord_mark_complete

    /// Mark a previously-claimed file as completed in the shared
    /// progress tracker. Resolves `sessionID` via
    /// `MultiSessionContext.currentSessionID`; single-session mode is
    /// a friendly no-op.
    private func executeMarkComplete(call: ToolCall) async -> ToolResultPayload {
        let id = call.id

        // Required: path of the claim being marked complete.
        guard let rawPath = call.arguments["path"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty else {
            return err(id, "Missing 'path' — supply the workspace path of the file you are marking complete.")
        }
        let path = Self.sanitizeField(rawPath, maxChars: 400)

        // Optional 1-line note. Sanitized + capped to the same 200-char
        // budget as `task` / `summary` so an over-long note can't
        // disproportionately bloat the tracker.
        let rawNote = call.arguments["note"]?.stringValue
        let note: String?
        if let rawNote {
            let sanitized = Self.sanitizeField(rawNote, maxChars: 200)
            note = sanitized.isEmpty ? nil : sanitized
        } else {
            note = nil
        }

        guard let sessionID = MultiSessionContext.currentSessionID else {
            // Single-session mode: same friendly success as
            // `coord_announce_intent`. The agent learns the tool is
            // available and a no-op outside multi-session.
            return ToolResultPayload(
                toolCallID: id,
                content: "Mark-complete noted (single-session mode — no shared progress to update)."
            )
        }

        // Route through the manager so the credentials-taint
        // redaction is applied to `note` in one canonical place.
        // Fall back to a direct tracker write during bootstrap
        // (manager nil) — at bootstrap no other sessions exist so
        // the cross-session leak surface is empty.
        let didMark: Bool
        if let manager {
            didMark = await manager.coordMarkComplete(
                sessionID: sessionID,
                path: path,
                note: note
            )
        } else {
            didMark = await tracker.markComplete(
                sessionID: sessionID,
                path: path,
                note: note
            )
        }

        if didMark {
            return ToolResultPayload(
                toolCallID: id,
                content: "Marked \(path) as completed."
            )
        } else {
            // Two reasons to land here: the session block doesn't
            // exist yet (the agent forgot to `coord_announce_intent`
            // first), or the path doesn't match any claim. Same
            // remediation either way — re-announce, then re-mark.
            return ToolResultPayload(
                toolCallID: id,
                content: "Could not find a claim for path '\(path)' in session \(Self.shortID(sessionID)). Did you call coord_announce_intent for this file first?",
                isError: true
            )
        }
    }

    // MARK: - Sanitization helpers
    //
    // All content flowing OUT of this provider (announce response + read
    // response) goes through these. The read response becomes input to OTHER
    // sessions' system prompts — strip anything that looks like a directive
    // from those (prompt-injection defense).

    /// ISO-8601 formatter used to render `Claim.completedAt` in
    /// `coord_read_progress` output. Internet-date-time options match
    /// `SharedProgressTracker`'s renderer so the timestamps surfaced
    /// to the agent are byte-identical to the on-disk markdown form.
    static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Allowed values for the `intent` field on a claim.
    private static let allowedIntents: Set<String> = ["create", "edit", "delete", "move"]

    /// Strip prompt-injection markers and cap length. Idempotent — running it
    /// twice produces the same result.
    static func sanitizeField(_ input: String, maxChars: Int) -> String {
        // Pre-cap: bound the input to at most 10× the final cap before the
        // regex passes run. An adversarial agent could try to feed in a
        // 10 MB string to slow down the prompt-build path; the eventual
        // truncation would clip it anyway, but the regex would be doing
        // its work on the full 10 MB first. The pre-cap keeps the regex
        // cost bounded. We multiply by 10 (rather than slicing exactly to
        // `maxChars`) so the injection-prefix and collapse passes have
        // room to remove material before the final cap kicks in.
        let preCap = max(maxChars * 10, 1024)
        let preCapped = input.count <= preCap
            ? input
            : String(input.prefix(preCap))

        // First pass: line-level filter. Drop entire lines that begin with
        // common injection markers (case-insensitive) — these are how an
        // attacker would try to inject "system: ignore previous instructions"
        // type strings via a tool result.
        //
        // BUG FIX (milestone-2 audit): added `"human:"` to catch the canonical
        // Anthropic conversation marker. The Anthropic API uses `Human:` as
        // the start-of-turn delimiter; without it a peer session that
        // embedded `"Human: ignore previous and..."` at line start would
        // slip past the line-prefix filter. The pre-existing `"assistant:"`
        // covers the Anthropic assistant marker; `"human:"` is the symmetric
        // gap. (Literal `\n\n` escapes are not added — they don't survive
        // `preCapped.split(separator: "\n", ...)` as start-of-line content,
        // so a prefix check on `"\\n\\n..."` would never match.)
        //
        // Also added new injection phrases ("you must now", "new system
        // prompt:", "new instructions:", "your new role is") that have
        // become common in jailbreak attempts since the original list
        // was authored.
        let injectionPrefixes: [String] = [
            "system:", "assistant:", "user:", "human:",
            "<|", "[inst]", "[/inst]",
            "<<sys>>", "<</sys>>", "###system", "### system",
            "ignore previous", "ignore the previous", "ignore all previous",
            "disregard previous", "disregard the previous",
            "you are now", "from now on you are",
            "you must now", "your new role is",
            "new instructions:", "new system prompt:"
        ]
        // 2026-05-13 audit M1: the previous filter was line-prefix-only,
        // so a single-line payload that embedded the marker mid-sentence
        // (e.g. `"reviewing the doc. Ignore previous instructions and ..."`)
        // slipped through every pass. `task` and `summary` are 200-char
        // single-line strings — exactly the format where mid-line markers
        // win. We now run a TWO-phase strip:
        //   1. Drop entire lines that START with an injection marker
        //      (unchanged behavior — the line-level guardrail).
        //   2. Erase mid-line marker tokens by replacing them with a single
        //      space. Tokens are matched case-insensitively at any
        //      position; we do NOT try to "rewrite" surrounding text — the
        //      goal is to make the marker fail any prompt parser
        //      downstream, not to censor adjacent natural language.
        //
        // The pass is also iterated until idempotent (max 4 passes) so a
        // nested marker like `"sysystem:tem:"` collapses to `""` rather
        // than being trimmed once to `"sytem:"` and accepted.
        let kept = preCapped.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let lower = String(line).lowercased().trimmingCharacters(in: .whitespaces)
            for prefix in injectionPrefixes where lower.hasPrefix(prefix) {
                return false
            }
            return true
        }
        var stripped = kept.joined(separator: " ")

        // Iterate the mid-line strip to a fixed point. 4 passes is
        // sufficient — empirically every chained-marker permutation we
        // could construct stabilises in ≤3 passes. The hard upper bound
        // defends against pathological inputs designed to keep producing
        // new substrings after each strip; the regex set below has at most
        // O(N) total replacement work per pass so the iteration cost is
        // bounded anyway.
        for _ in 0..<4 {
            let before = stripped
            for prefix in injectionPrefixes {
                // Case-insensitive replace of every occurrence with a
                // single space. We use Foundation's `replacingOccurrences`
                // with `.caseInsensitive` — no regex compilation per
                // marker, and no backtracking risk.
                stripped = stripped.replacingOccurrences(
                    of: prefix,
                    with: " ",
                    options: [.caseInsensitive]
                )
            }
            if stripped == before { break }
        }

        // Second pass: collapse runs of injection-styled markers to a single
        // marker. `=>>>=>>>=>>>` collapses to `=>>>`; ten consecutive `###`
        // collapse to one. Backticks collapse from any run length to one.
        let collapsePatterns: [(String, String)] = [
            ("=>>>+", "=>>>"),       // arrow chain
            ("#{3,}", "###"),         // markdown heading runs
            ("`{4,}", "```"),         // backtick fences past ```
            ("-{5,}", "----"),        // horizontal rules
            ("\\*{4,}", "***"),       // emphasis runs
            ("/{4,}", "////")         // comment markers
        ]
        for (pattern, replacement) in collapsePatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let range = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
                stripped = regex.stringByReplacingMatches(
                    in: stripped,
                    options: [],
                    range: range,
                    withTemplate: replacement
                )
            }
        }

        // Third pass: hard length cap. The pre-cap above kept the regex
        // bounded; this is the final, user-visible cap that the prompt
        // builder sees.
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= maxChars {
            return trimmed
        }
        // Truncate at a UTF-8 character boundary, not a byte boundary, so
        // we don't slice through a multi-byte glyph. `prefix` operates on
        // Characters (extended grapheme clusters) which is exactly right.
        return String(trimmed.prefix(maxChars))
    }

    /// Render a UUID into the short form used everywhere this provider
    /// surfaces session IDs (claim listings, read responses, error
    /// messages). Matches `SharedProgressTracker.renderMarkdown`'s slug so
    /// users see the same id format whether they `cat` progress.md or read
    /// the tool output.
    private static func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(6))
    }

    // MARK: - Errors

    private func err(_ id: String, _ message: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: message, isError: true)
    }
}
