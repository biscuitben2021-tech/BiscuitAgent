import XCTest
#if canImport(Darwin)
import Darwin
#endif
@testable import Biscuits

/// Tests for `UserProfileStore` — actor-isolated file-backed store for soul.md
/// and memories.md. Covers seeding, atomic-write permissions (umask 0o077 → 0600),
/// dedup, section creation, and the events rolling window.
///
/// `loadSoul()` / `loadMemories()` / `appendMemory()` / `forget()` etc. are all
/// actor-isolated, so each call goes through `await`. `XCTAssert*` macros are
/// autoclosures and don't accept `await` expressions directly — we always
/// extract awaited results into a local first.
final class UserProfileStoreTests: XCTestCase {

    private var tempDir: URL!
    private var store: UserProfileStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = UserProfileStore(base: tempDir)
    }

    override func tearDown() async throws {
        store = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Seeding

    func testEnsureSeededCreatesFilesWithDefaults() async throws {
        try await store.ensureSeeded()
        // `soulFileURL` / `memoriesFileURL` are nonisolated.
        let soulURL = store.soulFileURL()
        let memoriesURL = store.memoriesFileURL()
        XCTAssertTrue(FileManager.default.fileExists(atPath: soulURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: memoriesURL.path))

        let soul = try String(contentsOf: soulURL, encoding: .utf8)
        let memories = try String(contentsOf: memoriesURL, encoding: .utf8)
        XCTAssertEqual(soul, UserProfileStore.defaultSoul)
        XCTAssertEqual(memories, UserProfileStore.defaultMemories)
    }

    func testEnsureSeededIsIdempotent() async throws {
        try await store.ensureSeeded()
        let soulURL = store.soulFileURL()
        try await store.writeSoul("# My edited soul")
        try await store.ensureSeeded()  // must NOT overwrite edited content
        XCTAssertEqual(try String(contentsOf: soulURL, encoding: .utf8), "# My edited soul")
    }

    // MARK: - Atomic-write permissions (umask 0o077 / setAttributes 0o600)

    func testWriteSoulYields0600Permissions() async throws {
        try await store.writeSoul("# private soul")
        let soulURL = store.soulFileURL()
        let attrs = try FileManager.default.attributesOfItem(atPath: soulURL.path)
        let perms = attrs[.posixPermissions] as! NSNumber
        XCTAssertEqual(perms.int16Value, 0o600,
                       "writeSoul must produce a 0600 file; soul.md contains user-identifying content")
    }

    func testWriteMemoriesYields0600Permissions() async throws {
        try await store.writeMemories("# my memories")
        let memoriesURL = store.memoriesFileURL()
        let attrs = try FileManager.default.attributesOfItem(atPath: memoriesURL.path)
        let perms = attrs[.posixPermissions] as! NSNumber
        XCTAssertEqual(perms.int16Value, 0o600,
                       "writeMemories must produce a 0600 file")
    }

    // MARK: - Round-trip

    func testWriteAndLoadRoundTrip() async throws {
        try await store.writeSoul("# soul body")
        try await store.writeMemories("# memories body")
        let soul1 = await store.loadSoul()
        let memories1 = await store.loadMemories()
        XCTAssertEqual(soul1, "# soul body")
        XCTAssertEqual(memories1, "# memories body")

        // Fresh actor reading from the same directory.
        let store2 = UserProfileStore(base: tempDir)
        let soul2 = await store2.loadSoul()
        let memories2 = await store2.loadMemories()
        XCTAssertEqual(soul2, "# soul body")
        XCTAssertEqual(memories2, "# memories body")
    }

    func testResetSoulRestoresDefault() async throws {
        try await store.writeSoul("# customized")
        try await store.resetSoul()
        let soul = await store.loadSoul()
        XCTAssertEqual(soul, UserProfileStore.defaultSoul)
    }

    // MARK: - appendMemory: section creation + dedup

    func testAppendMemoryCreatesMissingSection() async throws {
        try await store.ensureSeeded()
        // Pick a section guaranteed to exist in the default template (facts).
        try await store.appendMemory("Uses iCloud.", section: .facts)
        let body = await store.loadMemories()
        XCTAssertTrue(body.contains("- Uses iCloud."))
    }

    func testAppendMemoryDedupsCaseInsensitively() async throws {
        try await store.ensureSeeded()
        try await store.appendMemory("Lives in NYC.", section: .facts)
        try await store.appendMemory("lives in nyc.", section: .facts)  // duplicate (lowercased)
        let body = await store.loadMemories()
        let count = body.components(separatedBy: "lives in nyc").count - 1
        XCTAssertEqual(count, 1, "case-insensitive dedup must prevent the second insert")
    }

    func testAppendMemoryStripsPlaceholder() async throws {
        try await store.ensureSeeded()
        try await store.appendMemory("First real fact", section: .facts)
        let body = await store.loadMemories()
        // The placeholder line under ## Facts must be stripped once we have a real bullet.
        // (The default template uses `_(unknown yet)_`.)
        let factsSection = body.components(separatedBy: "## Facts").last ?? ""
        XCTAssertFalse(factsSection.contains("_(unknown yet)_"),
                       "placeholder must be removed once a real bullet exists in the section")
    }

    func testAppendMemoryIgnoresEmpty() async throws {
        try await store.ensureSeeded()
        let before = await store.loadMemories()
        try await store.appendMemory("   ", section: .facts)
        let after = await store.loadMemories()
        XCTAssertEqual(before, after, "whitespace-only input must be ignored")
    }

    // MARK: - Events rolling window

    func testAppendMemoryRollingWindowOnEvents() async throws {
        try await store.ensureSeeded()
        for i in 1...25 {
            try await store.appendMemory("Event \(i)", section: .events)
        }
        let body = await store.loadMemories()
        // The first few events must have been dropped (window keeps last 20).
        XCTAssertFalse(body.contains("- Event 1\n"), "events 1–5 must roll out of the window")
        XCTAssertFalse(body.contains("- Event 5\n"))
        XCTAssertTrue(body.contains("- Event 25"))
        XCTAssertTrue(body.contains("- Event 6"), "the last 20 events must remain")
    }

    // MARK: - Forget

    func testForgetRemovesMatchingBullets() async throws {
        try await store.ensureSeeded()
        try await store.appendMemory("Drinks coffee.", section: .facts)
        try await store.appendMemory("Likes tea.", section: .facts)
        try await store.forget(matching: "coffee")
        let body = await store.loadMemories()
        XCTAssertFalse(body.contains("Drinks coffee."))
        XCTAssertTrue(body.contains("Likes tea."))
    }

    func testForgetEmptyNeedleIsNoOp() async throws {
        try await store.ensureSeeded()
        try await store.appendMemory("Keep this.", section: .facts)
        try await store.forget(matching: "")
        let body = await store.loadMemories()
        XCTAssertTrue(body.contains("Keep this."))
    }
}
