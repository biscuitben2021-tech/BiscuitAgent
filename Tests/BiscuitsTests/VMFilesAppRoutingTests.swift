import XCTest
@testable import Biscuits

/// Tests for the new-file routing rule documented in
/// `VMFilesApp.resolveWritePath` and mirrored by
/// `WorkspaceHandle.defaultWritePath`. The underlying rule (April 2026
/// provenance changes, Task 1):
///
///   1. Path refers to an EXISTING file → write in place.
///   2. Path explicitly names a subdirectory → honour it literally.
///   3. Bare filename → route under `<root>/Downloads/` (host URL) /
///      `/root/Workspace/Downloads/` (VM path).
///
/// The full 3-case decision is in `VMFilesApp.resolveWritePath`, which is
/// `private` and `async` and consults `LinuxBridge.fileInfo`. We can
/// cover the pure-logic pieces directly:
///   - `WorkspaceHandle.defaultWritePath(for:)` — Rule 3 (host URL side).
///   - `VMFilesApp.downloadsVMPath(filename:)` — Rule 3 (VM path side).
///   - `WorkspaceHandle.resolveSubpath(_:)` — the containment guard that
///     refuses `..` traversal for any explicit subdirectory path.
@MainActor
final class VMFilesAppRoutingTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var previousAgentOSRoot: String?

    override func setUp() async throws {
        try await super.setUp()
        previousAgentOSRoot = UserDefaults.standard.string(forKey: AgentOSPaths.rootPathDefaultsKey)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
        AgentOSPaths.setRoot(workspace.rootURL)
    }

    override func tearDown() async throws {
        workspace = nil
        if let previousAgentOSRoot {
            UserDefaults.standard.set(previousAgentOSRoot, forKey: AgentOSPaths.rootPathDefaultsKey)
        } else {
            AgentOSPaths.clearRoot()
        }
        previousAgentOSRoot = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - WorkspaceHandle.defaultWritePath

    func testDefaultWritePathLandsUnderDownloads() {
        let url = workspace.defaultWritePath(for: "foo.md")
        // The URL must sit inside `<root>/Downloads/` with the bare
        // filename preserved — that's the agent-drop-zone contract.
        let downloads = workspace.downloadsURL.standardizedFileURL
        XCTAssertTrue(
            url.standardizedFileURL.path.hasPrefix(downloads.path),
            "expected path under \(downloads.path), got \(url.path)"
        )
        XCTAssertEqual(url.lastPathComponent, "foo.md")
    }

    func testDefaultWritePathStripsPathSeparators() {
        // Caller accidentally passes a multi-component path. The
        // sanitiser flattens it so the result still stays under Downloads
        // — defence in depth, since Rule 2 would have caught an explicit
        // path before we ever reached this function.
        let url = workspace.defaultWritePath(for: "evil/../escape.md")
        let downloads = workspace.downloadsURL.standardizedFileURL
        XCTAssertTrue(
            url.standardizedFileURL.path.hasPrefix(downloads.path),
            "sanitiser must keep the result inside Downloads/, got \(url.path)"
        )
        XCTAssertFalse(url.pathComponents.contains(".."))
    }

    // MARK: - VMFilesApp.downloadsVMPath (Rule 3, VM path side)

    func testDownloadsVMPathForBareFilename() {
        // Rule 3: bare filename routes under the user-visible /Downloads/
        // (top-level inside the workspace root). The earlier
        // /root/Workspace/Downloads/ form was rewritten by AgentOSPaths
        // to <root>/home/Workspace/Downloads/, four levels deep where the
        // user couldn't find it in Finder.
        let vmPath = VMFilesApp.downloadsVMPath(filename: "report.pdf")
        XCTAssertEqual(vmPath, "/Downloads/report.pdf")
    }

    func testDownloadsVMPathSanitizesTraversal() {
        // Sanitisation flattens / and strips `..` so a caller that
        // accidentally hits Rule 3 with a multi-component path can't
        // reach outside Downloads via the VM path.
        let vmPath = VMFilesApp.downloadsVMPath(filename: "../../etc/passwd")
        XCTAssertTrue(vmPath.hasPrefix("/Downloads/"),
                      "VM path must stay in Downloads/, got: \(vmPath)")
        XCTAssertFalse(vmPath.contains(".."),
                       ".. must be stripped, got: \(vmPath)")
    }

    // MARK: - Explicit subdirectory honoured (Rule 2)
    //
    // The `VMFilesApp.resolveWritePath` private method honours any path
    // containing `/` literally. The closest pure-logic surface is
    // `WorkspaceHandle.resolveSubpath`, which is what the host-side
    // resolver uses when the agent says `/Files/foo.md`.

    func testResolveSubpathHonoursExplicitFilesSubdir() throws {
        let resolved = try workspace.resolveSubpath("/Files/report.pdf")
        let filesDir = workspace.filesURL.standardizedFileURL
        XCTAssertTrue(
            resolved.standardizedFileURL.path.hasPrefix(filesDir.path),
            "explicit /Files/... must resolve inside Files/, got \(resolved.path)"
        )
        XCTAssertEqual(resolved.lastPathComponent, "report.pdf")
    }

    func testAgentOSFilesVirtualPathMapsToWorkspaceFiles() throws {
        let expected = workspace.filesURL
            .appendingPathComponent("report.pdf", isDirectory: false)
            .standardizedFileURL

        let rooted = try AgentOSPaths.hostURL(forAgentPath: "/Files/report.pdf")
        XCTAssertEqual(rooted.standardizedFileURL.path, expected.path)

        let relative = try AgentOSPaths.hostURL(forAgentPath: "Files/report.pdf")
        XCTAssertEqual(relative.standardizedFileURL.path, expected.path)

        XCTAssertEqual(AgentOSPaths.agentPath(forHostURL: expected), "/Files/report.pdf")
    }

    // MARK: - Path traversal rejection

    func testResolveSubpathRejectsDotDotTraversal() {
        // Any `..` segment in the raw agent path throws. This is the
        // defence the `VMFilesApp.resolveWritePath` path inherits when it
        // routes a traversal-shaped input through the handle.
        XCTAssertThrowsError(
            try workspace.resolveSubpath("../../etc/passwd")
        ) { error in
            guard let fsError = error as? FilesystemError,
                  case .pathTraversal = fsError else {
                return XCTFail("expected .pathTraversal, got \(error)")
            }
        }
    }
}
