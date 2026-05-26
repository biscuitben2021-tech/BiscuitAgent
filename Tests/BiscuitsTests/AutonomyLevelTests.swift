import XCTest
@testable import Biscuits

/// Phase 1 Autonomy Levels tests.
///
/// Covers the policy mapping for AutonomyLevel.assisted and .workspaceAuto
/// across read-only / workspace-mutating / external / credential / restricted /
/// blocked tools, plus the three-layer storage resolution
/// (snapshot > project override > global default).
@MainActor
final class AutonomyLevelTests: XCTestCase {

    // MARK: - Policy mapping

    func testAssistedReadOnlyAutoApproves() {
        let decision = AutonomyResolver.decide(
            toolName: "files_read",
            level: .assisted,
            matrixTier: .auto
        )
        XCTAssertEqual(decision, .autoAllow)
    }

    func testAssistedFilesWriteRequiresApproval() {
        let decision = AutonomyResolver.decide(
            toolName: "files_write",
            level: .assisted,
            matrixTier: .confirm
        )
        if case .requireApproval = decision { /* ok */ } else {
            XCTFail("expected requireApproval for files_write at L1, got \(decision)")
        }
    }

    func testAssistedTerminalRunRequiresApproval() {
        // matrix tier for terminal_run is `.confirm`. But even if some future
        // edit drops it to `.auto`, the autonomy gate should still ratchet it
        // back up. Test BOTH starting tiers.
        for tier in [PermissionLevel.auto, .confirm] {
            let decision = AutonomyResolver.decide(
                toolName: "terminal_run",
                level: .assisted,
                matrixTier: tier
            )
            if case .requireApproval = decision { /* ok */ } else {
                XCTFail("L1 terminal_run with tier \(tier) should require approval, got \(decision)")
            }
        }
    }

    // MARK: - Workspace Auto

    func testWorkspaceAutoFilesWriteAutoApproves() {
        let decision = AutonomyResolver.decide(
            toolName: "files_write",
            level: .workspaceAuto,
            matrixTier: .auto       // freedom-mode collapses to .auto
        )
        XCTAssertEqual(decision, .autoAllow)
    }

    func testWorkspaceAutoTerminalRunAutoApproves() {
        let decision = AutonomyResolver.decide(
            toolName: "terminal_run",
            level: .workspaceAuto,
            matrixTier: .auto
        )
        XCTAssertEqual(decision, .autoAllow)
    }

    func testWorkspaceAutoExternalSendRequiresApproval() {
        // browser_fetch is an external fetch — must require approval.
        let decision = AutonomyResolver.decide(
            toolName: "browser_fetch",
            level: .workspaceAuto,
            matrixTier: .auto
        )
        if case .requireApproval = decision { /* ok */ } else {
            XCTFail("L2 browser_fetch should require approval, got \(decision)")
        }
    }

    func testWorkspaceAutoUnknownToolRequiresApproval() {
        let decision = AutonomyResolver.decide(
            toolName: "totally_made_up_external_tool_v9",
            level: .workspaceAuto,
            matrixTier: .auto
        )
        if case .requireApproval = decision { /* ok */ } else {
            XCTFail("Unknown tools must fail closed at L2, got \(decision)")
        }
    }

    func testWorkspaceAutoGatewaySendRequiresApproval() {
        for tool in ["slack_send", "discord_send", "telegram_send", "whatsapp_send"] {
            let decision = AutonomyResolver.decide(
                toolName: tool,
                level: .workspaceAuto,
                matrixTier: .confirm
            )
            if case .requireApproval = decision { /* ok */ } else {
                XCTFail("\(tool) at L2 should require approval")
            }
        }
    }

    // MARK: - Credentials

    func testCredentialsReadAlwaysRequiresApproval() {
        // Matrix has credentials_read at .restricted; the resolver must
        // surface requireApproval (never autoAllow) at every level.
        for level in [AutonomyLevel.assisted, .workspaceAuto, .agentAuto] {
            let decision = AutonomyResolver.decide(
                toolName: "credentials_read",
                level: level,
                matrixTier: .restricted
            )
            if case .requireApproval = decision { /* ok */ } else {
                XCTFail("credentials_read at \(level) must never auto-approve, got \(decision)")
            }
        }
    }

