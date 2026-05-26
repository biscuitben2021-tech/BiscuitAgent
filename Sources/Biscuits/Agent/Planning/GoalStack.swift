import Foundation
import Combine

// MARK: - Goal Stack
//
// A hierarchical goal tree that lives alongside `AutonomousAgentLoop`'s flat
// `tasks` array. Where the flat list answers "what's the linear queue of work
// I'm walking through", the goal stack answers "what's the *tree* of intent"
// — root → first-level children mirroring `tasks` 1:1, with the LLM free to
// `goal_push` deeper sub-goals at runtime.
//
// Two callers drive the same shared instance:
//
//   1. `GoalStackProvider` exposes goal_push / goal_pop / goal_backtrack /
//      goal_status to the model so it can voluntarily decompose work as it
//      goes (Manus-style "I should split this into sub-tasks first").
//   2. `AutonomousAgentLoop` calls into the stack directly when a leaf goal
//      blows its per-task error budget — it walks the tree to find the
//      nearest ancestor with a still-pending sibling, marks the dead subtree
//      `.abandoned`, and records a lesson via `BacktrackLessonsStore`. No
//      model round-trip needed for the pivot.
//
// Storage is a flat `[UUID: Goal]` dictionary plus a `rootID` and a `cursorID`.
// Tree topology lives inside each `Goal` via `parentID` / `childIDs`. This
// matches the storage idiom used by `MemoryGraph` and `AgentEventStore` in
// this codebase: O(1) lookup by id (which every LLM tool call ships) without
// the recursive-Codable headache that nested struct trees create.
//
// Not a Swift `actor` — every caller (the loop, the provider, SwiftUI views)
// is already on the main actor and adding `await` everywhere serves no
// concurrency goal. `@MainActor final class GoalStack: ObservableObject`
// matches `PlanFileManager` / `PermissionMatrix` / the loop itself.

@MainActor
final class GoalStack: ObservableObject {

    // MARK: - Types

    struct Goal: Identifiable, Equatable, Hashable {
        let id: UUID
        var description: String
        var status: Status
        let parentID: UUID?
        /// Sibling order matters — the loop and the tree view both walk
        /// children depth-first in this order.
        var childIDs: [UUID]
        /// Append-only history of attempts at satisfying this goal. Each
        /// strategy switch (whether driven by the model or by an automatic
        /// backtrack) appends a new `Attempt`.
        var attempts: [Attempt]
        var constraints: [String]
        var result: String?
        /// Counter the loop bumps every time an error fires inside this
        /// subtree. Used to drive automatic backtrack on budget exhaustion.
        var errorCount: Int
        let createdAt: Date
        var updatedAt: Date

        enum Status: String, Codable, Equatable, Hashable {
            case pending
            case inProgress = "in_progress"
            case completed
            case failed
            case abandoned
        }

        var statusIcon: String {
            switch status {
            case .pending: return "○"
            case .inProgress: return "◐"
            case .completed: return "●"
            case .failed: return "✗"
            case .abandoned: return "⊘"
            }
        }
    }

    struct Attempt: Identifiable, Equatable, Hashable, Codable {
        let id: UUID
        let strategy: String
        let startedAt: Date
        var endedAt: Date?
        var outcome: Outcome
        var error: String?
        var lessonLearned: String?

        enum Outcome: String, Codable, Equatable, Hashable {
            case succeeded
            case failed
            case abandoned
        }
    }

    // MARK: - Published State

    /// Flat map of every goal currently in the tree, keyed by id. SwiftUI
    /// views observe this so the activity panel re-renders the moment any
    /// caller mutates a node.
    @Published private(set) var goals: [UUID: Goal] = [:]
    /// Root of the tree. `nil` until `bootstrap` is called.
    @Published private(set) var rootID: UUID?
    /// Where the loop / model "is" right now. Drives the cursor highlight in
    /// `TaskProgressView` and the default `parentID` for `goal_push` calls.
    @Published private(set) var cursorID: UUID?

    // MARK: - Bootstrap / reset

