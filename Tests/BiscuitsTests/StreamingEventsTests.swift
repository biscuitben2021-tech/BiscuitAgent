import XCTest
@testable import Biscuits

/// Tests for the streaming fanout primitives:
///   - `MulticastDelegate`: dedupes, releases, prunes weak refs, invokes
///     synchronously in order.
///   - `StreamingMetrics` snapshot semantics (smoke test for the anti-pattern
///     defense — the type must stay Equatable).
final class StreamingEventsTests: XCTestCase {

    // MARK: - MulticastDelegate: add / remove / dedupe

    func testAddDedupesSameObject() {
        let mc = MulticastDelegate<Counter>()
        let c = Counter()
        mc.add(c)
        mc.add(c)
        mc.add(c)
        var callCount = 0
        mc.invoke { _ in callCount += 1 }
        XCTAssertEqual(callCount, 1,
                       "same object added 3x must only be invoked once")
    }

    func testRemoveReleasesTheDelegate() {
        let mc = MulticastDelegate<Counter>()
        let c = Counter()
        mc.add(c)
        var beforeRemove = 0
        mc.invoke { _ in beforeRemove += 1 }
        XCTAssertEqual(beforeRemove, 1)

        mc.remove(c)
        var afterRemove = 0
        mc.invoke { _ in afterRemove += 1 }
        XCTAssertEqual(afterRemove, 0,
                       "removed delegate must not be invoked")
    }

    // MARK: - Weak-ref pruning

    func testWeakRefsAreDroppedWhenSubjectDeinits() {
        let mc = MulticastDelegate<Counter>()
        var observedWhileAlive = 0
        // Separate helper so the temporary goes out of scope before we
        // assert. Returning from a function is the most reliable way to
        // release a Swift class temporary — autoreleasepool is an NSObject
        // mechanism and doesn't apply to plain Swift classes.
        addAndObserve(mc: mc) { observedWhileAlive += 1 }
        XCTAssertEqual(observedWhileAlive, 1, "delegate invoked while alive")

        // Now the weakly-held ref is dead; a subsequent invoke must not
        // call back and the internal bookkeeping must prune it.
        var observedAfterDeinit = 0
        mc.invoke { _ in observedAfterDeinit += 1 }
        XCTAssertEqual(observedAfterDeinit, 0,
                       "deinit'd delegate must not be invoked")
    }

    /// Registers a fresh Counter with the multicast, invokes once, and
    /// returns. The Counter's lifetime ends when this function returns
    /// (no retain cycle — the multicast holds a weak wrapper).
    private func addAndObserve(mc: MulticastDelegate<Counter>,
                               onInvoke: () -> Void) {
        let c = Counter()
        mc.add(c)
        mc.invoke { _ in onInvoke() }
    }

    // MARK: - Synchronous invocation order

    func testInvokeRunsSynchronouslyInAddOrder() {
        let mc = MulticastDelegate<TagRecorder>()
        let a = TagRecorder(tag: "A")
        let b = TagRecorder(tag: "B")
        let c = TagRecorder(tag: "C")
        mc.add(a); mc.add(b); mc.add(c)

        var observed: [String] = []
        mc.invoke { observed.append($0.tag) }

        // Order must match add-order — callers rely on this for live
        // streaming fanout where later subscribers shouldn't see state
        // that was mutated for earlier ones on the same tick.
        XCTAssertEqual(observed, ["A", "B", "C"])
    }

    // MARK: - StreamingMetrics equality (smoke)

    func testStreamingMetricsEquality() {
        var a = StreamingMetrics()
        a.inputTokens = 100
        a.outputTokens = 50
        var b = a
        XCTAssertEqual(a, b)
        b.outputTokens = 51
        XCTAssertNotEqual(a, b)
    }
}

// MARK: - Test helpers

private final class Counter {
    var value: Int = 0
}

private final class TagRecorder {
    let tag: String
    init(tag: String) { self.tag = tag }
}
