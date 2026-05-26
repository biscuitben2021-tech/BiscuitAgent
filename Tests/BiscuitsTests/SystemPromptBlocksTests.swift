import XCTest
@testable import Biscuits

@MainActor
final class SystemPromptBlocksTests: XCTestCase {

    func testStaticAndDynamicPartsFilterEmptyBlocksAndPreserveOrder() {
        let blocks = SystemPromptBlocks(
            baseInstructions: "Base",
            stickyPreamble: "Sticky",
            persona: nil,
            toolCatalog: "   ",
            soul: "Soul",
            memories: nil,
            projectContext: "Project",
            retrievedMemories: "Retrieved",
            dynamicContext: "Dynamic",
            planReminder: "Plan"
        )

        XCTAssertEqual(blocks.staticParts, ["Base", "Sticky", "Soul"])
        XCTAssertEqual(blocks.dynamicParts, ["Project", "Retrieved", "Dynamic", "Plan"])
        XCTAssertEqual(blocks.flatString, "Base\n\nSticky\n\nSoul\n\nProject\n\nRetrieved\n\nDynamic\n\nPlan")
    }

    func testAnthropicSystemContentCachesOnlyLastStaticBlock() {
        let blocks = SystemPromptBlocks(
            baseInstructions: "Base",
            stickyPreamble: "Sticky",
            persona: "Persona",
            toolCatalog: nil,
            soul: nil,
            memories: nil,
            projectContext: nil,
            retrievedMemories: "Retrieved",
            dynamicContext: nil,
            planReminder: nil
        )

        let content = blocks.anthropicSystemContent
        XCTAssertEqual(content.count, 4)
        XCTAssertNil(content[0]["cache_control"])
        XCTAssertNil(content[1]["cache_control"])
        XCTAssertEqual(content[2]["text"] as? String, "Persona")
        XCTAssertNotNil(content[2]["cache_control"])
        XCTAssertEqual(content[3]["text"] as? String, "Retrieved")
        XCTAssertNil(content[3]["cache_control"])
    }

    func testSystemPromptBuilderIncludesProjectContext() {
        let prompt = SystemPromptBuilder.buildSystemPrompt(
            BiscuitsSettings(),
            userMessage: "work in this project",
            projectContext: "[Project context]\nBrain and handoff"
        )

        XCTAssertTrue(prompt.contains("[Project context]"))
        XCTAssertTrue(prompt.contains("Brain and handoff"))
    }
}
