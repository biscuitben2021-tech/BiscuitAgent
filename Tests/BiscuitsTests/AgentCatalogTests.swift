import XCTest
@testable import Biscuits

/// Tests for `AgentCatalog`. Coverage focuses on the recent path-traversal fix:
///   1. Symlinks inside the agents directory MUST be skipped during enumeration.
///   2. Survivor paths MUST resolve to a location inside the canonicalised root.
///   3. Bundle-to-user-dir copy MUST refuse destinations outside the agents root
///      AND must skip symlinks inside the source.
@MainActor
final class AgentCatalogTests: XCTestCase {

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

    // MARK: - Helpers

    private func writeAgent(at url: URL, name: String, division: String = "engineering") throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let body = """
        ---
        name: \(name)
        vibe: test
        ---
        ## Identity
        Hi.
        """
        try body.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Basic loading

    func testEmptyDirectoryLoadsNothing() async {
        let agentsDir = tempDir.appendingPathComponent("Agents", isDirectory: true)
        try? FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        let catalog = AgentCatalog(agentsDirectory: agentsDir, sourceDirectory: nil)
        await catalog.loadAll()
        XCTAssertTrue(catalog.isLoaded)
        XCTAssertEqual(catalog.agents.count, 0)
    }

    func testLoadsAgentFromDivisionSubdir() async throws {
        let agentsDir = tempDir.appendingPathComponent("Agents", isDirectory: true)
        try writeAgent(at: agentsDir.appendingPathComponent("engineering/coder.md"),
                       name: "Coder")
        let catalog = AgentCatalog(agentsDirectory: agentsDir, sourceDirectory: nil)
        await catalog.loadAll()
        XCTAssertEqual(catalog.agents.count, 1)
        XCTAssertEqual(catalog.agents.first?.name, "Coder")
        XCTAssertEqual(catalog.agents.first?.division, "engineering")
    }