    /// Wipe everything and seed a fresh tree: a root goal whose description
    /// is the overall plan, plus N children matching the loop's flat task
    /// list 1:1. Cursor lands on the first child so the loop's `currentTaskIndex`
    /// and `cursorID` start aligned.
    @discardableResult
    func bootstrap(rootDescription: String, childDescriptions: [String]) -> Goal {
        let now = Date()
        goals.removeAll()
        rootID = nil
        cursorID = nil

        let root = Goal(
            id: UUID(),
            description: rootDescription,
            status: .inProgress,
            parentID: nil,
            childIDs: [],
            attempts: [],
            constraints: [],
            result: nil,
            errorCount: 0,
            createdAt: now,
            updatedAt: now
        )
        goals[root.id] = root
        rootID = root.id

        var childIDs: [UUID] = []
        for desc in childDescriptions {
            let child = Goal(
                id: UUID(),
                description: desc,
                status: .pending,
                parentID: root.id,
                childIDs: [],
                attempts: [],
                constraints: [],
                result: nil,
                errorCount: 0,
                createdAt: now,
                updatedAt: now
            )
            goals[child.id] = child
            childIDs.append(child.id)
        }
        // BUG FIX: avoid the force-unwrap on `goals[root.id]!`. We have the
        // `root` local in scope already and just inserted it three lines up,
        // but if a future refactor moves the insertion the force-unwrap
        // becomes a crash. Use the local directly.
        var rootCopy = root
        rootCopy.childIDs = childIDs
        goals[root.id] = rootCopy

        cursorID = childIDs.first ?? root.id
        return rootCopy
    }

    /// Drop the entire tree. Called from `cancel()` after the loop has
    /// flipped every non-terminal goal to `.abandoned` — the next
    /// autonomous run starts from a clean slate.
    func reset() {
        goals.removeAll()
        rootID = nil
        cursorID = nil
    }

    // MARK: - Mutation

    /// Push a new sub-goal under `parentID` (or the current cursor if nil).
    /// Marks the parent `.inProgress` and moves the cursor onto the new
    /// child. Returns the freshly-created goal so the provider can echo its
    /// id back to the LLM.
    @discardableResult
    func push(parentID explicitParent: UUID? = nil,
              description: String,
              constraints: [String] = []) -> Goal? {
        let parentID = explicitParent ?? cursorID
        guard let parentID, var parent = goals[parentID] else { return nil }

        let now = Date()
        let child = Goal(
            id: UUID(),
            description: description,
            status: .pending,
            parentID: parent.id,
            childIDs: [],
            attempts: [],
            constraints: constraints,
            result: nil,
            errorCount: 0,
            createdAt: now,
            updatedAt: now
        )
        goals[child.id] = child

        parent.childIDs.append(child.id)
        if parent.status == .pending { parent.status = .inProgress }
        parent.updatedAt = now
        goals[parent.id] = parent

        cursorID = child.id
        return child
    }

    /// Close the cursor goal with `outcome`, optionally attaching a result
    /// string, then move the cursor to the parent. If all of the parent's
    /// children are now terminal, the parent is auto-promoted to `.completed`
    /// (or `.failed` if any child failed). Returns the new cursor goal so the
    /// provider can echo its description back to the LLM.
    @discardableResult
    func pop(outcome: Goal.Status, result: String? = nil) -> Goal? {
        guard let cursorID, var current = goals[cursorID] else { return nil }
        let now = Date()
        current.status = outcome
        if let result { current.result = result }
        current.updatedAt = now
        goals[current.id] = current

        guard let parentID = current.parentID, var parent = goals[parentID] else {
            // Popped the root — leave the cursor on it so subsequent calls
            // don't crash, but the run is effectively over.
            return current
        }
        // BUG FIX (MED-3): the previous implementation treated missing
        // children (dangling IDs in `parent.childIDs` that weren't in
        // `goals`) as TERMINAL, which combined with `anyFailed` returning
        // false for missing children would silently auto-promote a parent
        // whose entire child list had been lost (e.g. via a tampered
        // persisted snapshot) to `.completed` — reporting success without
        // doing any work. Treat dangling children as a hard failure so
        // recovery is visible and the autonomous loop doesn't false-success.
        var sawDangling = false
        let allTerminal = parent.childIDs.allSatisfy { id in
            guard let child = goals[id] else {
                BiscuitsLog.assistant.warning("GoalStack: dangling childID \(id.uuidString, privacy: .public) under parent \(parent.id.uuidString, privacy: .public) — treating as failed")
                sawDangling = true
                return false
            }
            return child.status == .completed
                || child.status == .failed
                || child.status == .abandoned
        }
        if allTerminal {
            let anyFailedOrAbandoned = parent.childIDs.contains { id in
                guard let child = goals[id] else { return false }
                return child.status == .failed || child.status == .abandoned
            }
            parent.status = anyFailedOrAbandoned ? .failed : .completed
            parent.updatedAt = now
            goals[parent.id] = parent
        } else if sawDangling {
            // Not all terminal because at least one child was missing.
            // Mark the parent failed so the autonomous loop notices.
            parent.status = .failed
            parent.updatedAt = now
            goals[parent.id] = parent
        }

        self.cursorID = parent.id
        return parent
    }

