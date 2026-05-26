import XCTest
@testable import Biscuits

final class LessonsStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - 0o600 seed write (recent fix — TOCTOU narrowing)

    /// First write to lessons.md should land 0o600 because the seed write
    /// goes through `umask(0o077)` + belt-and-suspenders setAttributes.
    func testSeedDismissalWriteIsOwnerReadWriteOnly() async throws {
        let store = LessonsStore(base: tempDir)
        await store.recordDismissal(
            question: "should I use python or rust",
            goal: "build a thing",
            assumption: "use python"
        )

        let lessonsURL = tempDir.appendingPathComponent("lessons.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lessonsURL.path))

        let attrs = try FileManager.default.attributesOfItem(atPath: lessonsURL.path)
        let perm = attrs[.posixPermissions] as? NSNumber
        XCTAssertEqual(perm?.intValue, 0o600,
                       "Seed write must be 0o600 to avoid leaking PII fragments")
    }

    /// Same fix path for the decisions plan.md.
    func testSeedDecisionWriteIsOwnerReadWriteOnly() async throws {
        let store = LessonsStore(base: tempDir)
        await store.recordDecision(
            goal: "do thing",
            suppressedQuestion: "format?",
            assumption: "markdown",
            conversationID: nil
        )
        let planURL = tempDir.appendingPathComponent("plan.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: planURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: planURL.path)
        let perm = attrs[.posixPermissions] as? NSNumber
        XCTAssertEqual(perm?.intValue, 0o600)
    }

    /// Append-path fix: if a pre-existing lessons.md was 0o644 from a legacy
    /// install, the next append must re-tighten it to 0o600.
    func testAppendOnLegacyFileTightensPermissionsTo600() async throws {
        let lessonsURL = tempDir.appendingPathComponent("lessons.md")
        // Pre-create with deliberately too-wide perms (simulating legacy state).
        let header = "# Calibrator Lessons\n\n"
        try header.write(to: lessonsURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lessonsURL.path)
        let before = try FileManager.default.attributesOfItem(atPath: lessonsURL.path)
        XCTAssertEqual((before[.posixPermissions] as? NSNumber)?.intValue, 0o644)

        let store = LessonsStore(base: tempDir)
        await store.recordDismissal(
            question: "wider then narrower",
            goal: "g",
            assumption: "a"
        )

        let after = try FileManager.default.attributesOfItem(atPath: lessonsURL.path)
        XCTAssertEqual((after[.posixPermissions] as? NSNumber)?.intValue, 0o600,
                       "Append on a legacy 0644 file must tighten to 0600")
    }

    func testAppendOnLegacyPlanTightensPermissionsTo600() async throws {
        let planURL = tempDir.appendingPathComponent("plan.md")
        try "# Calibrator Decisions Log\n\n".write(to: planURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: planURL.path)

        let store = LessonsStore(base: tempDir)
        await store.recordDecision(
            goal: "g",
            suppressedQuestion: "q",
            assumption: "a",
            conversationID: nil
        )

        let after = try FileManager.default.attributesOfItem(atPath: planURL.path)
        XCTAssertEqual((after[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    // MARK: - Workspace containment via per-base init

    /// `LessonsStore(base:)` must keep every file rooted under the supplied
    /// directory. A second store with a different base must be fully
    /// isolated — no cross-contamination, no file written outside the base.
    func testWorkspaceContainmentByBaseDirectory() async throws {
        let baseA = tempDir.appendingPathComponent("A", isDirectory: true)
        let baseB = tempDir.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: baseA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: baseB, withIntermediateDirectories: true)

        let storeA = LessonsStore(base: baseA)
        let storeB = LessonsStore(base: baseB)

        await storeA.recordDismissal(question: "alpha question", goal: "ag", assumption: "aa")
        await storeB.recordDismissal(question: "beta question", goal: "bg", assumption: "ba")

        let lessonsA = baseA.appendingPathComponent("lessons.md")
        let lessonsB = baseB.appendingPathComponent("lessons.md")
        let aText = try String(contentsOf: lessonsA, encoding: .utf8)
        let bText = try String(contentsOf: lessonsB, encoding: .utf8)

        XCTAssertTrue(aText.contains("alpha question"))
        XCTAssertFalse(aText.contains("beta question"))
        XCTAssertTrue(bText.contains("beta question"))
        XCTAssertFalse(bText.contains("alpha question"))

        // Nothing outside the per-base directories.
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            tempDir.appendingPathComponent("lessons.md").path))
    }

    // MARK: - Newline / single-line rendering

    /// Multi-line user input must serialize onto one markdown line so the
    /// "---" delimiter parser can recover entries on reload.
    func testMultilineDismissalCollapsedToSingleLine() async throws {
        let store = LessonsStore(base: tempDir)
        await store.recordDismissal(
            question: "line one\nline two\rline three",
            goal: "g",
            assumption: "a"
        )
        let lessonsURL = tempDir.appendingPathComponent("lessons.md")
        let body = try String(contentsOf: lessonsURL, encoding: .utf8)
        XCTAssertTrue(body.contains("Q: line one line two line three"))
    }

    // MARK: - Roundtrip via reset

    func testResetClearsBothFiles() async throws {
        let store = LessonsStore(base: tempDir)
        await store.recordDismissal(question: "x is bigger", goal: "g", assumption: "a")
        await store.recordDecision(goal: "g", suppressedQuestion: "y", assumption: "z", conversationID: nil)
        let lessonsURL = tempDir.appendingPathComponent("lessons.md")
        let planURL = tempDir.appendingPathComponent("plan.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lessonsURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: planURL.path))

        await store.reset()
        XCTAssertFalse(FileManager.default.fileExists(atPath: lessonsURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: planURL.path))

        // After reset, the in-memory cache should be empty too.
        let dismissals = await store.recentDismissals()
        XCTAssertTrue(dismissals.isEmpty)
    }

    // MARK: - Recent dismissals capped + newest-first

    func testRecentDismissalsReturnedNewestFirst() async {
        let store = LessonsStore(base: tempDir)
        await store.recordDismissal(question: "first dismissed query", goal: "g", assumption: "a")
        await store.recordDismissal(question: "second dismissed query", goal: "g", assumption: "a")
        await store.recordDismissal(question: "third dismissed query", goal: "g", assumption: "a")
        let recent = await store.recentDismissals(limit: 10)
        XCTAssertEqual(recent.count, 3)
        // Newest-first ordering.
        XCTAssertTrue(recent[0].question.contains("third"))
        XCTAssertTrue(recent[2].question.contains("first"))
    }
}