    func testFilesAtRootLevelAreSkipped() async throws {
        // A `.md` directly under `Agents/` (no division subdir) must be skipped
        // — agents are expected to live in `Agents/<division>/<id>.md`.
        let agentsDir = tempDir.appendingPathComponent("Agents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        try writeAgent(at: agentsDir.appendingPathComponent("rootless.md"), name: "Rootless")
        try writeAgent(at: agentsDir.appendingPathComponent("design/icon.md"), name: "Icon")

        let catalog = AgentCatalog(agentsDirectory: agentsDir, sourceDirectory: nil)
        await catalog.loadAll()
        XCTAssertEqual(catalog.agents.count, 1)
        XCTAssertEqual(catalog.agents.first?.name, "Icon")
    }

    func testReadmeFilesSkipped() async throws {
        let agentsDir = tempDir.appendingPathComponent("Agents", isDirectory: true)
        try writeAgent(at: agentsDir.appendingPathComponent("engineering/README.md"),
                       name: "Should be skipped")
        try writeAgent(at: agentsDir.appendingPathComponent("engineering/real.md"),
                       name: "Real Agent")
        let catalog = AgentCatalog(agentsDirectory: agentsDir, sourceDirectory: nil)
        await catalog.loadAll()
        XCTAssertEqual(catalog.agents.count, 1)
        XCTAssertEqual(catalog.agents.first?.name, "Real Agent")
    }

    // MARK: - Path traversal: symlink skip (BUG FIX)

    func testSymlinkedFileInsideAgentsDirIsSkipped() async throws {
        // Place a target file OUTSIDE the agents dir with attacker-controlled
        // content, then drop a symlink to it INSIDE the agents dir. The
        // loader must refuse to parse what the symlink points at.
        let outside = tempDir.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let attackerMD = outside.appendingPathComponent("attacker.md")
        try writeAgent(at: attackerMD, name: "ShouldNotLoad")

        let agentsDir = tempDir.appendingPathComponent("Agents", isDirectory: true)
        let division = agentsDir.appendingPathComponent("engineering", isDirectory: true)
        try FileManager.default.createDirectory(at: division, withIntermediateDirectories: true)

        // Also drop one legit agent so the catalog doesn't trivially come back
        // empty for an unrelated reason.
        try writeAgent(at: division.appendingPathComponent("real.md"), name: "Real")

        let linkURL = division.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(
            atPath: linkURL.path,
            withDestinationPath: attackerMD.path
        )

        let catalog = AgentCatalog(agentsDirectory: agentsDir, sourceDirectory: nil)
        await catalog.loadAll()
        XCTAssertEqual(catalog.agents.count, 1)
        XCTAssertEqual(catalog.agents.first?.name, "Real")
        XCTAssertFalse(catalog.agents.contains(where: { $0.name == "ShouldNotLoad" }),
                       "symlink-targeted file must not be loaded")
    }

    func testSymlinkedDirectoryInsideAgentsDirIsSkipped() async throws {
        // A symlinked division directory pointing at an outside tree would let
        // the enumerator walk into attacker-controlled `.md` files. Even though
        // FileManager's enumerator follows directory links by default, the
        // resolved-path containment check rejects each survivor that doesn't
        // canonicalise back inside the agents root.
        let outsideDiv = tempDir.appendingPathComponent("outside-division", isDirectory: true)
        try writeAgent(at: outsideDiv.appendingPathComponent("evil.md"), name: "Evil")

        let agentsDir = tempDir.appendingPathComponent("Agents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)

        let linkedDiv = agentsDir.appendingPathComponent("rogue")
        try FileManager.default.createSymbolicLink(
            atPath: linkedDiv.path,
            withDestinationPath: outsideDiv.path
        )

        let catalog = AgentCatalog(agentsDirectory: agentsDir, sourceDirectory: nil)
        await catalog.loadAll()
        XCTAssertFalse(catalog.agents.contains(where: { $0.name == "Evil" }),
                       "files reachable only via a symlinked division must be skipped")
    }

    // MARK: - Bundle-to-user-dir copy (BUG FIX)

    func testBundleCopyPopulatesEmptyAgentsDir() async throws {
        let source = tempDir.appendingPathComponent("bundle-source")
        try writeAgent(at: source.appendingPathComponent("engineering/coder.md"),
                       name: "Bundled Coder")

        let dest = tempDir.appendingPathComponent("user-agents")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        let catalog = AgentCatalog(agentsDirectory: dest, sourceDirectory: source)
        await catalog.loadAll()

        XCTAssertEqual(catalog.agents.count, 1)
        XCTAssertEqual(catalog.agents.first?.name, "Bundled Coder")
        // The file should physically exist in the destination after copy.
        let copied = dest.appendingPathComponent("engineering/coder.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied.path))
    }

    func testBundleCopySkipsIfDestAlreadyPopulated() async throws {
        // If the agents dir already has subdirectories, copy must be skipped so
        // user-edited agents aren't clobbered on subsequent launches.
        let source = tempDir.appendingPathComponent("bundle-source")
        try writeAgent(at: source.appendingPathComponent("engineering/from-bundle.md"),
                       name: "FromBundle")

        let dest = tempDir.appendingPathComponent("user-agents")
        try writeAgent(at: dest.appendingPathComponent("engineering/user-own.md"),
                       name: "UserOwn")

        let catalog = AgentCatalog(agentsDirectory: dest, sourceDirectory: source)
        await catalog.loadAll()
        XCTAssertEqual(catalog.agents.count, 1)
        XCTAssertEqual(catalog.agents.first?.name, "UserOwn")
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            dest.appendingPathComponent("engineering/from-bundle.md").path),
                       "bundle copy must not run when destination already has subdirs")
    }

    func testBundleCopySkipsSymlinksInSource() async throws {
        // A symlink inside the bundled source must not be copied — could
        // smuggle attacker-controlled content if the source ever becomes
        // user-editable.
        let externalTarget = tempDir.appendingPathComponent("external")
        try writeAgent(at: externalTarget.appendingPathComponent("evil.md"), name: "Evil")

        let source = tempDir.appendingPathComponent("bundle-source")
        try writeAgent(at: source.appendingPathComponent("engineering/safe.md"), name: "Safe")
        let divisionDir = source.appendingPathComponent("engineering")
        let symLink = divisionDir.appendingPathComponent("linked.md")
        try FileManager.default.createSymbolicLink(
            atPath: symLink.path,
            withDestinationPath: externalTarget.appendingPathComponent("evil.md").path
        )

        let dest = tempDir.appendingPathComponent("user-agents")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        let catalog = AgentCatalog(agentsDirectory: dest, sourceDirectory: source)
        await catalog.loadAll()

        XCTAssertTrue(catalog.agents.contains(where: { $0.name == "Safe" }))
        XCTAssertFalse(catalog.agents.contains(where: { $0.name == "Evil" }),
                       "symlinked bundle file must not be copied/loaded")
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            dest.appendingPathComponent("engineering/linked.md").path),
                       "the symlink itself must not be copied")
    }

    func testBundleCopyWhenSourceMissingDoesNotCrash() async throws {
        let dest = tempDir.appendingPathComponent("user-agents")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let bogusSource = tempDir.appendingPathComponent("does-not-exist")
        let catalog = AgentCatalog(agentsDirectory: dest, sourceDirectory: bogusSource)
        await catalog.loadAll()
        XCTAssertTrue(catalog.isLoaded)
        XCTAssertEqual(catalog.agents.count, 0)
    }

    // MARK: - Lookup helpers

    func testAgentLookupByID() async throws {
        let agentsDir = tempDir.appendingPathComponent("Agents", isDirectory: true)
        try writeAgent(at: agentsDir.appendingPathComponent("engineering/a.md"), name: "A")
        try writeAgent(at: agentsDir.appendingPathComponent("design/b.md"), name: "B")
        let catalog = AgentCatalog(agentsDirectory: agentsDir, sourceDirectory: nil)
        await catalog.loadAll()
        XCTAssertNotNil(catalog.agent(byID: "a"))
        XCTAssertNotNil(catalog.agent(byID: "b"))
        XCTAssertNil(catalog.agent(byID: "missing"))
    }

    func testAgentsInDivisionFilter() async throws {
        let agentsDir = tempDir.appendingPathComponent("Agents", isDirectory: true)
        try writeAgent(at: agentsDir.appendingPathComponent("engineering/a.md"), name: "A")
        try writeAgent(at: agentsDir.appendingPathComponent("design/b.md"), name: "B")
        let catalog = AgentCatalog(agentsDirectory: agentsDir, sourceDirectory: nil)
        await catalog.loadAll()
        XCTAssertEqual(catalog.agents(inDivision: "engineering").count, 1)
        XCTAssertEqual(catalog.agents(inDivision: "design").count, 1)
        XCTAssertTrue(catalog.agents(inDivision: "nonsense").isEmpty)
    }

    func testSearchMatchesByNameDescriptionVibe() async throws {
        let agentsDir = tempDir.appendingPathComponent("Agents", isDirectory: true)
        try writeAgent(at: agentsDir.appendingPathComponent("eng/zed.md"), name: "Zed Master")
        let catalog = AgentCatalog(agentsDirectory: agentsDir, sourceDirectory: nil)
        await catalog.loadAll()
        XCTAssertEqual(catalog.search(query: "zed").count, 1)
        XCTAssertEqual(catalog.search(query: "ZED").count, 1, "search must be case-insensitive")
        XCTAssertTrue(catalog.search(query: "nope").isEmpty)
        XCTAssertEqual(catalog.search(query: "").count, catalog.agents.count,
                       "empty query returns the full list")
    }
}
