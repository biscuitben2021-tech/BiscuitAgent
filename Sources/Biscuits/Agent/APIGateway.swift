import Foundation

// MARK: - API Gateway
// Central routing layer for outbound API calls. Provides rate limiting,
// circuit breaking, caching, and cost tracking (from 07-infrastructure.md).

/// Configuration for rate limiting a specific service.
struct RateLimitConfig {
    let maxRequestsPerMinute: Int
    let maxRequestsPerDay: Int
    let backoffMultiplier: Double

    static let `default` = RateLimitConfig(maxRequestsPerMinute: 60, maxRequestsPerDay: 10000, backoffMultiplier: 2.0)
    static let llmProvider = RateLimitConfig(maxRequestsPerMinute: 30, maxRequestsPerDay: 5000, backoffMultiplier: 2.0)
    static let searchAPI = RateLimitConfig(maxRequestsPerMinute: 20, maxRequestsPerDay: 1000, backoffMultiplier: 1.5)
}

/// Tracks API costs per service.
struct ServiceCostEntry: Codable {
    let service: String
    let cost: Double
    let timestamp: Date
}

// MARK: - Token Bucket Rate Limiter

/// Rate limiter using the token bucket algorithm. Thread-safe via actor isolation.
actor TokenBucket {
    private let capacity: Int
    private let refillRate: Double  // tokens per second
    private var tokens: Double
    private var lastRefill: Date

    init(capacity: Int, refillRate: Double) {
        self.capacity = capacity
        self.refillRate = refillRate
        self.tokens = Double(capacity)
        self.lastRefill = Date()
    }

    /// Try to consume one token. Returns true if allowed.
    func tryConsume() -> Bool {
        refill()
        guard tokens >= 1 else { return false }
        tokens -= 1
        return true
    }

    /// Time until next token is available (in seconds).
    func timeUntilAvailable() -> TimeInterval {
        refill()
        if tokens >= 1 { return 0 }
        return (1 - tokens) / refillRate
    }

    private func refill() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastRefill)
        tokens = min(Double(capacity), tokens + elapsed * refillRate)
        lastRefill = now
    }
}

// MARK: - Circuit Breaker

/// Circuit breaker with three states. Opens after consecutive failures,
/// auto-recovers after a cooldown period.
actor CircuitBreaker {
    enum State { case closed, open, halfOpen }

    private(set) var state: State = .closed
    private var failureCount = 0
    private var lastFailure: Date?
    private let failureThreshold: Int
    private let recoveryTimeout: TimeInterval

    init(failureThreshold: Int = 5, recoveryTimeout: TimeInterval = 60) {
        self.failureThreshold = failureThreshold
        self.recoveryTimeout = recoveryTimeout
    }

    /// Check if requests are allowed through.
    func canExecute() -> Bool {
        switch state {
        case .closed:
            return true
        case .open:
            guard let lastFailure else { return true }
            if Date().timeIntervalSince(lastFailure) >= recoveryTimeout {
                state = .halfOpen
                return true
            }
            return false
        case .halfOpen:
            return true
        }
    }

    /// Record a successful request.
    func recordSuccess() {
        failureCount = 0
        state = .closed
    }

    /// Record a failed request.
    func recordFailure() {
        failureCount += 1
        lastFailure = Date()
        if failureCount >= failureThreshold {
            state = .open
        }
    }
}

// MARK: - Gateway Errors

enum APIGatewayError: LocalizedError {
    case rateLimited(retryAfter: TimeInterval)
    case circuitOpen(service: String)
    case serviceBlocked(service: String)

    var errorDescription: String? {
        switch self {
        case .rateLimited(let t): return "Rate limited. Retry in \(Int(t))s."
        case .circuitOpen(let s): return "Service '\(s)' circuit breaker is open."
        case .serviceBlocked(let s): return "Service '\(s)' is blocked."
        }
    }
}

// MARK: - API Gateway

/// Wraps all outbound HTTP calls with rate limiting, circuit breaking,
/// caching, and cost tracking.
@MainActor
final class APIGateway: ObservableObject {
    @Published private(set) var serviceCosts: [String: Double] = [:]

