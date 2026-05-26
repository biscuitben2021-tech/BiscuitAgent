import XCTest
@testable import Biscuits

/// Regression tests for `GitForgeAPITool`.
///
/// Notable bug fix: `labels` array is capped at 100 entries before
/// being joined into the `gh issue create --label` argv element so a
/// runaway labels array (10K+) can't blow up the subprocess argv.
/// GitHub itself caps labels per issue at ~100; anything beyond that
/// is almost certainly noise.
@MainActor
final class GitForgeAPIToolTests: XCTestCase {
    private var tool: GitForgeAPITool!

    override func setUp() async throws {
        try await super.setUp()
        tool = GitForgeAPITool()
    }

    override func tearDown() async throws {
        tool = nil
        try await super.tearDown()
    }

    // MARK: - Repo slug validation

    func testIsValidRepoAcceptsCanonicalSlugs() {
        XCTAssertTrue(GitForgeAPITool.isValidRepo("owner/repo"))
        XCTAssertTrue(GitForgeAPITool.isValidRepo("Owner123/Repo.Name"))
        XCTAssertTrue(GitForgeAPITool.isValidRepo("foo-bar/baz_qux"))
        XCTAssertTrue(GitForgeAPITool.isValidRepo("a.b.c/d-e-f"))
    }

    func testIsValidRepoRejectsMalformedSlugs() {
        XCTAssertFalse(GitForgeAPITool.isValidRepo(""))
        XCTAssertFalse(GitForgeAPITool.isValidRepo("ab"))                  // too short
        XCTAssertFalse(GitForgeAPITool.isValidRepo("noslash"))
        XCTAssertFalse(GitForgeAPITool.isValidRepo("too/many/parts"))
        XCTAssertFalse(GitForgeAPITool.isValidRepo("space here/repo"))
        XCTAssertFalse(GitForgeAPITool.isValidRepo("semi;colon/repo"))
        XCTAssertFalse(GitForgeAPITool.isValidRepo("$(injection)/repo"))
    }

    func testIsValidRepoRejectsOversizedSlugs() {
        let huge = String(repeating: "a", count: 201)
        XCTAssertFalse(GitForgeAPITool.isValidRepo("\(huge)/repo"))
    }

    // MARK: - Label validation

    func testIsValidLabelAcceptsNormalLabels() {
        XCTAssertTrue(GitForgeAPITool.isValidLabel("bug"))
        XCTAssertTrue(GitForgeAPITool.isValidLabel("good first issue"))
        XCTAssertTrue(GitForgeAPITool.isValidLabel("type:feature"))
    }

    func testIsValidLabelRejectsBoundaryAndPunctuation() {
        XCTAssertFalse(GitForgeAPITool.isValidLabel(""))
        XCTAssertFalse(GitForgeAPITool.isValidLabel(String(repeating: "x", count: 65)))
        XCTAssertFalse(GitForgeAPITool.isValidLabel("contains,comma"))
        XCTAssertFalse(GitForgeAPITool.isValidLabel("line\nbreak"))
    }

    // MARK: - Top-level entry guards

    func testExecuteRejectsMissingRepo() async {
        let result = await tool.executeStandard(input(
            "gh_issue_list",
            [:]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
        XCTAssertTrue(result.error?.message.lowercased().contains("repo") == true)
    }

    func testExecuteRejectsInvalidRepoFormat() async {
        let result = await tool.executeStandard(input(
            "gh_issue_list",
            ["repo": .string("not-a-slug")]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    func testExecuteRejectsUnknownToolName() async {
        let result = await tool.executeStandard(input(
            "gh_does_not_exist",
            ["repo": .string("owner/repo")]
        ))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.error?.code, "PERMANENT")
    }

    // MARK: - Tool definitions

    func testToolDefinitionsExpose9Tools() {
        let anth = tool.toolDefinitions(format: .anthropic)
        XCTAssertEqual(anth.count, 9)
        let names = Set(anth.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, Set([
            "gh_issue_list", "gh_issue_get", "gh_issue_create",
            "gh_issue_comment", "gh_issue_close",
            "gh_pr_list", "gh_pr_get", "gh_pr_review", "gh_pr_merge"
        ]))
    }

    func testReadOnlyToolsAreOnlyTheListAndGetVariants() {
        XCTAssertTrue(tool.isReadOnly("gh_issue_list"))
        XCTAssertTrue(tool.isReadOnly("gh_issue_get"))
        XCTAssertTrue(tool.isReadOnly("gh_pr_list"))
        XCTAssertTrue(tool.isReadOnly("gh_pr_get"))

        XCTAssertFalse(tool.isReadOnly("gh_issue_create"))
        XCTAssertFalse(tool.isReadOnly("gh_issue_close"))
        XCTAssertFalse(tool.isReadOnly("gh_pr_merge"))
    }

    func testOpenAIFormatWrapsEachToolInFunctionEnvelope() {
        let oa = tool.toolDefinitions(format: .openAI)
        XCTAssertEqual(oa.count, 9)
        for def in oa {
            XCTAssertEqual(def["type"] as? String, "function")
        }
    }

    // MARK: - Constants

    func testMaxBodyCharsIs64KB() {
        XCTAssertEqual(GitForgeAPITool.maxBodyChars, 65_536)
    }

    func testMaxTitleCharsIs256() {
        XCTAssertEqual(GitForgeAPITool.maxTitleChars, 256)
    }

    // MARK: - Helpers

    private func input(_ name: String, _ params: [String: ToolValue]) -> AgentToolInput {
        AgentToolInput(toolName: name, parameters: params, context: .empty)
    }
}