    func testCredentialsListAtL2RequiresApproval() {
        // credentials_list is auto in the matrix but the brief explicitly says
        // "All credential tools → require approval" at L1+L2.
        let decision = AutonomyResolver.decide(
            toolName: "credentials_list",
            level: .workspaceAuto,
            matrixTier: .auto
        )
        if case .requireApproval = decision { /* ok */ } else {
            XCTFail("credentials_list at L2 should require approval, got \(decision)")
        }
    }

    // MARK: - Restricted / Blocked never auto-approve

    func testRestrictedNeverAutoApprovedAtL2() {
        // place_order is .restricted in the matrix.
        let decision = AutonomyResolver.decide(
            toolName: "place_order",
            level: .workspaceAuto,
            matrixTier: .restricted
        )
        if case .requireApproval = decision { /* ok */ } else {
            XCTFail(".restricted must always require approval, got \(decision)")
        }
    }

    func testBlockedAlwaysBlocks() {
        for level in [AutonomyLevel.assisted, .workspaceAuto, .agentAuto] {
            let decision = AutonomyResolver.decide(
                toolName: "share_credentials",
                level: level,
                matrixTier: .blocked
            )
            if case .block = decision { /* ok */ } else {
                XCTFail(".blocked must always block at \(level), got \(decision)")
            }
        }
    }

    // MARK: - Resolution: snapshot > project > global

    func testSnapshotWinsOverProjectAndGlobal() {
        var settings = BiscuitsSettings()
        settings.autonomyLevel = .assisted
        var conv = Conversation()
        conv.recordedAutonomyLevel = .workspaceAuto
        let project = Project(name: "P", autonomyOverride: .agentAuto)
        let resolved = AutonomyResolver.resolve(
            conversation: conv, project: project, settings: settings
        )
        XCTAssertEqual(resolved, .workspaceAuto)
    }

    func testProjectOverrideWinsOverGlobal() {
        var settings = BiscuitsSettings()
        settings.autonomyLevel = .assisted
        let conv = Conversation()  // no snapshot
        let project = Project(name: "P", autonomyOverride: .workspaceAuto)
        let resolved = AutonomyResolver.resolve(
            conversation: conv, project: project, settings: settings
        )
        XCTAssertEqual(resolved, .workspaceAuto)
    }

    func testGlobalDefaultWhenNoOverridesSet() {
        var settings = BiscuitsSettings()
        settings.autonomyLevel = .workspaceAuto
        let conv = Conversation()
        let resolved = AutonomyResolver.resolve(
            conversation: conv, project: nil, settings: settings
        )
        XCTAssertEqual(resolved, .workspaceAuto)
    }

    // MARK: - Picker filter

    func testAgentAutoIsNotUserSelectableInPhase1() {
        XCTAssertFalse(AutonomyLevel.agentAuto.isUserSelectable)
        XCTAssertTrue(AutonomyLevel.assisted.isUserSelectable)
        XCTAssertTrue(AutonomyLevel.workspaceAuto.isUserSelectable)
    }

    // MARK: - Risk classification

    func testRiskOfBlockedTierIsHigh() {
        let facts = AutonomyToolClassifier.facts(for: "share_credentials")
        let risk = AutonomyToolClassifier.risk(
            toolName: "share_credentials",
            baseTier: .blocked,
            facts: facts
        )
        XCTAssertEqual(risk, .high)
    }

    func testRiskOfWorkspaceWriteIsLow() {
        let facts = AutonomyToolClassifier.facts(for: "files_write")
        let risk = AutonomyToolClassifier.risk(
            toolName: "files_write",
            baseTier: .auto,
            facts: facts
        )
        XCTAssertEqual(risk, .low)
    }

    func testRiskOfExternalSideEffectIsMedium() {
        let facts = AutonomyToolClassifier.facts(for: "browser_fetch")
        let risk = AutonomyToolClassifier.risk(
            toolName: "browser_fetch",
            baseTier: .auto,
            facts: facts
        )
        XCTAssertEqual(risk, .medium)
    }

    // MARK: - Brief coverage: every L1 require-approval bucket

