import XCTest
@testable import Biscuits

/// Tests for `GoalStack`. A tampered persisted snapshot could form a cycle in
/// either the `parentID` chain (broken `pathToRoot` / `nearestSiblingBearingAncestor`)
/// or the `childIDs` list (broken `subtree` / `renderNode` / `persistNode` /
/// `installNode`). Without visited-set guards on every recursion these
/// methods would loop forever and hang the main actor or stack-overflow.
///
/// Additionally, `installNode` was hardened to strip dangling child references
/// — children that the cycle guard refuses to install would otherwise leave
/// the parent pointing at a non-existent UUID.
@MainActor
final class GoalStackTests: XCTestCase {

    // MARK: - Helpers

    private func makeStack(children: [String] = ["child A", "child B", "child C"]) -> GoalStack {
        let stack = GoalStack()
        _ = stack.bootstrap(rootDescription: "root", childDescriptions: children)
        return stack
    }

    private func persistedAttempt() -> PersistedAttempt {
        PersistedAttempt(id: UUID(), strategy: "default", startedAt: Date(),
                         endedAt: nil, outcome: "failed", error: nil, lessonLearned: nil)
    }

    private func persistedGoal(id: UUID = UUID(), description: String = "g",
                               status: String = "pending", parentID: UUID? = nil,
                               children: [PersistedGoal] = []) -> PersistedGoal {
        PersistedGoal(
            id: id, description: description, status: status, parentID: parentID,
            children: children, attempts: [], constraints: [], result: nil,
            errorCount: 0, createdAt: Date(), updatedAt: Date()
        )
    }

    // MARK: - Bootstrap sanity

    func testBootstrapWiresRootAndChildren() {
        let stack = makeStack(children: ["a", "b"])
        XCTAssertNotNil(stack.rootID)
        let root = stack.goal(id: stack.rootID!)!
        XCTAssertEqual(root.childIDs.count, 2)
        XCTAssertEqual(root.status, .inProgress)
        XCTAssertNotNil(stack.cursorID)
        XCTAssertEqual(stack.current()?.description, "a")
    }

    func testResetClearsEverything() {
        let stack = makeStack()
        stack.reset()
        XCTAssertNil(stack.rootID)
        XCTAssertNil(stack.cursorID)
        XCTAssertTrue(stack.goals.isEmpty)
    }

    // MARK: - subtree visited-set guard

    func testSubtreeOnHealthyTreeReturnsAllReachableNodes() {
        let stack = makeStack(children: ["a", "b", "c"])
        let all = stack.subtree(of: stack.rootID!)
        XCTAssertEqual(all.count, 4)  // root + 3 children
    }

    func testSubtreeStopsOnChildIDCycle() {
        // Build a snapshot whose children list contains a duplicate id —
        // simulates the malformed-snapshot case that the visited-set guard
        // was added for. The first sighting installs; the second is ignored.
        let stack = GoalStack()
        let childA = persistedGoal(description: "a")
        let dup = persistedGoal(id: childA.id, description: "dup")
        let rootSnap = persistedGoal(description: "root", children: [childA, dup])
        stack.restore(from: rootSnap, cursorID: nil)

        // Without the guard, subtree() would walk into the duplicate child
        // forever. With it, the walk completes in finite time and returns
        // a deduplicated node list.
        let walked = stack.subtree(of: stack.rootID!)
        XCTAssertLessThanOrEqual(walked.count, 2)  // root + at most one A
        // The walk terminated — this assertion itself is the test.
    }

    // MARK: - installNode: cycle + dangling child stripping

    func testInstallNodeStripsDanglingChildIDs() {
        // The persisted tree references the same child twice. The cycle guard
        // refuses to install the duplicate. `installNode` must STRIP the
        // duplicate's id from the parent's `childIDs` so we don't leave a
        // dangling reference behind.
        let stack = GoalStack()
        let sharedID = UUID()
        let childA = persistedGoal(id: sharedID, description: "real child")
        let dupRef = persistedGoal(id: sharedID, description: "duplicate ref")
        let rootSnap = persistedGoal(description: "root",
                                     children: [childA, dupRef])
        stack.restore(from: rootSnap, cursorID: nil)

        let root = stack.goal(id: stack.rootID!)!
        // Exactly one child id in the installed tree — the duplicate is gone.
        XCTAssertEqual(root.childIDs.count, 1)
        XCTAssertEqual(root.childIDs.first, sharedID)
        // No dangling references — every id in childIDs resolves to a goal.
        for cid in root.childIDs {
            XCTAssertNotNil(stack.goal(id: cid))
        }
    }

    func testInstallNodeIgnoresRepeatedSelfReference() {
        // Self-cycle: the persisted root lists ITSELF as a child. Without the
        // guard, installNode would recurse forever.
        let stack = GoalStack()
        let rootID = UUID()
        let selfRef = persistedGoal(id: rootID, description: "self")
        let rootSnap = persistedGoal(id: rootID, description: "root",
                                     children: [selfRef])
        stack.restore(from: rootSnap, cursorID: nil)

        XCTAssertEqual(stack.rootID, rootID)
        let installed = stack.goal(id: rootID)!
        // The self-reference is stripped from childIDs as a dangling ref.
        XCTAssertTrue(installed.childIDs.isEmpty)
    }

    // MARK: - pathToRoot visited-set guard

    func testPathToRootOnHealthyTreeReachesRoot() {
        let stack = makeStack(children: ["a", "b"])
        let leaf = stack.current()!  // child "a"
        let path = stack.pathToRoot(from: leaf.id)
        XCTAssertEqual(path.first?.id, leaf.id)
        XCTAssertEqual(path.last?.id, stack.rootID)
    }

