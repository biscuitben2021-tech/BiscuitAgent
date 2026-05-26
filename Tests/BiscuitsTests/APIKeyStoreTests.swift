import XCTest
@testable import Biscuits

/// Tests for `APIKeyStore` — the portable api.json that lets a workspace
/// folder carry the user's provider / API key / model from machine to
/// machine. We focus on save/load round-trip and the "don't overwrite live
/// state" semantics; we do NOT touch Keychain, since APIKeyStore is the
/// file-based alternative path.
@MainActor
final class APIKeyStoreTests: XCTestCase {

    private var tempDir: URL!
    private var workspaceRoot: URL!
    private var handle: WorkspaceHandle!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("APIKeyStoreTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        workspaceRoot = tempDir.appendingPathComponent("workspace", isDirectory: true)

        let fm = FileManager.default
        try fm.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try fm.createDirectory(
            at: workspaceRoot.appendingPathComponent(".biscuits", isDirectory: true),
            withIntermediateDirectories: true
        )

        handle = WorkspaceHandle._fromProvisionedRoot(workspaceRoot)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        workspaceRoot = nil
        handle = nil
    }

    // MARK: - exists / load

    func testExistsFalseForFreshWorkspace() {
        XCTAssertFalse(APIKeyStore.exists(workspace: handle))
    }

    func testLoadReturnsNilForMissingFile() {
        XCTAssertNil(APIKeyStore.load(workspace: handle))
    }

    func testLoadReturnsNilForCorruptJSON() throws {
        try Data("{not-json".utf8).write(to: handle.apiConfigURL)
        // Decode failure is intentional silent-nil — see the file header
        // comment ("silent fall-through is correct here because a missing
        // config is the 'fresh workspace' signal").
        XCTAssertNil(APIKeyStore.load(workspace: handle))
    }

    // MARK: - save

    func testSaveWritesJSONWhenProviderIsConfigured() {
        var settings = BiscuitsSettings()
        settings.modelProvider = .anthropic
        settings.apiKey = "sk-test-12345"
        settings.modelName = "claude-3-5-sonnet"
        settings.apiBaseURL = "https://api.anthropic.com"

        let saved = APIKeyStore.save(workspace: handle, settings: settings)
        XCTAssertTrue(saved)
        XCTAssertTrue(APIKeyStore.exists(workspace: handle))

        let loaded = APIKeyStore.load(workspace: handle)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.provider, ModelProvider.anthropic.rawValue)
        XCTAssertEqual(loaded?.apiKey, "sk-test-12345")
        XCTAssertEqual(loaded?.model, "claude-3-5-sonnet")
        XCTAssertEqual(loaded?.apiBaseURL, "https://api.anthropic.com")
    }

    func testSaveSkipsWhenProviderIsNone() {
        // "Fresh workspace, no setup yet" — don't materialise api.json on
        // disk before the user has actually picked a provider.
        var settings = BiscuitsSettings()
        settings.modelProvider = .none
        settings.apiKey = "should-not-leak"
        let saved = APIKeyStore.save(workspace: handle, settings: settings)
        XCTAssertFalse(saved)
        XCTAssertFalse(APIKeyStore.exists(workspace: handle))
    }

    // MARK: - loadAndApply

    func testLoadAndApplyHydratesEmptyLiveFields() {
        // First save a snapshot.
        var seed = BiscuitsSettings()
        seed.modelProvider = .openAI
        seed.apiKey = "sk-live-abcd"
        seed.modelName = "gpt-4o-mini"
        seed.apiBaseURL = "https://api.openai.com/v1"
        XCTAssertTrue(APIKeyStore.save(workspace: handle, settings: seed))

        // Brand-new settings struct mimics a fresh machine adopting the
        // workspace. apiKey / model / baseURL all start empty.
        var live = BiscuitsSettings()
        XCTAssertEqual(live.apiKey, "")
        XCTAssertEqual(live.modelName, "")

        let changed = APIKeyStore.loadAndApply(workspace: handle, into: &live)
        XCTAssertTrue(changed)
        XCTAssertEqual(live.modelProvider, .openAI)
        XCTAssertEqual(live.apiKey, "sk-live-abcd")
        XCTAssertEqual(live.modelName, "gpt-4o-mini")
        XCTAssertEqual(live.apiBaseURL, "https://api.openai.com/v1")
    }

    func testLoadAndApplyDoesNotOverwriteLiveKeyByDefault() {
        // Per APIKeyStore semantics: "only writes empty live fields by
        // default — never silently overwrites an API key the user just
        // typed in this session."
        var seed = BiscuitsSettings()
        seed.modelProvider = .openAI
        seed.apiKey = "sk-disk-old"
        seed.modelName = "gpt-4o-mini"
        XCTAssertTrue(APIKeyStore.save(workspace: handle, settings: seed))

        var live = BiscuitsSettings()
        live.apiKey = "sk-just-typed"
        // Leave modelName empty so we can verify it hydrates separately.
        _ = APIKeyStore.loadAndApply(workspace: handle, into: &live)

        XCTAssertEqual(live.apiKey, "sk-just-typed",
                       "Live API key must not be overwritten by the on-disk snapshot")
        XCTAssertEqual(live.modelName, "gpt-4o-mini",
                       "Empty live field hydrates from disk")
    }

    func testLoadAndApplyHonoursOverrideExisting() {
        var seed = BiscuitsSettings()
        seed.modelProvider = .anthropic
        seed.apiKey = "sk-disk-new"
        XCTAssertTrue(APIKeyStore.save(workspace: handle, settings: seed))

        var live = BiscuitsSettings()
        live.apiKey = "sk-old-live"
        _ = APIKeyStore.loadAndApply(workspace: handle, into: &live, overrideExisting: true)
        XCTAssertEqual(live.apiKey, "sk-disk-new",
                       "overrideExisting: true must replace the live key")
    }
}
