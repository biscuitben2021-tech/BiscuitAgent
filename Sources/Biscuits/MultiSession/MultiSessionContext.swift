import Foundation

// MARK: - Multi-Session Context (Task-local)
//
// Exposes the *currently executing* session's ID to any nested code path that
// needs it — primarily subagents (Wide research workers, collaboration
// handoffs, self-healing executor) that need to announce their progress under
// the parent session's `progress.md` block instead of opening a stray one.
//
// Implemented as a `@TaskLocal` because the inheritance is structurally
// correct: a `Task { ... }` started inside another task inherits its task
// locals automatically, so a subagent spawned from within a session's task
// tree sees the right session ID without anyone having to thread it through
// explicitly. (`Task.detached { ... }` does NOT inherit — callers that detach
// should wrap their detached work in `withSession(_:body:)` to re-bind the
// session ID manually.)
//
// Phase A: the property exists, but no code path binds or reads it yet. Phase
// E wires the actual writes (from `MultiSessionManager.sendMessage`) and reads
// (from `MultiSessionCoordinationToolProvider` + subagent fan-out).
enum MultiSessionContext {
    /// The session ID for the task currently being executed. Nil means either
    /// (a) multi-session mode is off, or (b) the caller is outside any
    /// session's task tree (e.g. a one-shot background job).
    @TaskLocal static var currentSessionID: UUID?

    /// Run `body` with the multi-session task-local pinned to `id`. Convenience
    /// wrapper around `$currentSessionID.withValue(...)` so callsites don't
    /// have to reach for the projected value directly.
    ///
    /// - Parameter id: the session whose progress block any inner-task
    ///   coordination calls should attribute their writes to.
    /// - Parameter body: the work to run with the binding active.
    static func withSession<T>(_ id: UUID, body: () async throws -> T) async rethrows -> T {
        try await $currentSessionID.withValue(id) {
            try await body()
        }
    }

    /// Optional-friendly overload. When `id == nil`, the binding is skipped
    /// and `body` runs in whatever multi-session context the caller already
    /// had (typically nil, but could be a parent's binding if the caller
    /// is itself running inside a nested withSession).
    ///
    /// BUG FIX (milestone-2 audit): Phase E callers (e.g. `WideResearchRunner`)
    /// hand-rolled their own `if let parentSessionID { withSession(...) } else
    /// { invoke() }` pattern because the non-optional `withSession(_:body:)`
    /// can't take a `UUID?`. Every additional subagent / fan-out callsite
    /// would have to repeat the same pattern, and it's the kind of small
    /// fork-in-the-road code that drifts. Surfacing an optional overload
    /// here keeps the call site single-branch and matches the documented
    /// "nil = no-op pass-through" semantics referenced in audit milestone-2.
    static func withSession<T>(_ id: UUID?, body: () async throws -> T) async rethrows -> T {
        if let id {
            return try await $currentSessionID.withValue(id) {
                try await body()
            }
        }
        return try await body()
    }
}
