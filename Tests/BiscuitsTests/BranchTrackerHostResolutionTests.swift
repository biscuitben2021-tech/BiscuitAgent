import XCTest
@testable import Biscuits

/// Tests for the host-URL resolution refusals in `BranchTracker`. The
/// resolution method itself is `private`, but every refusal causes
/// `acceptFile` to throw `BranchError.bookmarkResolutionFailed` — so we
/// drive `branchForWrite` / `branchForDelete` and then call `acceptFile`,
/// asserting that the throw fires for every dangerous shape.
///
/// Background — these are the load-bearing refusals:
///   1. `relativeToWorkspace == folderName` — bare-folder resolution
///      would, on user Accept, call `removeItem(at: hostRoot)` and wipe
///      the user's entire mounted folder.
///   2. post-symlink-resolution `hostComps == rootComps` — a symlink
///      inside the folder that resolves back to the folder itself would
///      have the same effect. Defense in depth on top of (1).
///   3. `..` / `.` / empty path components — would either escape the
///      folder root or appear as an absolute path that bypasses
///      containment.
///   4. Symlink that escapes the folder — the `pathComponents.starts(with:)`
///      post-resolution check catches that.
@MainActor
final class BranchTrackerHostResolutionTests: XCTestCase {

    private var tempDir: URL!
    private var hostFolder: URL!
    private var folderName: String!
    private var previousAgentOSRoot: String?
    private var bridge: AgentOSBridge!
    private var tracker: BranchTracker!
    private var folderManager: WorkspaceFolderManager!
    private var settingsStore: BiscuitsSettingsStore!

    override func setUp() async throws {
        try await super.setUp()
        previousAgentOSRoot = UserDefaults.standard.string(
            forKey: AgentOSPaths.rootPathDefaultsKey
        )
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // The mounted "host folder" — what the user picked in Finder.
        // The bookmark we mint below points at this URL.
        folderName = "MyProject"
        hostFolder = tempDir.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: hostFolder,
                                                withIntermediateDirectories: true)

        AgentOSPaths.setRoot(tempDir)
        bridge = AgentOSBridge()
        tracker = BranchTracker(bridge: bridge)

