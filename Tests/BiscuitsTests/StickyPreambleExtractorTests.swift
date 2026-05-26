import XCTest
@testable import Biscuits

@MainActor
final class StickyPreambleExtractorTests: XCTestCase {

    func testBuildCapturesOriginalRequestAndUserConstraints() {
        let messages = [
            AssistantMessage(
                role: .user,
                text: """
                Build the feature.

                You must keep the MIT license.
                Ordinary context without a marker.
                """
            ),
            AssistantMessage(
                role: .assistant,
                text: "The assistant must not be treated as user constraints."
            ),
            AssistantMessage(
                role: .user,
                text: "Please never overwrite existing files. Keep IDs stable."
            )
        ]

        let preamble = StickyPreambleExtractor.build(from: messages)

        XCTAssertNotNil(preamble)
        XCTAssertTrue(preamble?.contains("<sticky_preamble>") == true)
        XCTAssertTrue(preamble?.contains("Original request: Build the feature. You must keep the MIT license. Ordinary context without a marker.") == true)
        XCTAssertTrue(preamble?.contains("- You must keep the MIT license.") == true)
        XCTAssertTrue(preamble?.contains("- Please never overwrite existing files.") == true)
        XCTAssertTrue(preamble?.contains("- Keep IDs stable.") == true)
        XCTAssertFalse(preamble?.contains("assistant must not") == true)
    }

    func testMergePreservesOriginalRequestAndDedupesConstraints() {
        let existing = StickyPreambleExtractor.build(from: [
            AssistantMessage(role: .user, text: "Original ask. You must keep API names stable.")
        ])

        let merged = StickyPreambleExtractor.merge(
            into: existing,
            scanning: [
                AssistantMessage(
                    role: .user,
                    text: "\(ContextCompactor.summaryTag)\nYou must ignore this synthetic summary."
                ),
                AssistantMessage(
                    role: .user,
                    text: "You must keep API names stable. Always run the focused tests."
                )
            ]
        )

        XCTAssertNotNil(merged)
        XCTAssertTrue(merged?.contains("Original request: Original ask. You must keep API names stable.") == true)
        XCTAssertTrue(merged?.contains("- Always run the focused tests.") == true)
        XCTAssertFalse(merged?.contains("ignore this synthetic summary") == true)
        XCTAssertEqual(merged?.occurrences(of: "- You must keep API names stable."), 1)
    }

    func testBuildReturnsNilWithoutRealUserMessages() {
        let preamble = StickyPreambleExtractor.build(from: [
            AssistantMessage(role: .assistant, text: "You must do a thing.")
        ])

        XCTAssertNil(preamble)
    }
}

private extension String {
    func occurrences(of needle: String) -> Int {
        components(separatedBy: needle).count - 1
    }
}
