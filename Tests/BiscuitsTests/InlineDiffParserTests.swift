import XCTest
@testable import Biscuits

/// Tests for the unified-diff parser that backs `InlineDiffView`
/// (Sources/Biscuits/Views/Apps/InlineDiffView.swift).
///
/// `DiffParser.parse` is a pure helper — turns a unified-diff string into
/// `[FileDiff]`. The parser is reached by the IDE's `ide_diff` tool output
/// and the code-review workflow. A regression here breaks per-hunk
/// accept/reject for every reviewed change, which is a load-bearing UX
/// surface.
///
/// We also exercise the line-count discipline that the view applies on top
/// of the parser output. `InlineDiffView` mounts hunk lines in a LazyVStack
/// but additionally caps each hunk at 2000 lines (the project guardrails UI anti-pattern
/// #5 — never render unbounded text content). The cap itself is `private
/// static`, but we can verify the parser does NOT silently apply the cap
/// (i.e. parsing a 3000-line hunk gives back 3000 line entries; the view
/// trims at render time, not parse time).
final class InlineDiffParserTests: XCTestCase {

    // MARK: - Empty input

    /// Empty string MUST produce zero file diffs. Used to be a crash path
    /// pre-2026-04 — empty stdout from a `git diff` with no changes would
    /// trip the parser's "current file" flush.
    func testEmptyInputProducesNoFiles() {
        XCTAssertTrue(DiffParser.parse("").isEmpty)
    }

    func testWhitespaceOnlyInputProducesNoFiles() {
        XCTAssertTrue(DiffParser.parse("\n\n  \n").isEmpty)
    }

    // MARK: - Single file, single hunk

    /// Verifies the parser produces a single FileDiff with the expected
    /// path stripping (`a/` and `b/` prefixes dropped) and the single
    /// hunk preserves its header verbatim.
    func testSingleFileSingleHunkParsesPathsAndHeader() {
        let diff = """
        diff --git a/foo.swift b/foo.swift
        --- a/foo.swift
        +++ b/foo.swift
        @@ -1,3 +1,4 @@
         line1
        -line2
        +line2_new
        +line3
         line4
        """

        let files = DiffParser.parse(diff)
        XCTAssertEqual(files.count, 1)
        guard let file = files.first else { return XCTFail("expected one file") }
        XCTAssertEqual(file.oldPath, "foo.swift", "a/ prefix must be stripped")
        XCTAssertEqual(file.newPath, "foo.swift", "b/ prefix must be stripped")
        XCTAssertEqual(file.hunks.count, 1)
        XCTAssertEqual(file.hunks.first?.header, "@@ -1,3 +1,4 @@")
    }

    // MARK: - Line kinds

    /// Each line in the hunk is classified into its `DiffLine.Kind`. A
    /// regression in classification would render additions as deletions
    /// (green vs. red) in the InlineDiffView, which is a load-bearing
    /// distinction for the user's accept/reject decision.
    func testLineKindsClassifyCorrectly() {
        let diff = """
        diff --git a/x b/x
        --- a/x
        +++ b/x
        @@ -1,2 +1,3 @@
         ctx
        -del
        +add
        +add2
        """
        let files = DiffParser.parse(diff)
        let lines = files.first?.hunks.first?.lines ?? []
        // hunkHeader, context, deletion, addition, addition
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(lines[0].kind, .hunkHeader)
        XCTAssertEqual(lines[1].kind, .context)
        XCTAssertEqual(lines[1].text, "ctx", "leading space must be stripped from context body")
        XCTAssertEqual(lines[2].kind, .deletion)
        XCTAssertEqual(lines[2].text, "del", "leading '-' must be stripped from deletion body")
        XCTAssertEqual(lines[3].kind, .addition)
        XCTAssertEqual(lines[3].text, "add", "leading '+' must be stripped from addition body")
        XCTAssertEqual(lines[4].kind, .addition)
        XCTAssertEqual(lines[4].text, "add2")
    }

    // MARK: - Line number tracking

    /// Additions advance lineNew; deletions advance lineOld; context
    /// advances both. The view uses these numbers in its gutter — if they
    /// drift, the user sees the wrong line numbers next to the wrong
    /// changes and accept/reject becomes unsafe.
    func testLineNumbersAdvanceCorrectly() {
        let diff = """
        diff --git a/y b/y
        --- a/y
        +++ b/y
        @@ -10,3 +10,4 @@
         a
        -b
        +b_new
        +c_new
         d
        """
        let files = DiffParser.parse(diff)
        let lines = files.first?.hunks.first?.lines ?? []
        // Skip lines[0] which is the hunkHeader (lineNumber: nil).
        XCTAssertNil(lines[0].lineNumber)
        // context "a" — both old and new are at 10; we record lineNew (10).
        XCTAssertEqual(lines[1].lineNumber, 10)
        // deletion "b" records the OLD line number (11 after advancing past "a").
        XCTAssertEqual(lines[2].lineNumber, 11)
        // addition "b_new" records the NEW line number; new advanced to 11.
        XCTAssertEqual(lines[3].lineNumber, 11)
        // addition "c_new" — new advanced to 12.
        XCTAssertEqual(lines[4].lineNumber, 12)
    }

    // MARK: - Multiple files