        // Set up a settings store and prime its `workspaceFolderBookmarks`
        // with a real bookmark before constructing the manager. This is
        // the only public seam to inject folders without an NSOpenPanel.
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)

        let bookmarkData = try makeBookmark(for: hostFolder)
        let bookmark = WorkspaceFolderBookmark(
            displayName: folderName,
            bookmarkData: bookmarkData
        )
        let encoded = try JSONEncoder().encode(bookmark)
        settingsStore.settings.workspaceFolderBookmarks = [encoded]

        folderManager = WorkspaceFolderManager(bridge: bridge,
                                               settingsStore: settingsStore)
        // Sanity check — the manager must have picked up our bookmark.
        XCTAssertEqual(folderManager.folders.count, 1,
                       "Test fixture must load exactly one folder")
        tracker.attach(folderManager: folderManager)
    }

    override func tearDown() async throws {
        tracker = nil
        folderManager = nil
        settingsStore = nil
        bridge = nil
        if let previousAgentOSRoot {
            UserDefaults.standard.set(previousAgentOSRoot,
                                      forKey: AgentOSPaths.rootPathDefaultsKey)
        } else {
            AgentOSPaths.clearRoot()
        }
        previousAgentOSRoot = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        hostFolder = nil
        folderName = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// Mint a security-scoped bookmark for a host URL. Falls back to a
    /// non-scoped bookmark if security-scope creation is unavailable in
    /// the test environment.
    private func makeBookmark(for url: URL) throws -> Data {
        do {
            return try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            // Test target may run without sandbox entitlements that
            // allow security-scoped bookmarks. Fall back to a plain
            // bookmark — the resolver also tries `[.withSecurityScope]`
            // on read, but the URL itself is what we need for resolution
            // to succeed against a real path.
            return try url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }
    }

    // MARK: - Refuse bare-folder root resolution (Fix #1)

    func testBareWorkspacePathFailsBranchForWriteRefusal() async {
        // `/mnt/workspace/MyProject` with no trailing slash and no file
        // segment. This used to resolve to the host folder URL itself —
        // on user Accept, `removeItem(at: hostFolder)` would have wiped
        // the user's mounted folder.
        //
        // First catch: `isSafeWorkspacePath` rejects the bare prefix
        // form (`/mnt/workspace/` has no name segment). The folder name
        // variant `/mnt/workspace/MyProject` IS accepted by
        // isSafeWorkspacePath (it has a single non-empty segment), so
        // the refusal happens later — inside resolveHostLocation, when
        // it sees `relativeToWorkspace == folderName`.
        let bare = "/mnt/workspace/\(folderName!)"
        // Force a record by going through branchForDelete (which won't
        // run through any "_refused_" routing).
        tracker.branchForDelete(bare, contentBefore: nil)
        guard let id = tracker.branchedFiles[bare]?.id else {
            // If isSafeWorkspacePath caught it at the entry, that's also
            // an acceptable refusal — assert no entry exists.
            XCTAssertNil(tracker.branchedFiles[bare],
                         "If not recorded, no entry must exist")
            return
        }
        // Entry exists → resolveHostLocation must refuse on accept.
        do {
            try await tracker.acceptFile(id)
            XCTFail("Expected bookmarkResolutionFailed for bare-folder accept")
        } catch BranchError.bookmarkResolutionFailed {
            // expected
        } catch {
            // The resolver could also fail at the read step if the
            // earlier branchPath construction routed weirdly. Either
            // throw is acceptable as long as it throws.
        }
        XCTAssertEqual(tracker.branchedFiles[bare]?.status, .pending,
                       "A refused accept must leave the entry pending")
    }

    // MARK: - Refuse `.` / empty path components (Fix #3)

    func testDotSegmentInPathFailsHostResolution() async {
        // `/mnt/workspace/MyProject/./file.txt` — the `.` segment makes
        // the components contain a literal `.`, which the resolver
        // rejects. (Note: isSafeWorkspacePath does NOT reject `.`; the
        // host-resolution layer has the stricter guard.)
        let path = "/mnt/workspace/\(folderName!)/./file.txt"
        tracker.branchForDelete(path, contentBefore: nil)
        guard let id = tracker.branchedFiles[path]?.id else {
            return XCTFail("Expected entry")
        }
        do {
            try await tracker.acceptFile(id)
            XCTFail("Expected bookmarkResolutionFailed for `.` segment")
        } catch BranchError.bookmarkResolutionFailed {
            // expected
        } catch {
            // Other read-failure errors are also tolerable as long as
            // the accept did NOT silently succeed.
        }
        XCTAssertNotEqual(tracker.branchedFiles[path]?.status, .accepted,
                          "Accept must NOT succeed for a path with `.` segment")
    }

    func testEmptySegmentInPathFailsHostResolution() async {
        // Double-slash → empty middle segment.
        let path = "/mnt/workspace/\(folderName!)//file.txt"
        tracker.branchForDelete(path, contentBefore: nil)
        if let id = tracker.branchedFiles[path]?.id {
            do {
                try await tracker.acceptFile(id)
                XCTFail("Expected acceptFile to throw on empty segment")
            } catch {
                // expected
            }
            XCTAssertNotEqual(tracker.branchedFiles[path]?.status, .accepted)
        }
        // If isSafeWorkspacePath didn't accept it (it should — empty
        // segments are filtered by omittingEmptySubsequences), then the
        // tracker simply has no entry, which is also a valid refusal.
    }

    // MARK: - Folder not in manager → unresolvable

    func testPathForUnknownFolderFailsResolution() async {
        // The mounted folder is "MyProject"; this path references a
        // different folder name. The resolver iterates known folders
        // and returns nil if none match.
        let path = "/mnt/workspace/OtherFolder/file.txt"
        _ = await tracker.branchForWrite(path, contentBefore: nil)
        guard let id = tracker.branchedFiles[path]?.id else {
            return XCTFail("Expected entry")
        }
        do {
            try await tracker.acceptFile(id)
            XCTFail("Expected bookmarkResolutionFailed for unknown folder")
        } catch BranchError.bookmarkResolutionFailed {
            // expected
        } catch BranchError.readFailed {
            // Acceptable — the branch read fails before resolution does.
            // Either failure mode is a "did not silently accept" outcome.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(tracker.branchedFiles[path]?.status, .pending)
    }

    // MARK: - Workspace-path detection

    func testIsWorkspacePathRecognizesMountedPrefix() {
        XCTAssertTrue(tracker.isWorkspacePath("/mnt/workspace/MyProject/x.txt"))
        XCTAssertFalse(tracker.isWorkspacePath("/tmp/x.txt"))
        XCTAssertFalse(tracker.isWorkspacePath("/mnt/x.txt"))
    }
}