    private var rateLimiters: [String: TokenBucket] = [:]
    private var circuits: [String: CircuitBreaker] = [:]
    private let responseCache = NSCache<NSString, CachedResponse>()
    private let eventStore: AgentEventStore?
    private let session: URLSession

    init(session: URLSession = .shared, eventStore: AgentEventStore? = nil) {
        self.session = session
        self.eventStore = eventStore
        responseCache.countLimit = 200
    }

    /// Configure rate limiting for a service.
    func configure(service: String, rateLimit: RateLimitConfig) {
        let refillRate = Double(rateLimit.maxRequestsPerMinute) / 60.0
        rateLimiters[service] = TokenBucket(capacity: rateLimit.maxRequestsPerMinute, refillRate: refillRate)
        if circuits[service] == nil {
            circuits[service] = CircuitBreaker()
        }
    }

    /// Execute a request through the gateway.
    /// - Parameters:
    ///   - service: Identifier for the target service (e.g., "openai", "brave_search")
    ///   - request: The URL request to execute
    ///   - idempotent: If true, responses may be cached
    ///   - cost: Estimated cost of this request (for tracking)
    func execute(
        service: String,
        request: URLRequest,
        idempotent: Bool = false,
        cost: Double = 0
    ) async throws -> (Data, HTTPURLResponse) {
        // 1. Check circuit breaker
        if let circuit = circuits[service] {
            guard await circuit.canExecute() else {
                throw APIGatewayError.circuitOpen(service: service)
            }
        }

        // 2. Check rate limiter
        if let limiter = rateLimiters[service] {
            guard await limiter.tryConsume() else {
                let retryAfter = await limiter.timeUntilAvailable()
                throw APIGatewayError.rateLimited(retryAfter: retryAfter)
            }
        }

        // 3. Check cache for idempotent requests
        if idempotent, let url = request.url {
            let cacheKey = NSString(string: url.absoluteString)
            if let cached = responseCache.object(forKey: cacheKey),
               Date().timeIntervalSince(cached.timestamp) < 300 { // 5-min cache TTL
                return (cached.data, cached.response)
            }
        }

        // 4. Execute request
        let start = Date()
        let (data, response) = try await session.data(for: request)
        let durationMs = Date().timeIntervalSince(start) * 1000

        guard let httpResponse = response as? HTTPURLResponse else {
            throw AssistantServiceError.networkError("Non-HTTP response")
        }

        // 5. Update circuit breaker
        if let circuit = circuits[service] {
            if (200..<300).contains(httpResponse.statusCode) {
                await circuit.recordSuccess()
            } else if httpResponse.statusCode >= 500 {
                await circuit.recordFailure()
            }
        }

        // 6. Track cost
        if cost > 0 {
            serviceCosts[service, default: 0] += cost
        }

        // 7. Log the request
        eventStore?.log(AgentEvent(
            type: .toolCall,
            level: .debug,
            toolName: "api_gateway:\(service)",
            outputStatus: (200..<300).contains(httpResponse.statusCode),
            durationMs: durationMs,
            cost: cost > 0 ? cost : nil,
            errorCode: httpResponse.statusCode >= 400 ? "HTTP_\(httpResponse.statusCode)" : nil,
            metadata: ["url": request.url?.host ?? "unknown", "status": "\(httpResponse.statusCode)"]
        ))

        // 8. Cache idempotent responses
        if idempotent, (200..<300).contains(httpResponse.statusCode), let url = request.url {
            let cacheKey = NSString(string: url.absoluteString)
            responseCache.setObject(CachedResponse(data: data, response: httpResponse), forKey: cacheKey)
        }

        return (data, httpResponse)
    }

    /// Get total cost for a service since tracking began.
    func totalCost(for service: String) -> Double {
        serviceCosts[service] ?? 0
    }

    /// Reset cost tracking.
    func resetCosts() {
        serviceCosts = [:]
    }
}

// MARK: - Cache Entry

private final class CachedResponse {
    let data: Data
    let response: HTTPURLResponse
    let timestamp: Date

    init(data: Data, response: HTTPURLResponse) {
        self.data = data
        self.response = response
        self.timestamp = Date()
    }
}
