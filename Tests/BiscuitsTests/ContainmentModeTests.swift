import XCTest
@testable import Biscuits

/// Surface-level tests for the small `ContainmentMode` enum + the
/// `FilesystemError` description strings. These are tiny tests but they
/// pin contract-level metadata that downstream call sites depend on
/// (`switch` exhaustiveness, equality, user-facing strings for the UI).
final class ContainmentModeTests: XCTestCase {

    func testContainmentModeEquatable() {
        XCTAssertEqual(ContainmentMode.workspaceOnly, .workspaceOnly)
        XCTAssertEqual(ContainmentMode.workspaceExcludingCreds, .workspaceExcludingCreds)
        XCTAssertEqual(ContainmentMode.credentialsOnly, .credentialsOnly)
        XCTAssertNotEqual(ContainmentMode.workspaceOnly, .workspaceExcludingCreds)
        XCTAssertNotEqual(ContainmentMode.workspaceExcludingCreds, .credentialsOnly)
    }

    func testFilesystemErrorDescriptionsAreNonEmptyAndCarrySubject() {
        let cases: [FilesystemError] = [
            .pathTraversal("../etc/passwd"),
            .outsideWorkspace("/etc/passwd"),
            .credentialsLocked("Credentials/secret"),
            .outsideCredentials("Documents/note.md"),
            .symlinkRefused("link"),
            .workspaceUnavailable,
            .emptyPath
        ]
        for err in cases {
            guard let desc = err.errorDescription, !desc.isEmpty else {
                XCTFail("FilesystemError.\(err) must produce a non-empty description")
                continue
            }
            // Argument-carrying cases should include their payload in the
            // user-visible string — surface for the UI banner.
            switch err {
            case .pathTraversal(let p),
                 .outsideWorkspace(let p),
                 .credentialsLocked(let p),
                 .outsideCredentials(let p),
                 .symlinkRefused(let p):
                XCTAssertTrue(desc.contains(p),
                              "FilesystemError.\(err) description must surface its payload (\"\(p)\")")
            case .workspaceUnavailable, .emptyPath:
                break
            }
        }
    }

    func testFilesystemErrorEquality() {
        XCTAssertEqual(FilesystemError.pathTraversal("a"), FilesystemError.pathTraversal("a"))
        XCTAssertNotEqual(FilesystemError.pathTraversal("a"), FilesystemError.pathTraversal("b"))
        XCTAssertNotEqual(FilesystemError.pathTraversal("a"), FilesystemError.outsideWorkspace("a"))
    }
}