    func testAssistedExternalActionsRequireApproval() {
        // The brief explicitly lists these buckets as require-approval at L1:
        // code/file changes, terminal, credentials, external URLs, gateway
        // send, git push, host_*. Cover one representative tool from each.
        let names = [
            "files_write",      // file change
            "code_edit",        // code change
            "terminal_run",     // terminal
            "credentials_read", // credentials (matrix tier .restricted)
            "browser_fetch",    // external URL
            "slack_send",       // gateway send
            "ide_git_push",     // git push
            "host_click",       // host control
            "host_applescript"  // host applescript
        ]
        for name in names {
            // Use the lowest tier the matrix could plausibly emit so we test
            // the autonomy ratchet, not the matrix floor — except for
            // credentials_read whose matrix tier is .restricted.
            let tier: PermissionLevel = (name == "credentials_read") ? .restricted : .auto
            let decision = AutonomyResolver.decide(
                toolName: name, level: .assisted, matrixTier: tier
            )
            if case .requireApproval = decision { /* ok */ } else {
                XCTFail("\(name) at L1 must require approval, got \(decision)")
            }
        }
    }

    func testWorkspaceAutoExternalBucketRequiresApproval() {
        // Brief says L2 must still gate: external/credentials/gateway/git
        // push/host_*/large file ops.
        let names = [
            "credentials_read", "credentials_list",
            "browser_fetch", "browser_navigate", "browser_search",
            "slack_send", "discord_send", "telegram_send", "whatsapp_send",
            "ide_git_push", "ide_git_pull",
            "host_click", "host_type", "host_applescript",
            "email_send", "place_order"
        ]
        for name in names {
            let tier: PermissionLevel = (name == "credentials_read" || name == "place_order")
                ? .restricted : .auto
            let decision = AutonomyResolver.decide(
                toolName: name, level: .workspaceAuto, matrixTier: tier
            )
            if case .requireApproval = decision { /* ok */ } else {
                XCTFail("\(name) at L2 must require approval, got \(decision)")
            }
        }
    }

    // MARK: - agentAuto fallback

    func testAgentAutoFallsBackToWorkspaceAutoSemantics() {
        // Phase 1 ships agentAuto disabled; if a stored conversation/project
        // somehow has it set, the policy must not silently weaken security.
        let workspaceWrite = AutonomyResolver.decide(
            toolName: "files_write", level: .agentAuto, matrixTier: .auto
        )
        XCTAssertEqual(workspaceWrite, .autoAllow)

        let externalSend = AutonomyResolver.decide(
            toolName: "slack_send", level: .agentAuto, matrixTier: .auto
        )
        if case .requireApproval = externalSend { /* ok */ } else {
            XCTFail("agentAuto must mirror workspaceAuto: external send must require approval, got \(externalSend)")
        }

        let credentials = AutonomyResolver.decide(
            toolName: "credentials_list", level: .agentAuto, matrixTier: .auto
        )
        if case .requireApproval = credentials { /* ok */ } else {
            XCTFail("agentAuto must require approval for credentials, got \(credentials)")
        }
    }

    // MARK: - Audit metadata

    func testAuditMetadataDictionaryContainsAllFiveFields() {
        // Every permissionCheck event must carry autonomy_level, matrix_tier,
        // risk, outcome, and reason — that's what the activity panel filters
        // on.
        let decision = AutonomyResolver.decide(
            toolName: "files_write", level: .workspaceAuto, matrixTier: .auto
        )
        let entry = AutonomyResolver.auditEntry(
            toolName: "files_write",
            level: .workspaceAuto,
            matrixTier: .auto,
            decision: decision,
            userApproved: true
        )
        let md = entry.metadataDictionary()
        XCTAssertEqual(md["autonomy_level"], "workspaceAuto")
        XCTAssertEqual(md["matrix_tier"], "auto")
        XCTAssertEqual(md["risk"], "low")
        XCTAssertEqual(md["outcome"], "autoApproved")
        XCTAssertNotNil(md["reason"])
    }

    func testAuditOutcomeDeniedWhenUserApprovedFalse() {
        let decision = AutonomyResolver.decide(
            toolName: "files_write", level: .assisted, matrixTier: .auto
        )
        let entry = AutonomyResolver.auditEntry(
            toolName: "files_write",
            level: .assisted,
            matrixTier: .auto,
            decision: decision,
            userApproved: false
        )
        XCTAssertEqual(entry.metadataDictionary()["outcome"], "denied")
    }

