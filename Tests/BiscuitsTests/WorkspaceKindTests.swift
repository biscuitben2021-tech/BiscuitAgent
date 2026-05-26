import XCTest
@testable import Biscuits

/// Tests for `WorkspaceKind` — the bucket enum the workspace organizer uses to
/// route every agent-authored file by extension. The single load-bearing
/// behaviour is `categorize(path:)` falling back to `.document` for unknown
/// extensions; everything else is metadata.
final class WorkspaceKindTests: XCTestCase {

    func testCategorizeRoutesCodeExtensions() {
        for ext in ["swift", "py", "ts", "tsx", "go", "rs"] {
            XCTAssertEqual(
                WorkspaceKind.categorize(path: "main.\(ext)"),
                .code,
                "extension \(ext) should map to .code"
            )
        }
    }

    func testCategorizeRoutesImageExtensions() {
        for ext in ["png", "jpg", "jpeg", "gif", "webp", "svg", "heic"] {
            XCTAssertEqual(
                WorkspaceKind.categorize(path: "screen.\(ext)"),
                .image,
                "extension \(ext) should map to .image"
            )
        }
    }

    func testCategorizeRoutesDocumentExtensions() {
        for ext in ["md", "markdown", "txt", "rtf", "pdf", "csv"] {
            XCTAssertEqual(
                WorkspaceKind.categorize(path: "report.\(ext)"),
                .document,
                "extension \(ext) should map to .document"
            )
        }
    }

    func testCategorizeFallsBackToDocumentForUnknown() {
        XCTAssertEqual(WorkspaceKind.categorize(path: "data.xyz"), .document)
        XCTAssertEqual(WorkspaceKind.categorize(path: "NOTES"), .document,
                       "Extension-less files default to document")
    }

    func testCategorizeIsCaseInsensitiveOnExtension() {
        // The implementation lowercases the extension via NSString.
        XCTAssertEqual(WorkspaceKind.categorize(path: "report.MD"), .document)
        XCTAssertEqual(WorkspaceKind.categorize(path: "main.SWIFT"), .code)
    }

    // MARK: - Metadata surface

    func testFolderNameMatchesDisplayName() {
        // Both surfaces are user-facing strings; they should agree per case
        // so the Files app listing and the agent-string match.
        for kind in WorkspaceKind.allCases {
            XCTAssertEqual(kind.folderName, kind.displayName,
                           "displayName must equal folderName for \(kind)")
        }
    }

    func testSystemImageIsNonEmpty() {
        for kind in WorkspaceKind.allCases {
            XCTAssertFalse(kind.systemImage.isEmpty,
                           "Every kind needs a SF Symbol — \(kind) is missing one")
        }
    }

    func testCaseAllValuesUniqueIdentifiers() {
        let ids = WorkspaceKind.allCases.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count,
                       "WorkspaceKind raw identifiers must be unique")
    }
}
