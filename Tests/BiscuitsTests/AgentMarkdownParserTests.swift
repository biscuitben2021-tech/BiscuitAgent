import XCTest
@testable import Biscuits

/// Tests for `AgentMarkdownParser`. The parser turns YAML-frontmatter markdown
/// files into `CollaborationAgent` structs. The frontmatter is hand-rolled
/// (no YAML library), so the tests cover both the happy path and a spread of
/// malformed inputs that exercise each defensive branch.
final class AgentMarkdownParserTests: XCTestCase {

    // MARK: - Valid frontmatter

    func testParsesFullyPopulatedAgent() {
        let content = """
        ---
        name: Frontend Developer
        description: Builds UIs
        color: blue
        emoji: 🎨
        vibe: Pixel-perfect SwiftUI
        ---
        ## Identity & Memory
        You are a frontend specialist.

        ## Core Mission
        Ship UI work fast.

        ## Critical Rules
        Never block on missing assets.

        ## Communication Style
        Concise and visual.
        """

        let agent = AgentMarkdownParser.parse(
            content: content,
            filename: "engineering-frontend",
            division: "engineering"
        )

        XCTAssertNotNil(agent)
        XCTAssertEqual(agent?.id, "engineering-frontend")
        XCTAssertEqual(agent?.name, "Frontend Developer")
        XCTAssertEqual(agent?.description, "Builds UIs")
        XCTAssertEqual(agent?.division, "engineering")
        XCTAssertEqual(agent?.color, "blue")
        XCTAssertEqual(agent?.emoji, "🎨")
        XCTAssertEqual(agent?.vibe, "Pixel-perfect SwiftUI")
        XCTAssertEqual(agent?.sourceFile, "engineering-frontend.md")
        XCTAssertTrue(agent?.identitySection.contains("frontend specialist") == true)
        XCTAssertTrue(agent?.missionSection.contains("Ship UI work fast") == true)
        XCTAssertTrue(agent?.rulesSection.contains("Never block") == true)
        XCTAssertTrue(agent?.communicationStyle.contains("Concise and visual") == true)
    }

    func testStripsDoubleQuotedValues() {
        let content = """
        ---
        name: "Quoted Name"
        vibe: "with quotes"
        ---
        body
        """
        let agent = AgentMarkdownParser.parse(content: content, filename: "x", division: "d")
        XCTAssertEqual(agent?.name, "Quoted Name")
        XCTAssertEqual(agent?.vibe, "with quotes")
    }

    func testStripsSingleQuotedValues() {
        let content = """
        ---
        name: 'Single Quoted'
        vibe: 'foo'
        ---
        body
        """
        let agent = AgentMarkdownParser.parse(content: content, filename: "x", division: "d")
        XCTAssertEqual(agent?.name, "Single Quoted")
        XCTAssertEqual(agent?.vibe, "foo")
    }

    func testDefaultsApplyForMissingOptionalKeys() {
        let content = """
        ---
        name: Minimal
        ---
        no sections
        """
        let agent = AgentMarkdownParser.parse(content: content, filename: "min", division: "d")
        XCTAssertEqual(agent?.name, "Minimal")
        XCTAssertEqual(agent?.description, "")
        XCTAssertEqual(agent?.color, "gray")
        XCTAssertEqual(agent?.emoji, "🤖")
        XCTAssertEqual(agent?.vibe, "")
        XCTAssertEqual(agent?.identitySection, "")
        XCTAssertEqual(agent?.missionSection, "")
        XCTAssertEqual(agent?.rulesSection, "")
        XCTAssertEqual(agent?.communicationStyle, "")
    }

    func testCommentsAndBlankLinesIgnored() {
        let content = """
        ---
        # this is a comment
        name: Has Comment

        # another comment

        vibe: cool
        ---
        body
        """
        let agent = AgentMarkdownParser.parse(content: content, filename: "x", division: "d")
        XCTAssertEqual(agent?.name, "Has Comment")
        XCTAssertEqual(agent?.vibe, "cool")
    }

    func testSectionHeaderEmojiClassifiedCorrectly() {
        // Headers may carry an emoji prefix; the classifier strips emoji before
        // matching keywords. Confirm "## 🎯 Core Mission" still routes to the
        // mission section.
        let content = """
        ---
        name: Emoji Headers
        ---
        ## 🎯 Core Mission
        ship it.

        ## 🚨 Critical Rules
        no crashes.
        """
        let agent = AgentMarkdownParser.parse(content: content, filename: "x", division: "d")
        XCTAssertEqual(agent?.missionSection, "ship it.")
        XCTAssertEqual(agent?.rulesSection, "no crashes.")
    }

    // MARK: - Malformed frontmatter

    func testMissingFrontmatterReturnsNil() {
        let content = "# Just a heading\n\nNo frontmatter at all."
        XCTAssertNil(AgentMarkdownParser.parse(content: content, filename: "x", division: "d"))
    }

    func testUnterminatedFrontmatterReturnsNil() {
        // Opens with `---` but never closes — should fail rather than treating
        // the whole file as frontmatter.
        let content = """
        ---
        name: Unterminated
        vibe: never ends
        body content with no closing fence
        """
        XCTAssertNil(AgentMarkdownParser.parse(content: content, filename: "x", division: "d"))
    }

    func testEmptyNameReturnsNil() {
        let content = """
        ---
        name:
        vibe: anything
        ---
        body
        """
        XCTAssertNil(AgentMarkdownParser.parse(content: content, filename: "x", division: "d"))
    }

    func testMissingNameReturnsNil() {
        let content = """
        ---
        vibe: orphan
        ---
        body
        """
        XCTAssertNil(AgentMarkdownParser.parse(content: content, filename: "x", division: "d"))
    }

    func testEmptyContentReturnsNil() {
        XCTAssertNil(AgentMarkdownParser.parse(content: "", filename: "x", division: "d"))
    }

    func testWhitespaceOnlyContentReturnsNil() {
        XCTAssertNil(AgentMarkdownParser.parse(content: "   \n\n   ", filename: "x", division: "d"))
    }

    func testLineWithoutColonInFrontmatterIsIgnored() {
        // The parser drops malformed lines silently rather than aborting,
        // so the agent still parses based on the remaining valid pairs.
        let content = """
        ---
        name: Valid
        this line has no colon
        vibe: still works
        ---
        body
        """
        let agent = AgentMarkdownParser.parse(content: content, filename: "x", division: "d")
        XCTAssertEqual(agent?.name, "Valid")
        XCTAssertEqual(agent?.vibe, "still works")
    }

    // MARK: - File-loading path

    func testParseFromURLLoadsFromDisk() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("from-disk.md")
        try "---\nname: From Disk\nvibe: loaded\n---\nbody".write(to: fileURL, atomically: true, encoding: .utf8)

        let agent = AgentMarkdownParser.parse(url: fileURL, division: "test-div")
        XCTAssertEqual(agent?.id, "from-disk")
        XCTAssertEqual(agent?.name, "From Disk")
        XCTAssertEqual(agent?.division, "test-div")
        XCTAssertEqual(agent?.sourceFile, "from-disk.md")
    }

    func testParseFromMissingURLReturnsNil() {
        let nonexistent = URL(fileURLWithPath: "/tmp/does-not-exist-\(UUID().uuidString).md")
        XCTAssertNil(AgentMarkdownParser.parse(url: nonexistent, division: "x"))
    }
}