    func testAuditOutcomeBlockedForBlockedTier() {
        let decision = AutonomyResolver.decide(
            toolName: "share_credentials", level: .assisted, matrixTier: .blocked
        )
        let entry = AutonomyResolver.auditEntry(
            toolName: "share_credentials",
            level: .assisted,
            matrixTier: .blocked,
            decision: decision,
            userApproved: nil
        )
        XCTAssertEqual(entry.metadataDictionary()["outcome"], "blocked")
        XCTAssertEqual(entry.metadataDictionary()["risk"], "high")
    }

    // MARK: - Snapshot stickiness

    func testSnapshotIsStickyAcrossResolveCalls() {
        // Once a conversation has a snapshot, mid-flight global changes must
        // NOT change the resolved level. Models the "user changes global
        // setting between turn 1 and turn 2 of the same conversation"
        // scenario.
        var settings = BiscuitsSettings()
        settings.autonomyLevel = .assisted
        var conv = Conversation()
        conv.recordedAutonomyLevel = .workspaceAuto

        let resolved1 = AutonomyResolver.resolve(
            conversation: conv, project: nil, settings: settings
        )
        XCTAssertEqual(resolved1, .workspaceAuto)

        // Simulate global change mid-conversation.
        settings.autonomyLevel = .agentAuto
        let resolved2 = AutonomyResolver.resolve(
            conversation: conv, project: nil, settings: settings
        )
        XCTAssertEqual(resolved2, .workspaceAuto, "snapshot must stay sticky after global change")
    }

    // MARK: - Codable backwards compat

    func testProjectDecodesWithoutAutonomyOverrideField() throws {
        // Older project.json files lack the autonomyOverride key. They must
        // still decode (defaulting to nil) — the custom init(from:) is the
        // load-bearing piece here.
        let json = """
        {
            "id": "11111111-1111-1111-1111-111111111111",
            "name": "Legacy",
            "folderPath": "",
            "summary": "",
            "approvalProfile": {
                "requireApprovalForFileEdits": true,
                "requireApprovalForTerminal": true,
                "alwaysRequireApprovalForExternalSend": true,
                "allowAutoRunReadOnly": true
            },
            "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-01T00:00:00Z"
        }
        """.data(using: .utf8)!
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let project = try dec.decode(Project.self, from: json)
        XCTAssertEqual(project.name, "Legacy")
        XCTAssertNil(project.autonomyOverride)
    }

    func testProjectRoundTripsAutonomyOverride() throws {
        let project = Project(name: "P", autonomyOverride: .workspaceAuto)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(project)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let decoded = try dec.decode(Project.self, from: data)
        XCTAssertEqual(decoded.autonomyOverride, .workspaceAuto)
        XCTAssertEqual(decoded.name, project.name)
        XCTAssertEqual(decoded.id, project.id)
    }

    func testConversationDecodesWithoutRecordedAutonomyLevel() throws {
        // Older conversation JSON lacks recordedAutonomyLevel. Must decode
        // with the field nil so loading legacy chats does not crash.
        let json = """
        {
            "id": "22222222-2222-2222-2222-222222222222",
            "title": "Legacy",
            "messages": [],
            "isPinned": false,
            "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-01T00:00:00Z",
            "privacy": "normal"
        }
        """.data(using: .utf8)!
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let conv = try dec.decode(Conversation.self, from: json)
        XCTAssertNil(conv.recordedAutonomyLevel)
        XCTAssertEqual(conv.title, "Legacy")
    }

    func testConversationRoundTripsRecordedAutonomyLevel() throws {
        var conv = Conversation(title: "Snapshotted")
        conv.recordedAutonomyLevel = .workspaceAuto
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(conv)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let decoded = try dec.decode(Conversation.self, from: data)
        XCTAssertEqual(decoded.recordedAutonomyLevel, .workspaceAuto)
    }

    func testSettingsDefaultIsAssisted() {
        // Phase 1 ships .assisted as the safest default. Verify a fresh
        // settings instance lands on it. (BiscuitsSettings does not have a
        // backwards-compat custom decoder; legacy files that fail to decode
        // fall back to a fresh BiscuitsSettings() at the load() level via
        // try? — that's the existing pattern, so the value of the default
        // is the load-bearing piece.)
        let settings = BiscuitsSettings()
        XCTAssertEqual(settings.autonomyLevel, .assisted)
        XCTAssertEqual(AutonomyLevel.defaultLevel, .assisted)
    }
}
