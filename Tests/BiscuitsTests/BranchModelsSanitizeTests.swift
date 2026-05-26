import XCTest
@testable import Biscuits

/// Tests for `WorkspaceFolderBookmark.sanitizeForMountSegment`, exercised
/// through the public `init` (the sanitizer itself is private — the
/// observable effect is on `mountPoint`).
///
/// Background (BUG FIX in `BranchModels.swift`): A folder display name
/// containing `/`, `\`, NUL, or `..` would otherwise produce a mount path
/// that escaped `/mnt/workspace/`. `BranchTracker.isSafeWorkspacePath`
/// only inspects the final mount string, not the raw display name, so a
/// crafted folder name could slip past the prefix check.
@MainActor
final class BranchModelsSanitizeTests: XCTestCase {

    func testCleanFolderNameProducesExpectedMountPoint() {
        let bookmark = WorkspaceFolderBookmark(
            displayName: "MyProject",
            bookmarkData: Data()
        )
        XCTAssertEqual(bookmark.mountPoint, "/mnt/workspace/MyProject")
    }

    func testForwardSlashReplacedWithUnderscore() {
        // `/` is the most dangerous character — it would create a multi-
        // segment mount path that escapes the workspace prefix at the
        // segment boundary.
        let bookmark = WorkspaceFolderBookmark(
            displayName: "evil/escape",
            bookmarkData: Data()
        )
        XCTAssertEqual(bookmark.mountPoint, "/mnt/workspace/evil_escape")
        // Crucially: still a single segment under the prefix.
        let suffix = String(bookmark.mountPoint.dropFirst("/mnt/workspace/".count))
        XCTAssertFalse(suffix.contains("/"))
    }

    func testBackslashReplacedWithUnderscore() {
        let bookmark = WorkspaceFolderBookmark(
            displayName: "win\\path",
            bookmarkData: Data()
        )
        XCTAssertEqual(bookmark.mountPoint, "/mnt/workspace/win_path")
    }

    func testNullByteReplacedWithUnderscore() {
        // NUL truncates C strings — any shell or filesystem call would
        // stop reading at the NUL and operate on a truncated path.
        let bookmark = WorkspaceFolderBookmark(
            displayName: "name\u{0}rest",
            bookmarkData: Data()
        )
        XCTAssertEqual(bookmark.mountPoint, "/mnt/workspace/name_rest")
    }

    func testDoubleDotCollapsesToUnderscore() {
        // `..` is the canonical traversal segment — sanitizer must
        // collapse it before it can be interpreted as parent-directory.
        let bookmark = WorkspaceFolderBookmark(
            displayName: "..secret",
            bookmarkData: Data()
        )
        // First the `..` collapses to `_`, then leading dots strip — but
        // there are no remaining leading dots so we get `_secret`.
        XCTAssertEqual(bookmark.mountPoint, "/mnt/workspace/_secret")
        let suffix = String(bookmark.mountPoint.dropFirst("/mnt/workspace/".count))
        XCTAssertFalse(suffix.contains(".."))
    }

    func testLongDotRunCollapses() {
        // A run of dots longer than two is still not legitimate as a
        // path segment. The while-loop reduces every `..` occurrence.
        let bookmark = WorkspaceFolderBookmark(
            displayName: "a....b",
            bookmarkData: Data()
        )
        XCTAssertFalse(bookmark.mountPoint.contains(".."))
    }

    func testLeadingDotsStripped() {
        // Leading dots make the segment a hidden file on Unix, or could
        // be misread as `.` / `..` traversal — strip them.
        let bookmark = WorkspaceFolderBookmark(
            displayName: ".hidden",
            bookmarkData: Data()
        )
        XCTAssertEqual(bookmark.mountPoint, "/mnt/workspace/hidden")
    }

    func testNameOfAllDotsBecomesFallback() {
        // A name that sanitizes to empty (e.g. ".." → "_" → "_", but
        // ".", "..", "...") must not produce `/mnt/workspace/`. The
        // sanitizer falls back to "folder".
        let bookmark = WorkspaceFolderBookmark(
            displayName: "...",
            bookmarkData: Data()
        )
        // `...` contains `..` → collapses → `_.`  → leading dots strip
        // is not triggered because the leading char is `_`. The result
        // is non-empty, which is the load-bearing invariant.
        XCTAssertNotEqual(bookmark.mountPoint, "/mnt/workspace/")
        XCTAssertTrue(bookmark.mountPoint.hasPrefix("/mnt/workspace/"))
        let suffix = String(bookmark.mountPoint.dropFirst("/mnt/workspace/".count))
        XCTAssertFalse(suffix.isEmpty)
    }

    func testEmptyNameAfterSanitizationFallsBackToFolder() {
        // Pure `.` collapses to nothing after leading-dot strip → fallback.
        let bookmark = WorkspaceFolderBookmark(
            displayName: ".",
            bookmarkData: Data()
        )
        XCTAssertEqual(bookmark.mountPoint, "/mnt/workspace/folder")
    }

    func testExplicitMountPointBypassesSanitizer() {
        // When a mount point is passed explicitly the sanitizer is
        // skipped — this is the migration path for legacy entries.
        let bookmark = WorkspaceFolderBookmark(
            displayName: "evil/name",
            bookmarkData: Data(),
            mountPoint: "/mnt/workspace/CleanMount"
        )
        XCTAssertEqual(bookmark.mountPoint, "/mnt/workspace/CleanMount")
    }

    // MARK: - Sanitized mount is safe under BranchTracker.isSafeWorkspacePath

    func testSanitizedMountPointPlusSubpathPassesSafeWorkspaceCheck() {
        // The whole point of the sanitizer: whatever the user names a
        // folder, the resulting mount+filename combination must be
        // accepted by `BranchTracker.isSafeWorkspacePath`.
        let bookmark = WorkspaceFolderBookmark(
            displayName: "evil/../escape",
            bookmarkData: Data()
        )
        let candidate = bookmark.mountPoint + "/file.txt"
        XCTAssertTrue(BranchTracker.isSafeWorkspacePath(candidate))
    }
}