    func testPathToRootHandlesUnknownID() {
        let stack = makeStack()
        let path = stack.pathToRoot(from: UUID())
        XCTAssertTrue(path.isEmpty)
    }

    // MARK: - nearestSiblingBearingAncestor visited-set guard

    func testNearestSiblingBearingAncestorFindsParentWithPendingSibling() {
        let stack = makeStack(children: ["a", "b", "c"])
        let root = stack.goal(id: stack.rootID!)!
        let first = stack.goal(id: root.childIDs[0])!
        // First child is current (pending), siblings b and c are pending too.
        // Walking up from first should hit the root, which has pending
        // siblings of `first`.
        let ancestor = stack.nearestSiblingBearingAncestor(of: first.id)
        XCTAssertEqual(ancestor?.id, root.id)
    }

    func testNearestSiblingBearingAncestorReturnsNilWhenAllSiblingsTerminal() {
        let stack = makeStack(children: ["solo"])
        let root = stack.goal(id: stack.rootID!)!
        let only = root.childIDs[0]
        // Only one child — no sibling-bearing ancestor anywhere up the chain.
        XCTAssertNil(stack.nearestSiblingBearingAncestor(of: only))
    }

    // MARK: - Push / pop / backtrack basic correctness

    func testPushCreatesChildAndMovesCursor() {
        let stack = makeStack(children: ["a"])
        let original = stack.cursorID!
        let pushed = stack.push(description: "sub-a")
        XCTAssertNotNil(pushed)
        XCTAssertEqual(stack.cursorID, pushed?.id)
        // Parent's childIDs grew by one.
        let parent = stack.goal(id: original)!
        XCTAssertTrue(parent.childIDs.contains(pushed!.id))
    }

    func testPopReturnsToParentAndMarksStatus() {
        let stack = makeStack(children: ["a"])
        let leaf = stack.cursorID!
        let popped = stack.pop(outcome: .completed, result: "done")
        XCTAssertNotNil(popped)
        XCTAssertNotEqual(stack.cursorID, leaf)
        XCTAssertEqual(stack.goal(id: leaf)?.status, .completed)
        XCTAssertEqual(stack.goal(id: leaf)?.result, "done")
    }

    func testBacktrackAbandonsIntermediateGoals() {
        let stack = makeStack(children: ["a", "b"])
        let root = stack.rootID!
        // Push two sub-goals under `a` so we have a non-trivial path.
        let sub1 = stack.push(description: "sub-1")!
        _ = stack.push(parentID: sub1.id, description: "sub-2")
        let cursor = stack.cursorID!
        XCTAssertNotEqual(cursor, root)

        _ = stack.backtrack(to: root, reason: "out of options")
        XCTAssertEqual(stack.cursorID, root)
        // Every goal that was on the path (between cursor and root, exclusive)
        // is now `.abandoned`.
        let pathTail = stack.pathToRoot(from: cursor).dropLast()  // exclude root
        for goal in pathTail {
            XCTAssertEqual(stack.goal(id: goal.id)?.status, .abandoned)
        }
    }

    // MARK: - persistNode visited-set guard (via snapshot round-trip)

    func testSnapshotPersistedTreeIsCycleSafeAfterTamperedRestore() {
        // Restore from a snapshot containing a child cycle. Then immediately
        // re-snapshot the in-memory tree — `persistNode` must not loop on the
        // cycle that `installNode` stripped to a finite shape.
        let stack = GoalStack()
        let sharedID = UUID()
        let childA = persistedGoal(id: sharedID, description: "real")
        let dup = persistedGoal(id: sharedID, description: "dup")
        let rootSnap = persistedGoal(description: "root",
                                     children: [childA, dup])
        stack.restore(from: rootSnap, cursorID: nil)

        let resnapped = stack.snapshotPersistedTree()
        XCTAssertNotNil(resnapped)
        // The re-snapshot must be a finite tree — exactly one child node.
        XCTAssertEqual(resnapped?.children.count, 1)
    }

    func testSnapshotRoundTripPreservesHealthyTree() {
        let stack = makeStack(children: ["a", "b"])
        let snapshot = stack.snapshotPersistedTree()
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.children.count, 2)

        // Round-trip back into a fresh stack and confirm the topology
        // survives.
        let stack2 = GoalStack()
        stack2.restore(from: snapshot!, cursorID: nil)
        XCTAssertEqual(stack2.rootID, snapshot!.id)
        XCTAssertEqual(stack2.goal(id: stack2.rootID!)?.childIDs.count, 2)
    }

    // MARK: - renderNode visited-set guard

    func testRenderMarkdownReturnsFiniteStringOnTamperedTree() {
        // Use restore to install a tree with a duplicate child id; the
        // visited-set guard in renderNode must not loop on the duplicate.
        let stack = GoalStack()
        let sharedID = UUID()
        let real = persistedGoal(id: sharedID, description: "real")
        let dup = persistedGoal(id: sharedID, description: "dup")
        let rootSnap = persistedGoal(description: "root", children: [real, dup])
        stack.restore(from: rootSnap, cursorID: nil)

        let rendered = stack.renderMarkdown()
        XCTAssertFalse(rendered.isEmpty)
        // The render is bounded — duplicates collapsed. No infinite loop.
        XCTAssertLessThan(rendered.count, 10_000,
                          "renderMarkdown should be O(unique-nodes), not blow up on duplicates.")
    }

    func testRenderMarkdownEmptyWhenNoPlan() {
        let stack = GoalStack()
        XCTAssertEqual(stack.renderMarkdown(), "(no active plan)")
    }
}
