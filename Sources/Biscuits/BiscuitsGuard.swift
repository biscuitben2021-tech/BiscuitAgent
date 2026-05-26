// BiscuitsGuard.swift — Shared defensive helpers.
// Location: Sources/Biscuits/v2/
//
// Purpose: reduce the frequency of two classes of crashes that have
// brought the app down in production:
//
//   1. Swift `_precondition` traps (SIGTRAP). These CANNOT be caught by
//      try/catch — the only way to prevent them is to avoid the trap-
//      inducing operation (closed-range string subscripts, force unwraps,
//      out-of-bounds array access). The helpers here wrap those ops with
//      safe, nil-returning alternatives.
//
//   2. Thrown Swift errors that propagate out of background `Task {}`
//      blocks and bubble into the main actor's unhandled-error reporter.
//      `safeTry` swallows them with a log entry so a glitch in the
//      Self-Learning Loop or ingestion pipeline doesn't take down the UI.
//
// Every helper here is deliberately small, obvious, and has no
// dependencies beyond Foundation so it can be used from anywhere.

import Foundation

enum BiscuitsGuard {

    // MARK: - Thrown errors

    /// Runs an async throwing block. If it throws, logs the error and
    /// returns nil. Use for "best-effort" background work that should
    /// never propagate into the main actor's error reporter.
    ///
    /// Does NOT protect against `_precondition` traps — those are
    /// uncatchable by Swift design.
    @discardableResult
    static func safeTry<T>(
        _ label: String,
        _ work: () async throws -> T
    ) async -> T? {
        do {
            return try await work()
        } catch {
            BiscuitsLog.assistant.error(
                "[safeTry:\(label)] swallowed: \(error.localizedDescription)"
            )
            return nil
        }
    }

    /// Synchronous variant for code paths that can't go async.
    @discardableResult
    static func safeTry<T>(
        _ label: String,
        _ work: () throws -> T
    ) -> T? {
        do {
            return try work()
        } catch {
            BiscuitsLog.assistant.error(
                "[safeTry:\(label)] swallowed: \(error.localizedDescription)"
            )
            return nil
        }
    }

    // MARK: - JSON extraction (the one that keeps crashing)

    /// Pull a JSON object out of a block of LLM-emitted text. Replaces
    /// the hand-rolled `extractJSON(from:)` that lived in 5+ files and
    /// took the app down when the closing `}` was the last character
    /// in the response (closed-range trap on endIndex).
    ///
    /// Returns an empty dict on any failure — never crashes.
    static func safeJSONExtract(from text: String) -> [String: Any] {
        // Fast path: whole text is already valid JSON.
        if let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }

        // Slice between the first `{` and the last `}` using a HALF-OPEN
        // range so an `}` at endIndex doesn't trigger Swift's index trap.
        guard let start = text.range(of: "{"),
              let end = text.range(of: "}", options: .backwards),
              start.lowerBound <= end.lowerBound else {
            return [:]
        }
        let sliced = String(text[start.lowerBound..<end.upperBound])
        guard let data = sliced.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    /// Variant for `[Any]` root JSON. Same safety guarantees.
    static func safeJSONExtractArray(from text: String) -> [Any] {
        if let data = text.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            return arr
        }
        guard let start = text.range(of: "["),
              let end = text.range(of: "]", options: .backwards),
              start.lowerBound <= end.lowerBound else {
            return []
        }
        let sliced = String(text[start.lowerBound..<end.upperBound])
        guard let data = sliced.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return []
        }
        return arr
    }

    // MARK: - String slicing

    /// Safe subscript on a half-open range. Returns nil if either bound
    /// is invalid rather than trapping. Convenience for the pattern
    /// `text[a..<b]` when `a` and `b` came from external sources.
    static func safeSlice(_ text: String, from lower: String.Index, upTo upper: String.Index) -> String? {
        guard lower <= upper,
              lower >= text.startIndex, upper <= text.endIndex else {
            return nil
        }
        return String(text[lower..<upper])
    }

    /// Safe prefix. Swift's String.prefix is already safe but this form
    /// reads better at call sites: `BiscuitsGuard.safePrefix(s, 200)`.
    static func safePrefix(_ text: String, _ n: Int) -> String {
        guard n > 0 else { return "" }
        return String(text.prefix(n))
    }

    // MARK: - Array access

    /// Safe subscript. Returns nil on out-of-bounds access instead of
    /// trapping. Usage: `let item = BiscuitsGuard.safeAt(arr, 3)`.
    static func safeAt<T>(_ array: [T], _ index: Int) -> T? {
        guard index >= 0, index < array.count else { return nil }
        return array[index]
    }
}

// MARK: - String slice operator

extension String {
    /// `"hello world".safeSlice(0, 5)` → `"hello"`, or nil on bad input.
    /// Bridges integer offsets (common in UI code) to safe string slicing
    /// without trapping. Swift handles UTF-8 index math under the hood.
    func safeSlice(_ from: Int, _ to: Int) -> String? {
        let count = self.count
        guard from >= 0, to <= count, from <= to else { return nil }
        let start = self.index(self.startIndex, offsetBy: from)
        let end = self.index(self.startIndex, offsetBy: to)
        return String(self[start..<end])
    }
}

// MARK: - Array safe-access operator

extension Array {
    /// `arr[safe: i]` returns nil on out-of-bounds instead of trapping.
    subscript(safe index: Int) -> Element? {
        guard index >= 0, index < count else { return nil }
        return self[index]
    }
}
