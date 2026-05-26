import XCTest
@testable import Biscuits

/// Tests for `HandoffDividerView.from(toolCall:catalog:currentAgentName:)`
/// (Sources/Biscuits/Views/Chat/HandoffDividerView.swift).
///
/// The static factory translates a `collaboration_handoff` tool call into
/// a rendered divider in the chat transcript. It's the only path that
/// resolves an agent ID into a display name + emoji — every other handoff
/// surface goes through the agent catalog directly. A regression here
/// surfaces blank dividers or "Unknown" tags in chat, which makes it
/// impossible for the user to tell which sub-agent is now driving the
/// conversation.
@MainActor
final class HandoffDividerViewFromTests: XCTestCase {

    // MARK: - Wrong tool name returns nil

    /// The factory MUST refuse to build a divider for any tool call
    /// whose name is not `collaboration_handoff`. A regression that
    /// returns a divider for every tool call would mount a misleading
    /// "Agent Handoff" banner under every action.
    func testNonHandoffToolCallReturnsNil() {
        let call = ToolCall(name: "files_read", arguments: ["path": .string("/foo")])
        let result = HandoffDividerView.from(
            toolCall: call,
            catalog: nil,
            currentAgentName: "Original"
        )
        XCTAssertNil(result, "non-handoff tool name MUST NOT produce a divider")
    }

    // MARK: - Missing arguments fall back gracefully

    /// A `collaboration_handoff` with no arguments still produces a
    /// divider — just with `"Unknown"` for the target and an empty
    /// reason. The view itself hides the reason line when empty.
    func testMissingArgumentsProducesUnknownDivider() {
        let call = ToolCall(name: "collaboration_handoff", arguments: [:])
        let divider = HandoffDividerView.from(
            toolCall: call,
            catalog: nil,
            currentAgentName: "Coder"
        )
        XCTAssertNotNil(divider)
        XCTAssertEqual(divider?.toAgent, "Unknown",
                       "missing to_agent MUST surface 'Unknown' so the user sees a problem")
        XCTAssertEqual(divider?.reason, "",
                       "missing reason MUST produce empty string (view hides empty reason)")
        XCTAssertEqual(divider?.fromAgent, "Coder",
                       "currentAgentName MUST drive the fromAgent field")
    }

    /// When the caller has no current agent name (e.g. first handoff
    /// of a fresh conversation), the divider falls back to a friendly
    /// "Previous Agent" label rather than an empty string.
    func testNilCurrentAgentNameFallsBackToFriendlyLabel() {
        let call = ToolCall(name: "collaboration_handoff",
                            arguments: ["to_agent": .string("design-icon"),
                                        "reason": .string("needs icon")])
        let divider = HandoffDividerView.from(
            toolCall: call,
            catalog: nil,
            currentAgentName: nil
        )
        XCTAssertEqual(divider?.fromAgent, "Previous Agent")
    }

    // MARK: - Catalog resolution

    /// When a catalog is supplied and the to_agent is present in it,
    /// the divider MUST use the catalog's display name + emoji, not
    /// the raw agent ID. This is what makes the chat transcript
    /// readable as "🎨 Icon Designer" instead of "icon-designer".
    func testCatalogResolutionPopulatesNameAndEmoji() async throws {
        // The catalog's agent.id is the markdown file stem
        // (see AgentMarkdownParser.parse: `id: filename`), so we
        // pick a stem and ask the catalog to look it up by that stem.
        let stem = "icondesigner"
        let catalog = try await makeCatalogWithAgent(
            stem: stem,
            name: "Icon Designer",
            emoji: "🎨"
        )
        // Sanity — the catalog MUST have actually loaded the agent;
        // otherwise the test below would silently degrade to "Unknown"
        // and we'd be testing the wrong path.
        XCTAssertNotNil(catalog.agent(byID: stem),
                        "catalog must load the test fixture; got \(catalog.agents.count) agents")

        let call = ToolCall(name: "collaboration_handoff",
                            arguments: ["to_agent": .string(stem),
                                        "reason": .string("Make a Skill icon")])
        let divider = HandoffDividerView.from(
            toolCall: call,
            catalog: catalog,
            currentAgentName: "Coder"
        )
        XCTAssertEqual(divider?.toAgent, "Icon Designer",
                       "name MUST come from catalog when the agent is resolved")
        XCTAssertEqual(divider?.toEmoji, "🎨",
                       "emoji MUST come from catalog when the agent is resolved")
        XCTAssertEqual(divider?.reason, "Make a Skill icon")
    }

    /// When the catalog is supplied but the to_agent ID is NOT in it
    /// (typo, stale catalog, deleted agent), the divider falls back to
    /// the raw ID for the name and a generic 🤖 emoji.
    func testCatalogMissReturnsRawIDAndGenericEmoji() async throws {
        let catalog = try await makeCatalogWithAgent(
            stem: "icondesigner",
            name: "Icon Designer",
            emoji: "🎨"
        )
        let call = ToolCall(name: "collaboration_handoff",
                            arguments: ["to_agent": .string("nonexistent-agent")])
        let divider = HandoffDividerView.from(
            toolCall: call,
            catalog: catalog,
            currentAgentName: nil
        )
        XCTAssertEqual(divider?.toAgent, "nonexistent-agent",
                       "catalog miss MUST fall back to raw ID so the user sees the actual name")
        XCTAssertEqual(divider?.toEmoji, "🤖",
                       "catalog miss MUST surface generic robot emoji as the fallback")
    }

    /// to_agent argument typed as non-string (e.g. number, bool) MUST
    /// be treated as missing — `ToolValue.stringValue` returns nil and
    /// the factory should fall through to its default. A regression
    /// that crashes on non-string here would crash the whole chat
    /// view during a malformed tool call.
    func testNonStringToAgentTreatedAsMissing() {
        let call = ToolCall(name: "collaboration_handoff",
                            arguments: ["to_agent": .number(42)])
        let divider = HandoffDividerView.from(
            toolCall: call,
            catalog: nil,
            currentAgentName: nil
        )
        XCTAssertEqual(divider?.toAgent, "Unknown")
    }

    // MARK: - Helpers

    /// Build a catalog populated with one agent. We exercise the real
    /// `AgentCatalog.loadAll()` path (markdown frontmatter on disk) so
    /// we cover the catalog's own parser at the same time.
    ///
    /// `stem` becomes the resolved `CollaborationAgent.id` because
    /// `AgentMarkdownParser` derives id from the file stem (see
    /// AgentMarkdownParser.parse — `id: filename`).
    private func makeCatalogWithAgent(
        stem: String,
        name: String,
        emoji: String
    ) async throws -> AgentCatalog {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let agentsDir = tmp.appendingPathComponent("Agents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: tmp) }

        // Division must be a subdirectory; AgentMarkdownParser uses the
        // parent directory name as the division. Files at the root of
        // `Agents/` are skipped by `AgentCatalog.loadAll`.
        let divDir = agentsDir.appendingPathComponent("design", isDirectory: true)
        try FileManager.default.createDirectory(at: divDir, withIntermediateDirectories: true)

        let mdURL = divDir.appendingPathComponent("\(stem).md", isDirectory: false)

        let body = """
        ---
        name: \(name)
        emoji: \(emoji)
        vibe: tester
        ---
        ## Identity
        Just here for tests.
        """
        try body.write(to: mdURL, atomically: true, encoding: .utf8)

        let catalog = AgentCatalog(agentsDirectory: agentsDir, sourceDirectory: nil)
        await catalog.loadAll()
        return catalog
    }
}
