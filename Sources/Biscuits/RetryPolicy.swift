import Foundation

/// Encapsulates retry strategy for transient API failures.
struct RetryPolicy {
    let maxAttempts: Int
    let baseDelay: TimeInterval
    let jitterRange: ClosedRange<Double>
    let retryableHTTPCodes: Set<Int>

    static let `default` = RetryPolicy(
        maxAttempts: 4,
        baseDelay: 2.0,
        jitterRange: 0.8...1.2,
        retryableHTTPCodes: [429, 500, 502, 503]
    )

    /// Compute delay for a given attempt (1-indexed). Exponential backoff with jitter.
    func delay(forAttempt attempt: Int) -> TimeInterval {
        let exp = pow(2.0, Double(attempt - 1))
        let jitter = Double.random(in: jitterRange)
        return baseDelay * exp * jitter
    }

    /// Whether a given HTTP status code is retryable.
    func isRetryable(statusCode: Int) -> Bool {
        retryableHTTPCodes.contains(statusCode)
    }

    /// Whether a given error is retryable (network-level).
    func isRetryable(error: Error) -> Bool {
        if let serviceError = error as? AssistantServiceError {
            if case .networkError = serviceError { return true }
            return false
        }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorTimedOut,
            NSURLErrorNotConnectedToInternet,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorDNSLookupFailed
        ].contains(nsError.code)
    }
}
