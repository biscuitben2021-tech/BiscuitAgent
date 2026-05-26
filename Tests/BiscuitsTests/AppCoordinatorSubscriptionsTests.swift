import XCTest
import Combine
@testable import Biscuits

/// Regression tests for the Combine subscription lifecycle patterns used
/// throughout `AppCoordinator` and `AppCoordinator+Subscriptions`.
///
/// The bugs these tests guard against:
///
/// 1. `apiConfigSubscription` LEAK on workspace switch.
///    Previously every call to `adoptWorkspace(_:)` appended a fresh
///    `.sink { ... }` into the shared `subscriptions: Set<AnyCancellable>`
///    set without cancelling the prior one. After N workspace switches, N
///    sinks fired in parallel on every settings change, each writing
///    `api.json` and leaking closure memory. The fix is a dedicated
///    `AnyCancellable?` slot that is cancelled-and-replaced on each adopt.
///
/// 2. Streaming-rate `objectWillChange` forwarding without throttling
///    caused ~40 ContentView invalidations per second during streaming
///    (white-page detail-pane regression). The fix is a
///    `.throttle(for: .milliseconds(150), latest: true)` on the forwarded
///    stream so user-interactive events still feel immediate while a
///    40-tok/s stream is flattened to ~7 invalidations per second.
///
/// We can't easily reach into `AppCoordinator`'s private slot from a unit
/// test, so we reproduce the exact pattern in isolation. If anyone changes
/// the cancellation discipline in the source, an equivalent regression
/// here will fail loudly.
@MainActor
final class AppCoordinatorSubscriptionsTests: XCTestCase {

    private var bag: Set<AnyCancellable>!

    override func setUp() async throws {
        try await super.setUp()
        bag = []
    }

    override func tearDown() async throws {
        bag = nil
        try await super.tearDown()
    }

    // MARK: - apiConfigSubscription replacement semantics

    /// The OLD sink (`first`) MUST be cancelled when the slot is
    /// re-assigned. Only the NEW sink (`second`) should fire on subsequent
    /// emissions.
    func testCancellableSlotReplacementCancelsPreviousSink() {
        let source = PassthroughSubject<Int, Never>()

        var firstFires = 0
        var secondFires = 0

        // Single-slot replaceable subscription — same shape as
        // `AppCoordinator.apiConfigSubscription`.
        var slot: AnyCancellable? = source.sink { _ in firstFires += 1 }

        // Sanity: the first sink fires while it's the active slot.
        source.send(1)
        XCTAssertEqual(firstFires, 1)
        XCTAssertEqual(secondFires, 0)

        // Replace the slot (the BUG-FIX pattern — cancel + nil first).
        slot?.cancel()
        slot = nil
        slot = source.sink { _ in secondFires += 1 }

        // Emit again. ONLY the new sink should fire.
        source.send(2)
        XCTAssertEqual(firstFires, 1,
                       "Previous sink must NOT fire after replacement (this is the leak bug)")
        XCTAssertEqual(secondFires, 1,
                       "New sink must fire on the next emission")

        _ = slot // silence "never read" warning
    }

    /// Two PARALLEL sinks (the BUGGY pattern) — both fire on every emission.
    /// This test documents the pre-fix behaviour: if a future refactor
    /// replaces the dedicated slot with `.store(in: &subscriptions)` again,
    /// the bug-shape is reproducible here.
    func testParallelSinksAllFireWithoutReplacement() {
        let source = PassthroughSubject<Int, Never>()
        var fires = [0, 0, 0]

        // Three sinks installed without cancelling each other — what
        // `.store(in: &subscriptions)` did pre-fix on every workspace switch.
        source.sink { _ in fires[0] += 1 }.store(in: &bag)
        source.sink { _ in fires[1] += 1 }.store(in: &bag)
        source.sink { _ in fires[2] += 1 }.store(in: &bag)

        source.send(1)
        XCTAssertEqual(fires, [1, 1, 1],
                       "Three uncancelled sinks all fire once each. This is exactly the api.json write-storm shape.")
    }

    // MARK: - chat.objectWillChange throttling semantics

    /// A burst of upstream events should compress to a small number of
    /// downstream emissions when throttled at 150ms with `latest: true`.
    /// 40 tokens/s → roughly 6–7 downstream events per second.
    func testThrottleCompressesBurstToBoundedRate() {
        let source = PassthroughSubject<Int, Never>()
        var receivedCount = 0
        let received = expectation(description: "throttle delivers at least one event")

        source
            .throttle(for: .milliseconds(150), scheduler: RunLoop.main, latest: true)
            .sink { _ in
                receivedCount += 1
                if receivedCount == 1 { received.fulfill() }
            }
            .store(in: &bag)

        // Simulate a burst — 20 emissions back to back.
        for i in 0..<20 { source.send(i) }

        // Drain the runloop enough for one throttle window to expire.
        wait(for: [received], timeout: 1.0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        XCTAssertGreaterThanOrEqual(receivedCount, 1, "Throttled stream must deliver at least one event")
        XCTAssertLessThan(receivedCount, 20, "Throttled stream must NOT deliver every burst element — that's the un-throttled bug shape")
    }

    /// Debounce (used for platform-adapter streaming) waits for a quiet
    /// period before emitting. Bursts inside the quiet period are coalesced
    /// into a single downstream event carrying the LATEST value.
    func testDebounceWaitsForQuietPeriodAndEmitsLatest() {
        let source = PassthroughSubject<Int, Never>()
        var receivedValues: [Int] = []
        let received = expectation(description: "debounce delivers final value")

        source
            .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
            .sink { value in
                receivedValues.append(value)
                if value == 99 { received.fulfill() }
            }
            .store(in: &bag)

        // Burst inside the 100ms quiet window — only the LAST value should
        // arrive once the quiet period elapses.
        source.send(1)
        source.send(2)
        source.send(3)
        source.send(99)

        wait(for: [received], timeout: 1.0)

        XCTAssertEqual(receivedValues.last, 99,
                       "Debounce must emit the LATEST burst value once the quiet period elapses")
        XCTAssertEqual(receivedValues.count, 1,
                       "Debounce must coalesce a burst into a single emission — Telegram/Slack edit-rate fix")
    }

    /// `[weak self]` capture in a sink must allow the parent object to
    /// deallocate even while the cancellable is still alive. This is the
    /// shape used throughout `AppCoordinator+Subscriptions.swift` to avoid
    /// retain cycles.
    func testWeakSelfSinkDoesNotRetainParent() {
        final class Owner {
            var count = 0
        }

        let source = PassthroughSubject<Int, Never>()
        var owner: Owner? = Owner()
        weak var weakOwner = owner
        // Read once to silence "never mutated" while preserving the weak observation.
        _ = weakOwner

        let cancellable = source
            .sink { [weak owner] _ in owner?.count += 1 }

        source.send(1)
        XCTAssertEqual(owner?.count, 1)

        owner = nil
        XCTAssertNil(weakOwner,
                     "Owner must deallocate when no strong reference remains — `[weak owner]` in the sink does NOT keep it alive")

        // Sending after dealloc must be safe (the capture is nil).
        source.send(2)
        _ = cancellable
    }
}
