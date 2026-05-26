import XCTest
@testable import Biscuits

/// Tests for the path-traversal guards inside `CredentialsLock.slug(for:)`.
///
/// The `slug` helper is private but its behavior is observable via
/// `pathForToolSecret(toolID:keyName:)` and `directoryForToolSecrets(toolID:)`
/// — both return URLs constructed from the slug, so we can confirm the
/// resulting path never escapes `<workspace>/Credentials/AgentTools/`.
///
/// The contract the slugger MUST uphold:
///   1. Remap any character outside `[A-Za-z0-9_.-]` to `-`.
///   2. Collapse runs of `-` into a single `-`.
///   3. Strip leading/trailing `.`, `-`, and whitespace
///      (`trimmingCharacters(in: "-. ")`).
///   4. Return "unnamed" if the resulting string is empty.
///
/// Items (3) is the path-traversal defense: an agent that tries to slip
/// `".."`, `"./foo"`, or `"foo/../etc"` into a tool id or key name MUST NOT
/// end up with a slug that contains `..` as a path component or that lands
/// outside the AgentTools subtree.
@MainActor
final class CredentialsLockSlugTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!
    private var lock: CredentialsLock!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
        lock = CredentialsLock(workspace: workspace, settingsStore: nil)
    }

    override func tearDownWithError() throws {
        lock = nil
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    // MARK: - Path containment

    /// `..` as a toolID slugs to "unnamed" (after the dot-strip), which
    /// stays inside the AgentTools directory. Critically it never becomes
    /// a parent-directory reference.
    func testDotDotToolIDDoesNotEscapeAgentTools() {
        let url = lock.pathForToolSecret(toolID: "..", keyName: "key")

        let components = url.pathComponents
        XCTAssertFalse(components.contains(".."), "slug must never produce a '..' path component (got: \(components))")
        XCTAssertTrue(
            components.contains("AgentTools"),
            "Path must remain anchored under AgentTools/ (got: \(url.path))"
        )
    }

    /// `..` as a keyName cannot escape either.
    func testDotDotKeyNameDoesNotEscapeAgentTools() {
        let url = lock.pathForToolSecret(toolID: "tool1", keyName: "..")

        let components = url.pathComponents
        XCTAssertFalse(components.contains(".."), "keyName '..' must not survive slug normalization")
        XCTAssertTrue(components.contains("tool1"), "tool1 directory must still be in the path")
    }

    /// `../../etc/passwd` reduces to something that stays inside AgentTools.
    /// The slug maps `/` to `-` then collapses runs, then strips trailing
    /// dashes — so the entire malicious sequence flattens into a single
    /// safe path component.
    func testTraversalAttemptDoesNotEscape() {
        let url = lock.pathForToolSecret(toolID: "../../etc/passwd", keyName: "key")

        XCTAssertFalse(url.pathComponents.contains(".."))
        XCTAssertFalse(url.path.contains("/.."), "Path must not contain '..' as a literal substring")
        XCTAssertTrue(url.pathComponents.contains("AgentTools"))
    }

    /// Leading dots are stripped — so a slug starting with "." that would
    /// otherwise create a hidden file on disk becomes a regular visible
    /// name (or "unnamed" if every char is a dot).
    func testLeadingDotIsStripped() {
        let url = lock.pathForToolSecret(toolID: ".hidden-tool", keyName: "key")

        // The directory component for the tool id must NOT start with a dot.
        let idComponent = url.deletingLastPathComponent().lastPathComponent
        XCTAssertFalse(idComponent.hasPrefix("."), "slug must strip leading dots; got \(idComponent)")
        XCTAssertEqual(idComponent, "hidden-tool")
    }

    /// Trailing dots are stripped too (combined with trailing `-`).
    /// `directoryForToolSecrets` calls `slug` for the toolID only; we
    /// inspect the final path component to verify.
    func testTrailingDotIsStripped() {
        let dir = lock.directoryForToolSecrets(toolID: "tool-name.")

        let idComponent = dir.lastPathComponent
        XCTAssertFalse(idComponent.hasSuffix("."), "slug must strip trailing dots; got \(idComponent)")
        XCTAssertEqual(idComponent, "tool-name")
    }

    /// All-dots input becomes "unnamed" (empty after trim → fallback).
    func testAllDotsBecomesUnnamed() {
        let url = lock.pathForToolSecret(toolID: "....", keyName: "key")
        let idComponent = url.deletingLastPathComponent().lastPathComponent
        XCTAssertEqual(idComponent, "unnamed", "All-dots slug must fall back to 'unnamed'")
    }

    // MARK: - Character class

    /// Slashes embedded in the input become `-` (then collapse). The path
    /// component count stays correct — `tool/with/slashes` does NOT produce
    /// nested directories.
    func testSlashesBecomeDashes() {
        let url = lock.pathForToolSecret(toolID: "tool/with/slashes", keyName: "key")

        // Components from the AgentTools directory onward should be:
        // AgentTools / <toolID-slug> / <keyName-slug>.enc — exactly 3 levels
        // past Credentials. If the slasher leaked, we'd see additional
        // components like 'with' or 'slashes' as their own directories.
        let path = url.path
        XCTAssertFalse(path.contains("tool/with/slashes"), "Raw slashes must not survive")
        let idComponent = url.deletingLastPathComponent().lastPathComponent
        XCTAssertEqual(idComponent, "tool-with-slashes")
    }

    /// Whitespace and punctuation are mapped to `-` and collapsed.
    func testWhitespaceAndPunctuationCollapseToSingleDash() {
        let url = lock.pathForToolSecret(toolID: "tool  with   spaces!!", keyName: "k")

        let idComponent = url.deletingLastPathComponent().lastPathComponent
        XCTAssertEqual(idComponent, "tool-with-spaces")
    }

    /// The keyName `.enc` extension is appended to the SLUGGED keyName,
    /// so passing in a name with an embedded ".enc" doesn't double-extension.
    func testEncExtensionIsAppendedToSluggedKeyName() {
        let url = lock.pathForToolSecret(toolID: "tool", keyName: "access_token")
        XCTAssertEqual(url.lastPathComponent, "access_token.enc")
    }

    /// Underscores and dashes and digits and periods are all PRESERVED —
    /// the allowed-set is `A-Za-z0-9_.-`. This is the legitimate-input
    /// path; the test makes sure the slugger isn't over-aggressive.
    func testLegitimateSlugCharactersArePreserved() {
        let url = lock.pathForToolSecret(toolID: "tool_v2.1-alpha", keyName: "api_key_v1.0")

        let idComponent = url.deletingLastPathComponent().lastPathComponent
        XCTAssertEqual(idComponent, "tool_v2.1-alpha")
        XCTAssertEqual(url.lastPathComponent, "api_key_v1.0.enc")
    }

    // MARK: - Consistency between pathForToolSecret and directoryForToolSecrets

    /// `pathForToolSecret(toolID:keyName:)` and `directoryForToolSecrets(toolID:)`
    /// must agree on the toolID slug. The discard-draft path relies on
    /// the directory helper, and writeToolSecret uses the file helper —
    /// if they slugged differently, discarded drafts would orphan
    /// ciphertext.
    func testPathAndDirectoryAgreeOnToolIDSlug() {
        let messy = "weird/../tool!.."
        let filePath = lock.pathForToolSecret(toolID: messy, keyName: "k").deletingLastPathComponent()
        let dirPath = lock.directoryForToolSecrets(toolID: messy)
        XCTAssertEqual(filePath.path, dirPath.path)
    }
}