    /// Walk from the current cursor up to `ancestorID`, marking every
    /// intermediate goal `.abandoned` and appending a per-step `Attempt`
    /// recording the abandonment reason. The cursor lands on the ancestor.
    /// Returns the ancestor so callers can decide what to do next.
    @discardableResult
    func backtrack(to ancestorID: UUID, reason: String) -> Goal? {
        guard let cursorID, goals[ancestorID] != nil else { return nil }
        let path = pathToRoot(from: cursorID)
        // Walk from cursor → ancestor (exclusive). Anything below the
        // ancestor in the path gets abandoned with an Attempt entry.
        let now = Date()
        for goal in path {
            if goal.id == ancestorID { break }
            var copy = goal
            copy.status = .abandoned
            let attempt = Attempt(
                id: UUID(),
                strategy: copy.attempts.last?.strategy ?? "default",
                startedAt: copy.attempts.last?.startedAt ?? copy.createdAt,
                endedAt: now,
                outcome: .abandoned,
                error: reason,
                lessonLearned: nil
            )
            copy.attempts.append(attempt)
            copy.updatedAt = now
            goals[copy.id] = copy
        }
        // Ancestor is back in play.
        if var ancestor = goals[ancestorID] {
            ancestor.status = .inProgress
            ancestor.updatedAt = now
            goals[ancestorID] = ancestor
        }
        self.cursorID = ancestorID
        return goals[ancestorID]
    }

    /// Bump the error counter on a single goal. Called by the loop right
    /// before it consults `nearestSiblingBearingAncestor` to decide whether
    /// the per-task budget is exhausted.
    func recordError(goalID: UUID) {
        guard var goal = goals[goalID] else { return }
        goal.errorCount += 1
        goal.updatedAt = Date()
        goals[goalID] = goal
    }

    /// Append a new attempt to a goal. Used both directly (the loop records
    /// each new strategy) and indirectly (backtrack auto-appends an
    /// abandonment attempt for each goal in the path).
    func appendAttempt(goalID: UUID, _ attempt: Attempt) {
        guard var goal = goals[goalID] else { return }
        goal.attempts.append(attempt)
        goal.updatedAt = Date()
        goals[goalID] = goal
    }

    /// Point mutator for status — used by the loop's "mirror tasks[i].status
    /// into the tree" hook so the tree view stays in sync without the loop
    /// having to know about cursor logic.
    func markStatus(id: UUID, _ status: Goal.Status) {
        guard var goal = goals[id] else { return }
        goal.status = status
        goal.updatedAt = Date()
        goals[id] = goal
    }

    /// Attach a result string. Mostly used by the LLM tool path; the loop
    /// folds results into the goal via `markStatus + setResult` after each
    /// task completes.
    func setResult(id: UUID, _ result: String) {
        guard var goal = goals[id] else { return }
        goal.result = result
        goal.updatedAt = Date()
        goals[id] = goal
    }

    /// Move the cursor explicitly. The loop calls this whenever
    /// `currentTaskIndex` advances so the tree view's highlight follows
    /// the active task.
    func setCursor(_ id: UUID) {
        guard goals[id] != nil else { return }
        cursorID = id
    }

    // MARK: - Read

    func current() -> Goal? {
        guard let cursorID else { return nil }
        return goals[cursorID]
    }

    func goal(id: UUID) -> Goal? {
        goals[id]
    }

    /// Walk parent links from a starting goal up to the root, returning the
    /// path inclusive of both ends. The first element is the starting goal,
    /// the last element is the root.
    func pathToRoot(from id: UUID?) -> [Goal] {
        var path: [Goal] = []
        var cursor = id
        // BUG FIX: defend against a malformed parent chain (introduced by a
        // tampered persisted snapshot) that forms a cycle. Without the
        // visited set this loop runs forever and hangs the main actor.
        var visited: Set<UUID> = []
        while let cid = cursor, let g = goals[cid] {
            if !visited.insert(cid).inserted { break }
            path.append(g)
            cursor = g.parentID
        }
        return path
    }

