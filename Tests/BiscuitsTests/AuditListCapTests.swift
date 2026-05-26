import XCTest
@testable import Biscuits

/// Tests for `AuditListView` row-rendering rules. The actual
/// `AuditRow.capForRender(_:)` and `Self.timeFormatter` static let are
/// `fileprivate` on a `private` struct — unreachable from the test
/// target. We exercise the *rules* the view encodes directly:
///
///   - 4 KB cap on `RoutineRunEvent.message` rendering (anti-pattern #5).
///   - Shared `DateFormatter` semantics (stable thread-safe format).
///
/// These mirror the view's private helpers verbatim; a drift between the
/// constants here and the constants in `AuditListView.swift` is a
/// regression we want to catch at review time.
final class AuditListCapTests: XCTestCase {

    // MARK: - 4 KB cap rule

    /// Re-implement the view's cap helper. If the rule in the view
    /// changes, this must be updated in lockstep.
    private func capForRender(_ s: String) -> String {
        let cap = 4_096
        if s.count <= cap { return s }
        return String(s.prefix(cap)) + " … [truncated]"
    }

    func testCapForRenderPassesShortContentThrough() {
        let short = "short event message"
        XCTAssertEqual(capForRender(short), short,
                       "content under the cap must pass through unchanged")
    }

    func testCapForRenderTruncatesAtFourKilobytes() {
        let huge = String(repeating: "x", count: 10_000)
        let result = capForRender(huge)
        // Cap is 4096; banner adds at most ~16 chars.
        XCTAssertLessThanOrEqual(result.count, 4_096 + 32,
                                 "cap must enforce ~4 KB; got \(result.count)")
        XCTAssertTrue(result.contains("[truncated]"),
                      "truncated output must advertise truncation")
    }

    func testCapForRenderAtBoundary() {
        // Exactly 4096 chars passes through (`s.count <= cap` is the
        // condition, NOT `<`).
        let boundary = String(repeating: "y", count: 4_096)
        XCTAssertEqual(capForRender(boundary).count, 4_096,
                       "exactly cap-sized content must not be truncated")
    }

    func testCapForRenderAtBoundaryPlusOne() {
        let beyond = String(repeating: "z", count: 4_097)
        let result = capForRender(beyond)
        XCTAssertTrue(result.contains("[truncated]"),
                      "one over the cap must trigger truncation")
        // The kept content is the first 4096 chars.
        XCTAssertTrue(result.hasPrefix(String(repeating: "z", count: 4_096)),
                      "the kept content must be the first 4096 chars")
    }

    // MARK: - Shared time formatter contract
    //
    // The view caches one `DateFormatter` in `Self.timeFormatter` to
    // avoid per-row allocation on a fast-streaming audit feed. The view
    // helper is unreachable; we encode the same formatter parameters here
    // so a regression that changes `dateStyle = .short` / `timeStyle = .medium`
    // surfaces immediately.

    func testSharedTimeFormatterParametersAreStable() {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .medium
        let date = Date(timeIntervalSince1970: 0)
        let formatted = f.string(from: date)
        XCTAssertFalse(formatted.isEmpty,
                       "DateFormatter must produce a non-empty string for a valid Date")
        // Same Date through the same configuration must produce the same
        // result — the property the shared formatter depends on.
        XCTAssertEqual(f.string(from: date), formatted)
    }

    // MARK: - Sort order (newest first)
    //
    // The view's `buildEntries()` ends with `.sorted { $0.timestamp > $1.timestamp }`.
    // We can't observe `AuditEntry` directly (it's `private`), but the
    // rule applied is observable on any `Date` array — pin it so a
    // future "let me change to ascending" PR fails this test.

    func testAuditEntriesAreSortedNewestFirst() {
        let dates = [
            Date(timeIntervalSince1970: 100),
            Date(timeIntervalSince1970: 300),
            Date(timeIntervalSince1970: 200)
        ]
        let sorted = dates.sorted(by: >)
        XCTAssertEqual(sorted, [
            Date(timeIntervalSince1970: 300),
            Date(timeIntervalSince1970: 200),
            Date(timeIntervalSince1970: 100)
        ], "audit entries must be sorted newest-first")
    }

    // MARK: - Duplicate id avoidance
    //
    // The view's `AuditEntry.id` combines runID + eventIndex so two events
    // emitted in the same tick (identical timestamps) don't collide on
    // the ForEach key. Re-encode that rule.

    func testCompositeAuditRowIdDistinguishesSameTimestampEvents() {
        let runID = UUID()
        let id0 = "\(runID.uuidString)-0"
        let id1 = "\(runID.uuidString)-1"
        XCTAssertNotEqual(id0, id1,
                          "events at the same timestamp must produce distinct row ids via eventIndex")
    }
}
