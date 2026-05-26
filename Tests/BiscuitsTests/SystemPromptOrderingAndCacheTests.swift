import XCTest
@testable import Biscuits

/// Tests for `SystemPromptBlocks` cache-marker placement and the
/// canonical block ordering. Anthropic's prompt cache only caches up
/// to one breakpoint per section, so:
///   - The LAST static block must carry `cache_control: ephemeral`.
///   - Dynamic blocks (per-turn) MUST NOT carry cache markers, since
///     they change every turn and would poison the cache.
///   - The flat string concatenation preserves the static-then-dynamic
///     order (so OpenAI / utility completions see the same prompt).
@MainActor
final class SystemPromptOrderingAndCacheTests: XCTestCase {

    func testAllStaticPartsPresentInDeclaredOrder() {
        let blocks = SystemPromptBlocks(
            baseInstructions: "Base",
            stickyPreamble: "Sticky",
            persona: "Persona",
            toolCatalog: "Tools",
            soul: "Soul",
            memories: "Memories",
            projectContext: nil,
            retrievedMemories: nil,
            dynamicContext: nil,
            planReminder: nil
        )
        XCTAssertEqual(blocks.staticParts,
                       ["Base", "Sticky", "Persona", "Tools", "Soul", "Memories"])
        XCTAssertTrue(blocks.dynamicParts.isEmpty)
    }

    func testDynamicPartsAppendPlanReminderLast() {
        let blocks = SystemPromptBlocks(
            baseInstructions: "Base",
            stickyPreamble: nil,
            persona: nil,
            toolCatalog: nil,
            soul: nil,
            memories: nil,
            projectContext: "Project",
            retrievedMemories: "Retrieved",
            dynamicContext: "Dynamic",
            planReminder: "Plan"
        )
        XCTAssertEqual(blocks.dynamicParts,
                       ["Project", "Retrieved", "Dynamic", "Plan"],
                       "planReminder is rendered LAST so it sits closest to the upcoming user message")
    }

    func testAnthropicSystemContentMarksOnlyLastStaticBlock() {
        let blocks = SystemPromptBlocks(
            baseInstructions: "Base",
            stickyPreamble: "Sticky",
            persona: "Persona",
            toolCatalog: "Tools",
            soul: "Soul",
            memories: "Memories",
            projectContext: "Project",
            retrievedMemories: "Retrieved",
            dynamicContext: nil,
            planReminder: nil
        )
        let content = blocks.anthropicSystemContent
        // 6 static + 2 dynamic = 8 blocks total.
        XCTAssertEqual(content.count, 8)
        // First 5 static blocks have NO cache marker.
        for i in 0..<5 {
            XCTAssertNil(content[i]["cache_control"],
                "static block #\(i) must not carry a cache marker")
        }
        // The LAST static block (index 5) MUST carry the cache marker.
        XCTAssertNotNil(content[5]["cache_control"])
        let cc = content[5]["cache_control"] as? [String: Any]
        XCTAssertEqual(cc?["type"] as? String, "ephemeral")
        // Dynamic blocks (indices 6, 7) must NEVER carry the cache marker.
        XCTAssertNil(content[6]["cache_control"])
        XCTAssertNil(content[7]["cache_control"])
    }

    func testFlatStringJoinsAllBlocksWithDoubleNewlineSeparator() {
        let blocks = SystemPromptBlocks(
            baseInstructions: "A",
            stickyPreamble: nil,
            persona: "B",
            toolCatalog: nil,
            soul: "C",
            memories: nil,
            projectContext: "D",
            retrievedMemories: nil,
            dynamicContext: nil,
            planReminder: "E"
        )
        XCTAssertEqual(blocks.flatString, "A\n\nB\n\nC\n\nD\n\nE")
    }

    func testEmptyAndWhitespaceBlocksAreFiltered() {
        let blocks = SystemPromptBlocks(
            baseInstructions: "Base",
            stickyPreamble: "",
            persona: "   ",
            toolCatalog: "\n\n",
            soul: "Soul",
            memories: nil,
            projectContext: nil,
            retrievedMemories: "Retrieved",
            dynamicContext: "  ",
            planReminder: nil
        )
        XCTAssertEqual(blocks.staticParts, ["Base", "Soul"],
            "empty/whitespace static blocks must be elided so they don't bloat the cache prefix")
        XCTAssertEqual(blocks.dynamicParts, ["Retrieved"])
    }

    /// Edge case: zero blocks at all. The Anthropic content array must
    /// be empty (not contain a single cache_control with no preceding
    /// text). Defends against a future regression where the
    /// `i == staticParts.count - 1` predicate misfires on an empty
    /// collection.
    func testAnthropicSystemContentEmptyWhenNoBlocks() {
        let blocks = SystemPromptBlocks(
            baseInstructions: "",
            stickyPreamble: nil,
            persona: nil,
            toolCatalog: nil,
            soul: nil,
            memories: nil,
            projectContext: nil,
            retrievedMemories: nil,
            dynamicContext: nil,
            planReminder: nil
        )
        XCTAssertTrue(blocks.anthropicSystemContent.isEmpty)
        XCTAssertEqual(blocks.flatString, "")
    }
}
