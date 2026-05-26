import XCTest
@testable import Biscuits

/// Tests for `SkillStore` persistence invariants:
///
/// 1. **Read paths have no filesystem side effects.** Earlier behavior of
///    `resolveSkillDir` fell back to `skillDir(skillID)` for unknown IDs,
///    which has the side effect of CREATING the directory. That meant
///    every read-side call (`loadManifest`, `loadBody`, `loadVersions`,
///    `loadTestCases`, `loadBenchmark`, `delete`) for a nonexistent skill
///    ID accidentally littered `<baseDir>/<skillID>/` empty stubs on disk.
///    The fix returns the URL without creating it; only the explicit save
///    paths still create directories.
///
/// 2. **Atomic writes are 0600.** `save`, `saveVersion`, `saveTestCases`,
///    and `saveBenchmark` wrap their atomic writes in
///    `umask(0o077) + defer { umask(oldMask) }` plus a belt-and-braces
///    `setAttributes 0o600`. Skill content can carry LLM-paraphrased
///    fragments of user pastes (URLs with embedded tokens, PII), so a
///    0644 birth window — even briefly during the atomic temp → rename
///    handoff — would mirror the audit-fix-#91 leak class.
final class SkillStorePersistenceTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    // MARK: - resolveSkillDir read-side no side effects

    /// `loadManifest` for an unknown id used to create an empty
    /// `<baseDir>/<unknownID>/` stub. After the fix, the call returns nil
    /// and leaves the filesystem untouched.
    func testLoadManifestForUnknownIDDoesNotCreateStubDirectory() async {
        let store = SkillStore(baseDir: tempDir)
        let unknownID = "ghost-skill-\(UUID().uuidString)"

        let result = await store.loadManifest(skillID: unknownID)

        XCTAssertNil(result, "Missing skill should return nil, not synthesize an empty manifest")
        let stub = tempDir.appendingPathComponent(unknownID, isDirectory: true)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: stub.path),
            "loadManifest(skillID:) must not create <baseDir>/<id>/ on a cache miss"
        )
    }

    func testLoadBodyForUnknownIDDoesNotCreateStubDirectory() async {
        let store = SkillStore(baseDir: tempDir)
        let unknownID = "ghost-body-\(UUID().uuidString)"

        let result = await store.loadBody(skillID: unknownID)

        XCTAssertNil(result)
        let stub = tempDir.appendingPathComponent(unknownID, isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stub.path))
    }

    func testLoadTestCasesForUnknownIDDoesNotCreateStubDirectory() async {
        let store = SkillStore(baseDir: tempDir)
        let unknownID = "ghost-tests-\(UUID().uuidString)"

        let result = await store.loadTestCases(skillID: unknownID)

        XCTAssertTrue(result.isEmpty, "Missing skill should return empty list")
        let stub = tempDir.appendingPathComponent(unknownID, isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stub.path))
    }

    func testLoadBenchmarkForUnknownIDDoesNotCreateStubDirectory() async {
        let store = SkillStore(baseDir: tempDir)
        let unknownID = "ghost-bench-\(UUID().uuidString)"

        let result = await store.loadBenchmark(skillID: unknownID)

        XCTAssertNil(result)
        let stub = tempDir.appendingPathComponent(unknownID, isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stub.path))
    }

    func testLoadVersionsForUnknownIDDoesNotCreateStubDirectory() async {
        let store = SkillStore(baseDir: tempDir)
        let unknownID = "ghost-versions-\(UUID().uuidString)"

        let result = await store.loadVersions(skillID: unknownID)

        XCTAssertEqual(result.count, 0)
        let stub = tempDir.appendingPathComponent(unknownID, isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stub.path))
    }

    func testDeleteForUnknownIDDoesNotCreateStubDirectory() async {
        let store = SkillStore(baseDir: tempDir)
        let unknownID = "ghost-delete-\(UUID().uuidString)"

        // delete is forgiving — it should silently no-op on a missing id, not
        // create the directory just to then remove it.
        await store.delete(skillID: unknownID)

        let stub = tempDir.appendingPathComponent(unknownID, isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stub.path))
    }

    // MARK: - Atomic write 0600 mode

    /// After `save`, both `manifest.json` and `SKILL.md` must land on disk
    /// at file mode 0600. The umask narrow guards the temp-file birth
    /// window; `setAttributes` is the explicit overwrite guarantee.
    func testSaveLandsManifestAndBodyAt0600() async throws {
        let store = SkillStore(baseDir: tempDir)
        let manifest = SkillManifest(
            name: "test-skill",
            description: "Skill carrying token-like fragments",
            keywords: ["api"]
        )

        try await store.save(manifest: manifest, body: "# test\n\ncontains api_key=sk-abc123")

        let dir = tempDir.appendingPathComponent(manifest.id, isDirectory: true)
        let manifestURL = dir.appendingPathComponent("manifest.json")
        let bodyURL = dir.appendingPathComponent("SKILL.md")

        try assertFileMode(0o600, at: manifestURL)
        try assertFileMode(0o600, at: bodyURL)
    }

    /// Overwriting an existing manifest (e.g. evolution path) must
    /// re-narrow the mode to 0600. The `setAttributes` belt-and-suspenders
    /// covers the case where the pre-existing file sat at broader perms.
    func testSaveRewritesExistingManifestAt0600() async throws {
        let store = SkillStore(baseDir: tempDir)
        let manifest = SkillManifest(name: "overwrite-skill", description: "v1")

        try await store.save(manifest: manifest, body: "v1 body")

        // Manually loosen permissions to simulate a pre-existing file with
        // broad perms (e.g. one written before the umask fix landed).
        let dir = tempDir.appendingPathComponent(manifest.id, isDirectory: true)
        let manifestURL = dir.appendingPathComponent("manifest.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifestURL.path)

        try await store.save(manifest: manifest, body: "v2 body")

        try assertFileMode(0o600, at: manifestURL)
    }

    func testSaveVersionLandsAt0600() async throws {
        let store = SkillStore(baseDir: tempDir)
        let manifest = SkillManifest(name: "versioned-skill", description: "v1")
        try await store.save(manifest: manifest, body: "v1")

        let snapshot = SkillVersion(manifest: manifest, body: "v1 snapshot")
        try await store.saveVersion(snapshot, skillID: manifest.id)

        let versionURL = tempDir
            .appendingPathComponent(manifest.id, isDirectory: true)
            .appendingPathComponent("versions", isDirectory: true)
            .appendingPathComponent("\(snapshot.version).json")

        try assertFileMode(0o600, at: versionURL)
    }

    func testSaveTestCasesLandsAt0600() async throws {
        let store = SkillStore(baseDir: tempDir)
        let manifest = SkillManifest(name: "tested-skill", description: "")
        try await store.save(manifest: manifest, body: "body")

        let cases = [
            SkillTestCase(id: 1, prompt: "user prompt", expectedOutput: "expected", assertions: [])
        ]
        try await store.saveTestCases(skillID: manifest.id, cases: cases)

        let casesURL = tempDir
            .appendingPathComponent(manifest.id, isDirectory: true)
            .appendingPathComponent("evals", isDirectory: true)
            .appendingPathComponent("cases.json")

        try assertFileMode(0o600, at: casesURL)
    }

    func testSaveBenchmarkLandsAt0600() async throws {
        let store = SkillStore(baseDir: tempDir)
        let manifest = SkillManifest(name: "benched-skill", description: "")
        try await store.save(manifest: manifest, body: "body")

        let benchmark = SkillBenchmark(
            skillName: manifest.name,
            withSkill: BenchmarkMetrics(passRate: 0.9, avgTokens: 1000, avgDurationSeconds: 1.0),
            baseline: BenchmarkMetrics(passRate: 0.5, avgTokens: 2000, avgDurationSeconds: 2.0),
            iterationNumber: 1,
            timestamp: Date()
        )
        try await store.saveBenchmark(skillID: manifest.id, benchmark: benchmark)

        let resultsURL = tempDir
            .appendingPathComponent(manifest.id, isDirectory: true)
            .appendingPathComponent("evals", isDirectory: true)
            .appendingPathComponent("results.json")

        try assertFileMode(0o600, at: resultsURL)
    }

    // MARK: - Save / load round trip preserves all preservable fields

    /// Save + load is the indirect way to verify SkillAuthor.mutate's
    /// preservation contract: any field on the manifest that the evolution
    /// pipeline wants to preserve must survive a JSON round trip. If a
    /// future codec change drops a field (e.g. removes the
    /// `benchmarkScore` codable key) this test surfaces it before the SLL
    /// pipeline silently loses provenance.
    func testSaveLoadPreservesAllPreservableFields() async throws {
        let store = SkillStore(baseDir: tempDir)
        var original = SkillManifest(
            name: "round-trip",
            description: "preserve me",
            keywords: ["k1", "k2"],
            category: "format",
            parentSkillID: UUID(),
            lineageType: .derived
        )
        original.benchmarkScore = 0.77
        original.childSkillIDs = [UUID()]
        original.version = "3.2.1"

        try await store.save(manifest: original, body: "body")
        let loaded = await store.loadManifest(skillID: original.id)

        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.id, original.id)
        XCTAssertEqual(loaded?.parentSkillID, original.parentSkillID)
        XCTAssertEqual(loaded?.lineageType, original.lineageType)
        XCTAssertEqual(loaded?.childSkillIDs, original.childSkillIDs)
        XCTAssertEqual(loaded?.benchmarkScore, original.benchmarkScore)
        XCTAssertEqual(loaded?.category, original.category)
        XCTAssertEqual(loaded?.version, original.version)
    }

    // MARK: - Test helpers

    private func assertFileMode(_ expected: Int, at url: URL, file: StaticString = #file, line: UInt = #line) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let perms = attrs[.posixPermissions] as? NSNumber else {
            XCTFail("Could not read file mode at \(url.path)", file: file, line: line)
            return
        }
        XCTAssertEqual(
            perms.intValue & 0o777, expected,
            "Expected mode \(String(expected, radix: 8)) at \(url.lastPathComponent), got \(String(perms.intValue & 0o777, radix: 8))",
            file: file, line: line
        )
    }
}
