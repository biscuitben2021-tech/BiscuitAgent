import Foundation

// MARK: - Timeout Helpers

struct AssistantTimeoutError: Error, LocalizedError {
    var errorDescription: String? { "Operation timed out" }
}

/// Race an operation against a timer; throws AssistantTimeoutError if the timer wins.
@MainActor
func withThrowingTimeout<T: Sendable>(seconds: TimeInterval, operation: @escaping @Sendable () async -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw AssistantTimeoutError()
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else {
            throw AssistantTimeoutError()
        }
        return result
    }
}

/// Throwing variant of `withThrowingTimeout` — the operation itself may throw, and
/// either its error or AssistantTimeoutError will be re-raised.
@MainActor
func withThrowingTimeoutThrows<T: Sendable>(seconds: TimeInterval, operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw AssistantTimeoutError()
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else {
            throw AssistantTimeoutError()
        }
        return result
    }
}
