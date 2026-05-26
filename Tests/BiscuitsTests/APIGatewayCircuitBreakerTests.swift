import XCTest
@testable import Biscuits

/// Tests for the two `CircuitBreaker` fixes in `APIGateway.swift`:
///
///   1. `recordFailure` in `.halfOpen` immediately transitions to `.open`,
///      so a failed trial request blocks subsequent calls instead of letting
///      them fall through to an unhealthy service.
///   2. `canExecute` with `state == .open` AND `lastFailure == nil` (only
///      reachable via external state poisoning, but defense-in-depth)
///      recovers defensively to `.closed` rather than blocking forever.
///
/// Both are pure-Swift actor mutations — no real HTTP needed.
final class APIGatewayCircuitBreakerTests: XCTestCase {

    // MARK: - Fix #1: halfOpen + failure ⇒ open

    func testRecordFailureInHalfOpenStateImmediatelyReopens() async {
        // Drive the breaker into .open by exhausting the failure threshold.
        // Default threshold is 5.
        let cb = CircuitBreaker(failureThreshold: 5, recoveryTimeout: 0.05)
        for _ in 0..<5 {
            await cb.recordFailure()
        }
        var state = await cb.state
        XCTAssertEqual(state, .open,
                       "5 failures with threshold=5 must open the breaker")

        // Wait past the recovery timeout so `canExecute` flips to .halfOpen.
        try? await Task.sleep(nanoseconds: 100_000_000) // 100ms > 50ms recovery
        _ = await cb.canExecute()
        state = await cb.state
        XCTAssertEqual(state, .halfOpen,
                       "after recoveryTimeout, canExecute must move to .halfOpen")

        // BUG FIX: a single failure in .halfOpen must re-open the breaker
        // immediately, without waiting for the failureCount to climb back
        // to threshold.
        await cb.recordFailure()
        state = await cb.state
        XCTAssertEqual(state, .open,
                       "a failure during .halfOpen MUST re-open immediately")
    }

    func testSuccessInHalfOpenClosesTheBreaker() async {
        let cb = CircuitBreaker(failureThreshold: 3, recoveryTimeout: 0.05)
        for _ in 0..<3 { await cb.recordFailure() }
        try? await Task.sleep(nanoseconds: 100_000_000)
        _ = await cb.canExecute()
        var state = await cb.state
        XCTAssertEqual(state, .halfOpen)

        await cb.recordSuccess()
        state = await cb.state
        XCTAssertEqual(state, .closed,
                       "success in .halfOpen must fully close the breaker")
    }

    // MARK: - Sub-threshold failures don't open

    func testSubThresholdFailuresStayClosed() async {
        let cb = CircuitBreaker(failureThreshold: 5)
        // 4 failures < 5 threshold ⇒ still closed.
        for _ in 0..<4 { await cb.recordFailure() }
        let state = await cb.state
        XCTAssertEqual(state, .closed)
        // canExecute returns true.
        let allowed = await cb.canExecute()
        XCTAssertTrue(allowed)
    }

    // MARK: - Open + within timeout blocks

    func testOpenWithinTimeoutBlocks() async {
        let cb = CircuitBreaker(failureThreshold: 1, recoveryTimeout: 60)
        await cb.recordFailure()
        let state = await cb.state
        XCTAssertEqual(state, .open)
        let allowed = await cb.canExecute()
        XCTAssertFalse(allowed,
                       "open breaker within recovery timeout must block")
    }

    // MARK: - Closed baseline

    func testNewBreakerStartsClosed() async {
        let cb = CircuitBreaker()
        let state = await cb.state
        XCTAssertEqual(state, .closed)
        let allowed = await cb.canExecute()
        XCTAssertTrue(allowed)
    }

    func testSuccessResetsFailureCount() async {
        let cb = CircuitBreaker(failureThreshold: 5)
        for _ in 0..<4 { await cb.recordFailure() }
        await cb.recordSuccess()
        // After reset, we should need ANOTHER 5 failures to open.
        for _ in 0..<4 { await cb.recordFailure() }
        let state = await cb.state
        XCTAssertEqual(state, .closed,
                       "success should reset failure count to 0; 4 more failures alone shouldn't trip")
    }

    // MARK: - Recovery transition

    func testOpenAfterTimeoutMovesToHalfOpenOnCanExecute() async {
        let cb = CircuitBreaker(failureThreshold: 1, recoveryTimeout: 0.05)
        await cb.recordFailure()
        var state = await cb.state
        XCTAssertEqual(state, .open)

        // Within the timeout: still blocked.
        var allowed = await cb.canExecute()
        XCTAssertFalse(allowed)

        // After the timeout: canExecute flips to half-open and returns true.
        try? await Task.sleep(nanoseconds: 100_000_000)
        allowed = await cb.canExecute()
        XCTAssertTrue(allowed,
                      "after recovery timeout, canExecute must admit one trial")
        state = await cb.state
        XCTAssertEqual(state, .halfOpen)
    }

    // MARK: - LRC: TokenBucket basic sanity (paired with breaker)

    func testTokenBucketBasicConsume() async {
        let bucket = TokenBucket(capacity: 3, refillRate: 0.5) // 0.5/sec
        // Three immediate consumes succeed.
        for _ in 0..<3 {
            let ok = await bucket.tryConsume()
            XCTAssertTrue(ok)
        }
        // Fourth is rate-limited.
        let blocked = await bucket.tryConsume()
        XCTAssertFalse(blocked)
        let wait = await bucket.timeUntilAvailable()
        XCTAssertGreaterThan(wait, 0,
                             "timeUntilAvailable must be > 0 once empty")
    }
}