    /// Recursive depth-first walk over a subtree, returning every goal
    /// reachable from `id` (inclusive). Used by the renderer and by tests.
    func subtree(of id: UUID) -> [Goal] {
        // BUG FIX: replace naive recursion with an iterative DFS that tracks
        // visited nodes. A cycle in `childIDs` (e.g. from a tampered persisted
        // snapshot) would previously recurse forever and overflow the stack.
        var visited: Set<UUID> = []
        var out: [Goal] = []
        var stack: [UUID] = [id]
        while let next = stack.popLast() {
            guard !visited.contains(next), let goal = goals[next] else { continue }
            visited.insert(next)
            out.append(goal)
            // Preserve sibling order in depth-first output by pushing in reverse.
            for childID in goal.childIDs.reversed() {
                if !visited.contains(childID) { stack.append(childID) }
            }
        }
        return out
    }

    /// Every goal in the tree that has no children. The loop / view never
    /// quite needs this in the steady state, but tests do — kept exposed
    /// because the spec calls for it explicitly.
    func leaves() -> [Goal] {
        guard let rootID else { return [] }
        return subtree(of: rootID).filter { $0.childIDs.isEmpty }
    }

    /// Find the next leaf goal in depth-first order whose status is
    /// `.pending`, starting after `afterID` (or from the beginning if nil).
    /// Used as a fallback when the loop wants to know "where should I be
    /// after a backtrack" — though in practice the loop drives off its own
    /// `currentTaskIndex` and the tree just mirrors it.
    func nextPendingLeaf(after afterID: UUID? = nil) -> Goal? {
        guard let rootID else { return nil }
        let walk = subtree(of: rootID)
        var seenAfter = afterID == nil
        for g in walk where g.childIDs.isEmpty {
            if !seenAfter {
                if g.id == afterID { seenAfter = true }
                continue
            }
            if g.status == .pending { return g }
        }
        return nil
    }

    /// Walk from `id` up to the root looking for an ancestor that still has
    /// at least one `.pending` direct child *other than* the path we came in
    /// on. This is the in-process auto-backtrack target — when a leaf
    /// exhausts its error budget, the loop pivots up to the nearest such
    /// ancestor and the model picks the next sibling on its next turn.
    func nearestSiblingBearingAncestor(of id: UUID) -> Goal? {
        var cursor: UUID? = id
        // The "previous" id we came up from — its sibling slot doesn't count
        // as an unexplored option (it's the one that just blew up).
        var prevID: UUID? = nil
        // BUG FIX: defend against a parent-pointer cycle in a tampered
        // persisted tree by tracking visited ancestors.
        var visited: Set<UUID> = []
        while let cid = cursor, let goal = goals[cid] {
            if !visited.insert(cid).inserted { break }
            if let prev = prevID {
                // Check siblings of `prev` under `goal` (i.e., goal.childIDs).
                let pendingSiblings = goal.childIDs.contains { childID in
                    guard childID != prev, let child = goals[childID] else { return false }
                    return child.status == .pending
                }
                if pendingSiblings { return goal }
            }
            prevID = cid
            cursor = goal.parentID
        }
        return nil
    }

    // MARK: - Markdown rendering

    /// Pretty-printed indented tree, used by the `goal_status` tool. The
    /// model sees this verbatim, so the format prioritises clarity over
    /// machine-parsability: a leading status icon, the description, the
    /// goal id (so the model can pass it to `goal_backtrack`), and a `>`
    /// arrow on the cursor row.
    func renderMarkdown() -> String {
        guard let rootID, let root = goals[rootID] else { return "(no active plan)" }
        var lines: [String] = []
        // BUG FIX: visited-set guard threaded through so a cycle in `childIDs`
        // (from a tampered persisted snapshot) does not recurse forever.
        var visited: Set<UUID> = []
        renderNode(root, depth: 0, lines: &lines, visited: &visited)
        return lines.joined(separator: "\n")
    }

