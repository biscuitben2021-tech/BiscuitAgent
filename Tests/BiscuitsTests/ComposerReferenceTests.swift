import XCTest
@testable import Biscuits

final class ComposerReferenceTests: XCTestCase {
    func testActiveQueryMatchesTrailingMentionToken() {
        let text = "Please inspect @WorkspaceHandle"
        let query = ComposerReferenceTrigger.activeQuery(in: text)
        XCTAssertEqual(query?.query, "WorkspaceHandle")
    }

    func testActiveQueryDoesNotMatchEmailAddress() {
        XCTAssertNil(ComposerReferenceTrigger.activeQuery(in: "email me at a@b.com"))
    }

    func testReplaceActiveQueryInsertsReferenceAndTrailingSpace() {
        let text = "Inspect @Work"
        let updated = ComposerReferenceTrigger.replaceActiveQuery(
            in: text,
            with: "@file(\"Sources/Biscuits/Workspace/WorkspaceHandle.swift\")"
        )
        XCTAssertEqual(
            updated,
            "Inspect @file(\"Sources/Biscuits/Workspace/WorkspaceHandle.swift\") "
        )
    }

    func testPreambleOnlyIncludesMentionsStillPresentInText() {
        let kept = ComposerReferenceMention(suggestion: ComposerReferenceFormatting.file(path: "Sources/A.swift"))
        let removed = ComposerReferenceMention(suggestion: ComposerReferenceFormatting.file(path: "Sources/B.swift"))
        let text = "Fix @file(\"Sources/A.swift\")"

        let output = ComposerReferencePromptBuilder.prependReferences(
            to: text,
            mentions: [kept, removed]
        )

        XCTAssertTrue(output.hasPrefix("[Referenced context]\n- File: Sources/A.swift\n\n"))
        XCTAssertFalse(output.contains("Sources/B.swift"))
        XCTAssertTrue(output.hasSuffix(text))
    }
}
