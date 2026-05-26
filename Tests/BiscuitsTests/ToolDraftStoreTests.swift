import XCTest
@testable import Biscuits

/// Tests for `ToolDraftStore`:
///
///   - CRUD + state transitions match the documented lifecycle
///     (`.proposed` → `.awaitingCredentials` → `.ready` → `.installed`).
///   - Atomic write of `<workspace>/.biscuits/tool_drafts.json` lands at
///     file mode 0600 (follows the canonical TOCTOU pattern with
///     `umask(0o077) + setAttributes 0o600`). Drafts can carry the agent's
///     freeform reasoning trace including any text the user pasted into
///     chat, so 0644 even briefly during the temp→rename window would
///     mirror the audit-fix-#91 leak class.
///   - Round-trip across store instantiations preserves the draft list
///     (so a half-finished self-learn flow survives an app relaunch).
///   - `notes` is grapheme-capped at 4096 characters on every persist.
@MainActor
final class ToolDraftStoreTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
    }

    override func tearDownWithError() throws {
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    // MARK: - Helpers

    private func makeManifest(id: String = "test-tool") -> CustomToolManifest {
        CustomToolManifest(
            id: id,
            name: "Test Tool",
            description: "A test tool",
            endpoint: "https://example.com",
            auth: CustomToolAuth(type: .bearer),
            tools: [
                CustomToolAction(
                    name: "get_status",
                    description: "Check status",
                    method: .GET
                )
            ],
            secretSource: .workspaceAgentTools(keyName: "token")
        )
    }

    private func draftStoreURL() -> URL {
        tempDir
            .appendingPathComponent(".biscuits", isDirectory: true)
            .appendingPathComponent("tool_drafts.json")
    }

    private func assertFileMode(_ expected: Int, at url: URL, file: StaticString = #file, line: UInt = #line) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let perms = attrs[.posixPermissions] as? NSNumber else {
            XCTFail("Could not read file mode at \(url.path)", file: file, line: line)
            return
        }
        XCTAssertEqual(
            perms.intValue & 0o777, expected,
            "Expected mode \(String(expected, radix: 8)), got \(String(perms.intValue & 0o777, radix: 8))",
            file: file, line: line
        )
    }

    // MARK: - Atomic write at 0600

    func testCreateLandsTrafficsJSONAt0600() throws {
        let store = try ToolDraftStore(workspace: workspace)
        let draft = ToolDraft(
            id: "tool-a",
            manifest: makeManifest(id: "tool-a"),
            requiredSecrets: [SecretRequirement(name: "token", hint: "from settings")],
            status: .awaitingCredentials,
            notes: "agent reasoning"
        )

        try store.create(draft)

        try assertFileMode(0o600, at: draftStoreURL())
    }

    /// Overwriting an existing draft file must re-narrow to 0600 — the
    /// `setAttributes` belt-and-braces covers the path where a pre-existing
    /// file sat at broader perms before this fix.
    func testUpdateRewritesAt0600() throws {
        let store = try ToolDraftStore(workspace: workspace)
        let draft = ToolDraft(id: "tool-b", manifest: makeManifest(id: "tool-b"))
        try store.create(draft)

        // Manually loosen perms to simulate a legacy 0644 file.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: draftStoreURL().path
        )

        var modified = draft
        modified.notes = "updated note"
        try store.update(modified)

        try assertFileMode(0o600, at: draftStoreURL())
    }

    // MARK: - CRUD + status transitions

    func testCreateRejectsDuplicateID() throws {
        let store = try ToolDraftStore(workspace: workspace)
        let draft = ToolDraft(id: "dup", manifest: makeManifest(id: "dup"))
        try store.create(draft)

        XCTAssertThrowsError(try store.create(draft)) { error in
            guard case ToolDraftStoreError.duplicateID(let id) = error else {
                return XCTFail("Expected .duplicateID, got \(error)")
            }
            XCTAssertEqual(id, "dup")
        }
    }

    func testMarkCredentialCapturedAutoPromotesToReady() throws {
        let store = try ToolDraftStore(workspace: workspace)
        let draft = ToolDraft(
            id: "promo",
            manifest: makeManifest(id: "promo"),
            requiredSecrets: [SecretRequirement(name: "k1", hint: "h1")],
            status: .awaitingCredentials
        )
        try store.create(draft)

        try store.markCredentialCaptured(draftID: "promo", secretName: "k1")

        let updated = store.find("promo")
        XCTAssertEqual(updated?.status, .ready, "All-captured draft should auto-promote to .ready")
        XCTAssertEqual(updated?.requiredSecrets.first?.captured, true)
    }

    func testMarkCredentialCapturedDoesNotPromoteIfOthersRemain() throws {
        let store = try ToolDraftStore(workspace: workspace)
        let draft = ToolDraft(
            id: "partial",
            manifest: makeManifest(id: "partial"),
            requiredSecrets: [
                SecretRequirement(name: "k1", hint: "h1"),
                SecretRequirement(name: "k2", hint: "h2")
            ],
            status: .awaitingCredentials
        )
        try store.create(draft)

        try store.markCredentialCaptured(draftID: "partial", secretName: "k1")

        let updated = store.find("partial")
        XCTAssertEqual(updated?.status, .awaitingCredentials, "Partial capture must NOT promote — k2 still missing")
    }

    func testMarkCredentialCapturedRejectsUnknownDraft() throws {
        let store = try ToolDraftStore(workspace: workspace)
        XCTAssertThrowsError(try store.markCredentialCaptured(draftID: "nope", secretName: "k")) { error in
            guard case ToolDraftStoreError.unknownDraft = error else {
                return XCTFail("Expected .unknownDraft, got \(error)")
            }
        }
    }

    func testMarkCredentialCapturedRejectsUnknownSecret() throws {
        let store = try ToolDraftStore(workspace: workspace)
        let draft = ToolDraft(
            id: "x", manifest: makeManifest(id: "x"),
            requiredSecrets: [SecretRequirement(name: "k1", hint: "h1")]
        )
        try store.create(draft)
        XCTAssertThrowsError(try store.markCredentialCaptured(draftID: "x", secretName: "missing")) { error in
            guard case ToolDraftStoreError.unknownSecret = error else {
                return XCTFail("Expected .unknownSecret, got \(error)")
            }
        }
    }

    func testMarkInstalledIsIdempotent() throws {
        let store = try ToolDraftStore(workspace: workspace)
        let draft = ToolDraft(id: "i", manifest: makeManifest(id: "i"), status: .ready)
        try store.create(draft)
        try store.markInstalled(draftID: "i")
        // Second call must NOT throw — install dispatcher may retry on
        // transient register failure.
        XCTAssertNoThrow(try store.markInstalled(draftID: "i"))
        XCTAssertEqual(store.find("i")?.status, .installed)
    }

    func testUpdateRejectsAlreadyInstalled() throws {
        let store = try ToolDraftStore(workspace: workspace)
        let draft = ToolDraft(id: "inst", manifest: makeManifest(id: "inst"), status: .ready)
        try store.create(draft)
        try store.markInstalled(draftID: "inst")

        XCTAssertThrowsError(try store.update(draft)) { error in
            guard case ToolDraftStoreError.alreadyInstalled = error else {
                return XCTFail("Expected .alreadyInstalled, got \(error)")
            }
        }
    }

    func testDiscardRemovesDraftEntirely() throws {
        let store = try ToolDraftStore(workspace: workspace)
        let draft = ToolDraft(id: "drop", manifest: makeManifest(id: "drop"))
        try store.create(draft)

        try store.discard(draftID: "drop")
        XCTAssertNil(store.find("drop"))
        XCTAssertTrue(store.all().isEmpty)
    }

    // MARK: - Persistence round trip

    /// A draft persisted in one store instance must reload identically in
    /// the next — that's the "agent half-built a tool, user quit the app,
    /// come back later" guarantee.
    func testCreateThenReinstantiatePreservesDrafts() throws {
        let firstStore = try ToolDraftStore(workspace: workspace)
        let draft = ToolDraft(
            id: "persist",
            manifest: makeManifest(id: "persist"),
            requiredSecrets: [SecretRequirement(name: "k", hint: "h")],
            status: .awaitingCredentials,
            notes: "agent reasoning trace"
        )
        try firstStore.create(draft)

        // Re-instantiate against the same workspace — loadFromDisk should
        // restore the draft list verbatim.
        let secondStore = try ToolDraftStore(workspace: workspace)
        let loaded = secondStore.find("persist")
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.manifest.id, "persist")
        XCTAssertEqual(loaded?.notes, "agent reasoning trace")
        XCTAssertEqual(loaded?.requiredSecrets.first?.name, "k")
    }

    // MARK: - Notes cap

    func testNotesAreCappedAt4096Characters() throws {
        let store = try ToolDraftStore(workspace: workspace)
        let bigNote = String(repeating: "a", count: 5000)
        let draft = ToolDraft(
            id: "cap",
            manifest: makeManifest(id: "cap"),
            notes: bigNote
        )
        try store.create(draft)

        let loaded = store.find("cap")
        XCTAssertEqual(loaded?.notes.count, 4096, "notes must be capped at 4096 chars on persist")
    }
}