    private func renderNode(_ goal: Goal, depth: Int, lines: inout [String], visited: inout Set<UUID>) {
        if !visited.insert(goal.id).inserted { return }
        let indent = String(repeating: "  ", count: depth)
        let cursorMark = (goal.id == cursorID) ? "> " : "  "
        var line = "\(indent)\(cursorMark)\(goal.statusIcon) \(goal.description) [\(goal.id.uuidString.prefix(8))]"
        if goal.errorCount > 0 { line += " (\(goal.errorCount) err)" }
        if goal.attempts.count > 1 { line += " (×\(goal.attempts.count))" }
        lines.append(line)
        for childID in goal.childIDs {
            if let child = goals[childID] {
                renderNode(child, depth: depth + 1, lines: &lines, visited: &visited)
            }
        }
    }

    // MARK: - Persistence round-trip

    /// Render the entire tree as a single recursive `PersistedGoal` for
    /// `AutonomousLoopSnapshot`. Returns nil if no plan is active.
    func snapshotPersistedTree() -> PersistedGoal? {
        guard let rootID, let root = goals[rootID] else { return nil }
        // BUG FIX: defend persist-time recursion against any cycle (defensive
        // — push/pop can't create one today, but `installNode` could after a
        // tampered-snapshot restore + snapshot round trip).
        var visited: Set<UUID> = []
        return persistNode(root, visited: &visited)
    }

    private func persistNode(_ goal: Goal, visited: inout Set<UUID>) -> PersistedGoal {
        visited.insert(goal.id)
        return PersistedGoal(
            id: goal.id,
            description: goal.description,
            status: goal.status.rawValue,
            parentID: goal.parentID,
            children: goal.childIDs.compactMap { childID -> PersistedGoal? in
                guard !visited.contains(childID), let child = goals[childID] else { return nil }
                return persistNode(child, visited: &visited)
            },
            attempts: goal.attempts.map { a in
                PersistedAttempt(
                    id: a.id,
                    strategy: a.strategy,
                    startedAt: a.startedAt,
                    endedAt: a.endedAt,
                    outcome: a.outcome.rawValue,
                    error: a.error,
                    lessonLearned: a.lessonLearned
                )
            },
            constraints: goal.constraints,
            result: goal.result,
            errorCount: goal.errorCount,
            createdAt: goal.createdAt,
            updatedAt: goal.updatedAt
        )
    }

    /// Restore the tree from a persisted snapshot, then position the cursor.
    /// Used by the resume-after-crash path.
    func restore(from persisted: PersistedGoal, cursorID: UUID?) {
        goals.removeAll()
        rootID = nil
        self.cursorID = nil

        // BUG FIX: visited set defends against a tampered snapshot whose
        // children list contains a cycle or a duplicate id reference. The
        // previous unbounded recursion would stack-overflow the main actor
        // on a malformed snapshot.
        var visited: Set<UUID> = []
        installNode(persisted, visited: &visited)
        rootID = persisted.id

        if let cursorID, goals[cursorID] != nil {
            self.cursorID = cursorID
        } else {
            self.cursorID = persisted.id
        }
    }

    private func installNode(_ persisted: PersistedGoal, visited: inout Set<UUID>) {
        // Cycle / duplicate-id guard. First sighting wins; subsequent re-installs
        // of the same id are ignored to keep the in-memory tree finite.
        if !visited.insert(persisted.id).inserted { return }
        // Pre-filter the recorded `childIDs` so we don't leave dangling
        // references to children that the cycle guard refuses to install.
        let safeChildIDs: [UUID] = persisted.children.compactMap { child in
            visited.contains(child.id) ? nil : child.id
        }
        let goal = Goal(
            id: persisted.id,
            description: persisted.description,
            status: Goal.Status(rawValue: persisted.status) ?? .pending,
            parentID: persisted.parentID,
            childIDs: safeChildIDs,
            attempts: persisted.attempts.map { p in
                Attempt(
                    id: p.id,
                    strategy: p.strategy,
                    startedAt: p.startedAt,
                    endedAt: p.endedAt,
                    outcome: Attempt.Outcome(rawValue: p.outcome) ?? .failed,
                    error: p.error,
                    lessonLearned: p.lessonLearned
                )
            },
            constraints: persisted.constraints,
            result: persisted.result,
            errorCount: persisted.errorCount,
            createdAt: persisted.createdAt,
            updatedAt: persisted.updatedAt
        )
        goals[goal.id] = goal
        for child in persisted.children where !visited.contains(child.id) {
            installNode(child, visited: &visited)
        }
    }
}
