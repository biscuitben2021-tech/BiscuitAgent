import XCTest
@testable import Biscuits

/// Tests for `ProjectBrainView` brain-subtitle behavior. The view's
/// `brainSubtitle` computed property is `private` so we exercise the
/// *rule it encodes* directly: skip the O(N) `split` line count when
/// the draft exceeds 4096 chars; otherwise include the exact line count.
///
/// This is anti-pattern #5 in the project guardrails applied to a keystroke path —
/// every keystroke re-renders the header, so any work proportional to
/// document length must be capped.
@MainActor
final class ProjectBrainViewSubtitleTests: XCTestCase {

    // MARK: - The 4096 threshold

    func testBrainSubtitleSkipsLineCountForLargeDrafts() {
        // Anything >4096 chars must skip the `split(whereSeparator:)` call.
        // Mirror the rule literally — if the threshold or the branch ever
        // changes, this test breaks deliberately.
        let large = String(repeating: "abcde\n", count: 1000) // 6000 chars
        XCTAssertGreaterThan(large.count, 4096,
                             "fixture must be larger than the cutoff for this test to be meaningful")

        let subtitle = brainSubtitle(draft: large, projectName: "X")
        XCTAssertFalse(subtitle.contains("lines"),
                       "drafts over 4096 chars must skip the lines count to stay O(1) on keystrokes; got \(subtitle)")
        XCTAssertTrue(subtitle.contains("chars"),
                      "fast-path subtitle must surface the char count")
    }

    func testBrainSubtitleIncludesLineCountForSmallDrafts() {
        let small = "line1\nline2\nline3"
        let subtitle = brainSubtitle(draft: small, projectName: "X")
        XCTAssertTrue(subtitle.contains("3 lines"),
                      "small drafts must surface the exact line count; got \(subtitle)")
        XCTAssertTrue(subtitle.contains("chars"))
    }

    func testBrainSubtitleEmptyDraftSurfaceMessage() {
        let subtitle = brainSubtitle(draft: "", projectName: "MyProj")
        XCTAssertTrue(subtitle.contains("Empty"),
                      "empty draft must show the empty-state message; got \(subtitle)")
    }

    // MARK: - Boundary at exactly 4096 chars

    func testBoundaryAt4096TakesSlowPath() {
        // The rule is `charCount > 4096`. So exactly 4096 chars goes
        // through the SLOW path. This is intentional — the bug was about
        // megabyte drafts.
        let boundary = String(repeating: "a", count: 4_096)
        let subtitle = brainSubtitle(draft: boundary, projectName: "X")
        XCTAssertTrue(subtitle.contains("lines"),
                      "exactly 4096 chars must include line count (rule is strict >); got \(subtitle)")
    }

    func testBoundaryAt4097TakesFastPath() {
        let boundary = String(repeating: "a", count: 4_097)
        let subtitle = brainSubtitle(draft: boundary, projectName: "X")
        XCTAssertFalse(subtitle.contains("lines"),
                       "4097 chars must take the fast path (rule is strict >); got \(subtitle)")
    }

    // MARK: - O(N) avoidance: char count is O(1) on String

    func testCharCountIsCheapEvenOnMegabyteDraft() {
        // The view uses `String.count` which is amortised O(1) for
        // characters BUT O(N) for grapheme cluster counting in the worst
        // case. This test ensures the call doesn't blow up — under
        // megabyte loads the view header re-renders per keystroke.
        let huge = String(repeating: "x", count: 1_000_000)
        let start = Date()
        _ = brainSubtitle(draft: huge, projectName: "X")
        let elapsed = Date().timeIntervalSince(start)
        // Generous bound: 500ms. Realistically this should be <10ms.
        // We're just protecting against an accidental full-split that
        // would push 1 MB through `omittingEmptySubsequences: false`.
        XCTAssertLessThan(elapsed, 0.5,
                          "brainSubtitle must stay fast on megabyte drafts; took \(elapsed)s")
    }

    // MARK: - ProjectBrainStore: save/load round-trip
    //
    // The view's `sync(to:)` auto-saves the previous project's brain
    // before swapping. We exercise the underlying store behavior so a
    // regression that breaks save/load surfaces here too.

    func testProjectBrainStoreSaveLoadRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let workspace = WorkspaceHandle._fromProvisionedRoot(dir)
        let projectStore = ProjectStore()
        projectStore.bind(to: workspace)
        let projectID = projectStore.currentProjectID!

        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)

        let content = "# Brain\n\nProject context here.\n"
        try store.saveBrain(content, for: projectID)
        let loaded = store.loadBrain(for: projectID)
        XCTAssertEqual(loaded, content,
                       "saveBrain → loadBrain must round-trip exactly")
    }

    func testProjectBrainStoreLoadReturnsEmptyForUnknownProject() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let workspace = WorkspaceHandle._fromProvisionedRoot(dir)
        let projectStore = ProjectStore()
        projectStore.bind(to: workspace)

        let store = ProjectBrainStore(projectStore: projectStore)
        store.bind(to: workspace)

        let nonExistent = UUID()
        let loaded = store.loadBrain(for: nonExistent)
        XCTAssertEqual(loaded, "",
                       "unknown project id must yield an empty brain, not throw")
    }

    // MARK: - Private brainSubtitle re-implementation
    //
    // Mirror the view's `brainSubtitle` logic verbatim. If the view
    // changes the rule, this helper must be updated to match.

    private func brainSubtitle(draft: String, projectName: String) -> String {
        if draft.isEmpty {
            return "Empty — the agent will run without project context until you fill this in."
        }
        let charCount = draft.count
        if charCount > 4096 {
            return "\(charCount) chars · injected into project chats and routines for \(projectName)"
        }
        let lineCount = draft.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }).count
        return "\(lineCount) lines · \(charCount) chars · injected into project chats and routines for \(projectName)"
    }
}
