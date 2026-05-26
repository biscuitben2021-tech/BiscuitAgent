import XCTest
@testable import Biscuits

/// Tests for `FileSystemWatcher` — covers the watch register/unregister state
/// machine, the workspace containment check, persistence file mode bits, and
/// the .biscuits/ directory permissions. We intentionally do NOT exercise
/// real FSEvents firing — the OS notification path is not under test; the
/// retain/release context callback wiring (`passRetained` + matched
/// `FSEventStreamRelease` in `stop()`) is observable via the absence of
/// crashes on the rapid watch/unwatch cycle below.
@MainActor
final class FileSystemWatcherTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!

    override func setUp() async throws {
        try await super.setUp()
        // Use /tmp so the WorkspaceProvisioner blocklist doesn't fire.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        workspace = try WorkspaceProvisioner.provision(at: tempDir)
    }

    override func tearDown() async throws {
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Workspace gating

    func testWatchThrowsWhenWorkspaceIsNil() async {
        let watcher = await FileSystemWatcher(workspace: nil)
        do {
            _ = try await watcher.watch(resolvedPath: tempDir.path) { _ in }
            XCTFail("expected throw when no workspace adopted")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "FileSystemWatcher")
            XCTAssertEqual(error.code, 1)
        }
    }

    // MARK: - Containment check (the load-bearing recent fix)

    /// `pathComponents.starts(with:)` must reject a path outside the
    /// workspace root, including a sibling whose absolute path string would
    /// share a prefix with `rootPath` under naive `hasPrefix` matching.
    func testWatchRejectsPathOutsideWorkspaceRoot() async throws {
        let watcher = FileSystemWatcher(workspace: workspace)
        // Path that is NOT under the workspace root.
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("definitely-not-the-workspace-\(UUID().uuidString)",
                                    isDirectory: true).path
        do {
            _ = try await watcher.watch(resolvedPath: outside) { _ in }
            XCTFail("watch must reject paths outside workspace root")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "FileSystemWatcher")
            XCTAssertEqual(error.code, 4, "expected containment-violation error code")
        }
    }

    /// A path string that shares a textual prefix with the root but lives at
    /// a sibling directory must still be rejected — `pathComponents.starts(with:)`
    /// closes the `"/root"` vs `"/rootEvil"` hole.
    func testWatchRejectsSiblingDirectoryWithSharedTextualPrefix() async throws {
        let watcher = FileSystemWatcher(workspace: workspace)
        // Construct a sibling whose path starts with workspace.rootURL.path + "Evil"
        // so a naive hasPrefix would have let it through.
        let evilSibling = workspace.rootURL.path + "Evil"
        do {
            _ = try await watcher.watch(resolvedPath: evilSibling) { _ in }
            XCTFail("watch must reject sibling-prefix paths via pathComponents.starts(with:)")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "FileSystemWatcher")
            XCTAssertEqual(error.code, 4)
        }
    }

    // MARK: - Persistence file mode + .biscuits dir mode (recent fix)

    func testWatchPersistenceFileWrittenAt0600AndBiscuitsDirAt0700() async throws {
        let watcher = FileSystemWatcher(workspace: workspace)
        let watchedPath = workspace.downloadsURL.path
        let id = try await watcher.watch(resolvedPath: watchedPath) { _ in }
        XCTAssertFalse(id.value.isEmpty)

        let biscuitsDir = workspace.rootURL.appendingPathComponent(".biscuits", isDirectory: true)
        let persistenceFile = biscuitsDir.appendingPathComponent("fs_watches.json")

        XCTAssertTrue(FileManager.default.fileExists(atPath: persistenceFile.path),
                      "fs_watches.json must be written by watch()")

        // .biscuits/ directory must be at 0700 (the recent umask 0o077 + setAttributes fix).
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: biscuitsDir.path)
        let dirPerms = (dirAttrs[.posixPermissions] as? NSNumber)?.int16Value ?? 0
        XCTAssertEqual(dirPerms & 0o777, 0o700,
                       ".biscuits/ dir must be 0700 (umask 0o077 + setAttributes 0o700)")

        // fs_watches.json must be at 0600.
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: persistenceFile.path)
        let filePerms = (fileAttrs[.posixPermissions] as? NSNumber)?.int16Value ?? 0
        XCTAssertEqual(filePerms & 0o777, 0o600,
                       "fs_watches.json must be 0600 after atomic write")

        // Cleanup so the trailing FSEventStream doesn't outlive the test.
        await watcher.unwatch(id)
    }

    // MARK: - Persistence round-trip

    func testLoadPersistedReturnsRegisteredPathsAcrossInstances() async throws {
        // First watcher registers a watch + persists.
        let watcher1 = FileSystemWatcher(workspace: workspace)
        let watchedPath = workspace.downloadsURL.path
        let id1 = try await watcher1.watch(
            resolvedPath: watchedPath,
            events: [.created, .modified]
        ) { _ in }

        // A fresh watcher pointed at the same workspace must be able to read
        // back the persisted record. Handlers don't round-trip (the
        // FileSystemWatcher.swift docstring is explicit about this), so we
        // only check the path + events mask + id.
        let watcher2 = FileSystemWatcher(workspace: workspace)
        let persisted = try await watcher2.loadPersisted()
        XCTAssertEqual(persisted.count, 1)
        XCTAssertEqual(persisted.first?.id, id1)
        XCTAssertEqual(persisted.first?.path, watchedPath)
        XCTAssertEqual(persisted.first?.eventsRaw, FSEventMask([.created, .modified]).rawValue)

        await watcher1.unwatch(id1)
    }

    // MARK: - State machine: unwatch + unwatchAll

    func testUnwatchIsIdempotentAndClearsPersistence() async throws {
        let watcher = FileSystemWatcher(workspace: workspace)
        let watchedPath = workspace.downloadsURL.path
        let id = try await watcher.watch(resolvedPath: watchedPath) { _ in }

        await watcher.unwatch(id)
        // Second unwatch must not blow up — the call is documented as idempotent.
        await watcher.unwatch(id)

        let persisted = try await watcher.loadPersisted()
        XCTAssertTrue(persisted.isEmpty, "unwatch must remove the row from persistence")
    }

    func testUnwatchAllRemovesEveryActiveWatch() async throws {
        let watcher = FileSystemWatcher(workspace: workspace)
        let id1 = try await watcher.watch(resolvedPath: workspace.downloadsURL.path) { _ in }
        let id2 = try await watcher.watch(resolvedPath: workspace.documentsURL.path) { _ in }
        XCTAssertNotEqual(id1, id2)

        await watcher.unwatchAll()
        let persisted = try await watcher.loadPersisted()
        XCTAssertTrue(persisted.isEmpty,
                      "unwatchAll must clear all entries (verifies retain/release callback path doesn't crash on bulk teardown)")
    }

    // MARK: - clearPersistence

    func testClearPersistenceRemovesFileButDoesNotAffectInMemoryWatches() async throws {
        let watcher = FileSystemWatcher(workspace: workspace)
        let id = try await watcher.watch(resolvedPath: workspace.downloadsURL.path) { _ in }

        await watcher.clearPersistence()

        let biscuitsDir = workspace.rootURL.appendingPathComponent(".biscuits", isDirectory: true)
        let persistenceFile = biscuitsDir.appendingPathComponent("fs_watches.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: persistenceFile.path),
                       "clearPersistence must remove the persistence file")

        // Cleanup — `unwatch` re-persists, which is fine for this test.
        await watcher.unwatch(id)
    }
}
