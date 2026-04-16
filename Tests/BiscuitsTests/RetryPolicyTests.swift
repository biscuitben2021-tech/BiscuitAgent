import XCTest
@testable import Biscuits

/// Tests for RetryPolicy — exponential backoff and retryable error classification.
final class RetryPolicyTests: XCTestCase {

    private let policy = RetryPolicy.default

    // MARK: - Delay Calculation

    func testDelayAttempt1InRange() {
        // base=2.0, exp=1, jitter=0.8-1.2 -> range: 1.6..2.4
        let delay = policy.delay(forAttempt: 1)
        XCTAssertGreaterThanOrEqual(delay, 2.0 * 0.8)
        XCTAssertLessThanOrEqual(delay, 2.0 * 1.2)
    }

    func testDelayAttempt2InRange() {
        // base=2.0, exp=2, jitter -> range: 3.2..4.8
        let delay = policy.delay(forAttempt: 2)
        XCTAssertGreaterThanOrEqual(delay, 4.0 * 0.8)
        XCTAssertLessThanOrEqual(delay, 4.0 * 1.2)
    }

    func testDelayAttempt3InRange() {
        // base=2.0, exp=4, jitter -> range: 6.4..9.6
        let delay = policy.delay(forAttempt: 3)
        XCTAssertGreaterThanOrEqual(delay, 8.0 * 0.8)
        XCTAssertLessThanOrEqual(delay, 8.0 * 1.2)
    }

    func testDelayIncreasesWithAttempt() {
        // Run many samples to verify the trend (not exact due to jitter)
        var delays: [Double] = []
        for attempt in 1...4 {
            var sum = 0.0
            for _ in 0..<100 {
                sum += policy.delay(forAttempt: attempt)
            }
            delays.append(sum / 100.0)
        }
        for i in 1..<delays.count {
            XCTAssertGreaterThan(delays[i], delays[i - 1], "Average delay should increase with attempt")
        }
    }

    // MARK: - Retryable HTTP Status Codes

    func testRetryableStatusCodes() {
        XCTAssertTrue(policy.isRetryable(statusCode: 429))
        XCTAssertTrue(policy.isRetryable(statusCode: 500))
        XCTAssertTrue(policy.isRetryable(statusCode: 502))
        XCTAssertTrue(policy.isRetryable(statusCode: 503))
    }

    func testNonRetryableStatusCodes() {
        XCTAssertFalse(policy.isRetryable(statusCode: 200))
        XCTAssertFalse(policy.isRetryable(statusCode: 400))
        XCTAssertFalse(policy.isRetryable(statusCode: 401))
        XCTAssertFalse(policy.isRetryable(statusCode: 404))
        XCTAssertFalse(policy.isRetryable(statusCode: 403))
    }

    // MARK: - Retryable Errors

    func testURLTimeoutIsRetryable() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertTrue(policy.isRetryable(error: error))
    }

    func testNotConnectedIsRetryable() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertTrue(policy.isRetryable(error: error))
    }

    func testConnectionLostIsRetryable() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
        XCTAssertTrue(policy.isRetryable(error: error))
    }

    func testCannotFindHostIsRetryable() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)
        XCTAssertTrue(policy.isRetryable(error: error))
    }

    func testNonURLErrorIsNotRetryable() {
        let error = NSError(domain: "CustomDomain", code: 42)
        XCTAssertFalse(policy.isRetryable(error: error))
    }

    func testCancellationIsNotRetryable() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        XCTAssertFalse(policy.isRetryable(error: error))
    }

    // MARK: - Default Values

    func testDefaultPolicyValues() {
        XCTAssertEqual(RetryPolicy.default.maxAttempts, 4)
        XCTAssertEqual(RetryPolicy.default.baseDelay, 2.0)
        XCTAssertEqual(RetryPolicy.default.retryableHTTPCodes, [429, 500, 502, 503])
    }

    // MARK: - Custom Policy

    func testCustomPolicy() {
        let custom = RetryPolicy(
            maxAttempts: 2,
            baseDelay: 1.0,
            jitterRange: 1.0...1.0, // no jitter
            retryableHTTPCodes: [503]
        )
        XCTAssertEqual(custom.delay(forAttempt: 1), 1.0)
        XCTAssertEqual(custom.delay(forAttempt: 2), 2.0)
        XCTAssertTrue(custom.isRetryable(statusCode: 503))
        XCTAssertFalse(custom.isRetryable(statusCode: 429))
    }
}