    /// `diff --git` between blocks flushes the previous file and starts a
    /// fresh one. Each file's hunks must stay scoped to that file.
    func testMultipleFilesEachWithOwnHunks() {
        let diff = """
        diff --git a/first.swift b/first.swift
        --- a/first.swift
        +++ b/first.swift
        @@ -1,1 +1,2 @@
         keep
        +added
        diff --git a/second.swift b/second.swift
        --- a/second.swift
        +++ b/second.swift
        @@ -1,1 +1,1 @@
        -gone
        +renamed
        """
        let files = DiffParser.parse(diff)
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(files[0].oldPath, "first.swift")
        XCTAssertEqual(files[1].oldPath, "second.swift")
        XCTAssertEqual(files[0].hunks.count, 1)
        XCTAssertEqual(files[1].hunks.count, 1)
    }

    // MARK: - Multiple hunks within a single file

    /// Two `@@` blocks in one file MUST produce two `DiffHunk`s.
    func testMultipleHunksInSingleFile() {
        let diff = """
        diff --git a/file.swift b/file.swift
        --- a/file.swift
        +++ b/file.swift
        @@ -1,2 +1,3 @@
         a
        +b
        @@ -10,1 +11,2 @@
         c
        +d
        """
        let files = DiffParser.parse(diff)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files.first?.hunks.count, 2)
    }

    // MARK: - Pathological hunk size

    /// The parser must NOT apply InlineDiffView's per-hunk render cap. The
    /// view trims at render time so the full hunk remains available for
    /// `apply/reject` accounting. If the parser starts truncating itself,
    /// applying changes from large hunks would silently drop the tail.
    ///
    /// 3000 added lines >> the view's 2000-line render cap.
    func testLargeHunkPreservesAllLinesAtParseTime() {
        var diff = """
        diff --git a/big b/big
        --- a/big
        +++ b/big
        @@ -1,1 +1,3001 @@
         keep
        """
        for i in 0..<3000 {
            diff += "\n+addition_\(i)"
        }

        let files = DiffParser.parse(diff)
        let hunkLines = files.first?.hunks.first?.lines ?? []
        // hunkHeader + context + 3000 additions = 3002.
        XCTAssertEqual(hunkLines.count, 3002,
                       "parser must not truncate; view is responsible for capping")
    }

    // MARK: - Path prefix discipline

    /// When the diff uses `--- a/path` / `+++ b/path`, the leading
    /// `a/`/`b/` prefixes MUST be stripped. A regression here surfaces
    /// the IDE's repo-relative paths as `a/foo.swift` instead of
    /// `foo.swift` in the file header.
    func testPathPrefixesAreStrippedFromMinusPlusLines() {
        let diff = """
        diff --git a/dir/file.swift b/dir/file.swift
        --- a/dir/file.swift
        +++ b/dir/file.swift
        @@ -1,1 +1,1 @@
        -x
        +y
        """
        let files = DiffParser.parse(diff)
        XCTAssertEqual(files.first?.oldPath, "dir/file.swift")
        XCTAssertEqual(files.first?.newPath, "dir/file.swift")
    }

    // MARK: - File-rename detection (new / deleted file)

    /// `/dev/null` on the old side means the file is new; on the new
    /// side it means the file was deleted. These flags drive the
    /// status badge in `InlineDiffView`.
    func testNewFileDetectionViaDevNull() {
        let diff = """
        diff --git a/new.swift b/new.swift
        --- /dev/null
        +++ b/new.swift
        @@ -0,0 +1,1 @@
        +brand new
        """
        let files = DiffParser.parse(diff)
        guard let file = files.first else { return XCTFail() }
        XCTAssertTrue(file.isNewFile, "/dev/null on the old side must mark new file")
        XCTAssertFalse(file.isDeleted)
    }

    func testDeletedFileDetectionViaDevNull() {
        let diff = """
        diff --git a/gone.swift b/gone.swift
        --- a/gone.swift
        +++ /dev/null
        @@ -1,1 +0,0 @@
        -bye
        """
        let files = DiffParser.parse(diff)
        guard let file = files.first else { return XCTFail() }
        XCTAssertTrue(file.isDeleted)
        XCTAssertFalse(file.isNewFile)
    }

    // MARK: - Malformed input doesn't crash

    /// A truncated diff (header but no hunks) must not crash and must
    /// still produce a `FileDiff` with zero hunks. Real-world `git diff`
    /// output can end mid-stream when piped — the parser should be
    /// permissive, not strict.
    func testTruncatedHeaderOnlyProducesEmptyHunks() {
        let diff = """
        diff --git a/half.swift b/half.swift
        --- a/half.swift
        +++ b/half.swift
        """
        let files = DiffParser.parse(diff)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files.first?.hunks.count, 0)
    }

    // MARK: - fileName convenience

    /// `FileDiff.fileName` picks the new path when set, falling back to
    /// the old path on deletes. The InlineDiffView header reads this.
    func testFileNameFallsBackToOldPathOnDelete() {
        let diff = """
        diff --git a/legacy.swift b/legacy.swift
        --- a/legacy.swift
        +++ /dev/null
        @@ -1,1 +0,0 @@
        -bye
        """
        let files = DiffParser.parse(diff)
        // newPath is "/dev/null" — fileName must derive from oldPath.
        XCTAssertEqual(files.first?.fileName, "null",
                       "lastPathComponent of /dev/null is 'null' — falling back to oldPath")
    }
}
