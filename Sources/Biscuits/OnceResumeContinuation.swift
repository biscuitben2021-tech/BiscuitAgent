import Foundation

/// Thread-safe wrapper that ensures a `CheckedContinuation` is resumed at most once.
///
/// `NWConnection`'s `stateUpdateHandler` can fire multiple state transitions
/// after `.ready` (e.g., `.cancelled` when the connection is torn down). Without
/// this guard, a bare continuation would double-resume and crash the process.
///
/// Usage:
/// ```swift
/// try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
///     let once = OnceResumeContinuation(cont)
///     connection.stateUpdateHandler = { state in
///         switch state {
///         case .ready:    once.resume()
///         case .failed(let err): once.resume(throwing: err)
///         case .cancelled: once.resume(throwing: SomeError.disconnected)
///         default: break
///         }
///     }
/// }
/// ```
///
/// **Thread safety:** The internal `NSLock` serializes access to the stored
/// continuation. After the first resume (success or failure), subsequent calls
/// are no-ops.
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - The single mutable field `cont: CheckedContinuation<Void, Error>?`
//    is read and nilled inside `lock`-guarded blocks in every entry
//    point (`resume()`, `resume(throwing:)`, `deinit`).
//  - The continuation is a one-shot resource — once nilled, every
//    subsequent call short-circuits.
// All mutation is gated through the private `lock: NSLock`.
final class OnceResumeContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Void, Error>?

    init(_ cont: CheckedContinuation<Void, Error>) {
        self.cont = cont
    }

    /// If the continuation was never consumed (e.g., because the
    /// `stateUpdateHandler` was replaced before any transition fired),
    /// resume with a cancellation error so the `withCheckedThrowingContinuation`
    /// caller doesn't hang forever.
    deinit {
        lock.lock()
        let leftover = cont
        cont = nil
        lock.unlock()
        leftover?.resume(throwing: CancellationError())
    }

    /// Resume the continuation with success. No-op if already resumed.
    func resume() {
        lock.lock()
        defer { lock.unlock() }
        cont?.resume()
        cont = nil
    }

    /// Resume the continuation with an error. No-op if already resumed.
    func resume(throwing error: Error) {
        lock.lock()
        defer { lock.unlock() }
        cont?.resume(throwing: error)
        cont = nil
    }
}
