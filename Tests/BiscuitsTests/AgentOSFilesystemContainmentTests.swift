import XCTest
@testable import Biscuits

/// Tests for `AgentOSFilesystem.containedURL` — the single choke point
/// every agent-driven I/O method passes through.
///
/// Focus areas:
///   - Case-insensitive Credentials deny (recent fix: APFS case-fold
///     bypass would otherwise leak `/credentials/secrets.enc` →
///     `/Credentials/secrets.enc` via the agent path).
///   - Case-insensitive `.biscuits/api.json` + `.biscuits/master.key`
///     deny (recent fix: same APFS case-fold bypass).
///   - `search(nameOnly:)` re-routes hits through `containedURL` so
///     filenames inside Credentials don't leak to the LLM via name
///     search.
///   - `appendFile` baseAddress guard outside the loop (recent fix:
///     defends against a future loosening of the buf.count==0 guard
///     so the force-unwrap doesn't trap).
///
/// All tests mutate `AgentOSPaths.root` via UserDefaults to point at a
/// fresh temp dir, so they don't touch the user's real AgentOS root.
@MainActor
final class AgentOSFilesystemContainmentTests: XCTestCase {

    private var tempRoot: URL!
    private var fs: AgentOSFilesystem!
    private var savedRootDefault: String?

    override func setUp() async throws {
        try await super.setUp()
        // Snapshot the existing AgentOS root setting so the test never
        // permanently changes the user's configured location.
        savedRootDefault = UserDefaults.standard.string(
            forKey: AgentOSPaths.rootPathDefaultsKey
        )

        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentos-fs-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempRoot, withIntermediateDirectories: true
        )
        AgentOSPaths.setRoot(tempRoot)
        // Pre-create the dirs containedURL expects so the agent paths
        // ("/home/file" etc.) actually exist on disk when listed.
        try FileManager.default.createDirectory(
            at: AgentOSPaths.home, withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: AgentOSPaths.workspace, withIntermediateDirectories: true
        )
        // Vault directory + master key + api.json — these MUST be denied
        // from the agent-facing filesystem layer.
        let credentialsDir = tempRoot.appendingPathComponent(
            "Credentials", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: credentialsDir, withIntermediateDirectories: true
        )
        try Data("encrypted-vault-blob".utf8).write(
            to: credentialsDir.appendingPathComponent("secrets.enc")
        )
        let biscuitsMeta = tempRoot.appendingPathComponent(
            ".biscuits", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: biscuitsMeta, withIntermediateDirectories: true
        )
        try Data("master-aes-key".utf8).write(
            to: biscuitsMeta.appendingPathComponent("master.key")
        )
        try Data("{\"provider\":\"anthropic\"}".utf8).write(
            to: biscuitsMeta.appendingPathComponent("api.json")
        )

        fs = AgentOSFilesystem()
    }

    override func tearDown() async throws {
        fs = nil
        try? FileManager.default.removeItem(at: tempRoot)
        tempRoot = nil
        // Restore the original AgentOSPaths.root so the rest of the
        // test process and the user's installation aren't disturbed.
        if let saved = savedRootDefault {
            UserDefaults.standard.set(saved,
                forKey: AgentOSPaths.rootPathDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(
                forKey: AgentOSPaths.rootPathDefaultsKey
            )
        }
        savedRootDefault = nil
        try await super.tearDown()
    }

    // MARK: - Credentials vault: case-fold deny

    func testReadFileRefusesExactCaseCredentialsPath() async {
        await XCTAssertThrowsErrorAsync(
            try await fs.readFileRaw("/Credentials/secrets.enc")
        ) { error in
            guard let fe = error as? FilesystemError,
                  case .credentialsLocked = fe else {
                return XCTFail("expected .credentialsLocked, got \(error)")
            }
        }
    }

    func testReadFileRefusesLowercaseCredentialsPath() async {
        // The fix: APFS is case-insensitive on disk so `/credentials/...`
        // opens the SAME inode as `/Credentials/...`. The deny must
        // case-fold to close this hole.
        await XCTAssertThrowsErrorAsync(
            try await fs.readFileRaw("/credentials/secrets.enc")
        ) { error in
            guard let fe = error as? FilesystemError,
                  case .credentialsLocked = fe else {
                return XCTFail("expected .credentialsLocked, got \(error)")
            }
        }
    }

    func testReadFileRefusesMixedCaseCredentialsPath() async {
        await XCTAssertThrowsErrorAsync(
            try await fs.readFileRaw("/CrEdEnTiAlS/secrets.enc")
        ) { error in
            guard let fe = error as? FilesystemError,
                  case .credentialsLocked = fe else {
                return XCTFail("expected .credentialsLocked, got \(error)")
            }
        }
    }

    // MARK: - .biscuits sensitive-metadata: case-fold deny

    func testReadFileRefusesLowercaseMasterKeyPath() async {
        await XCTAssertThrowsErrorAsync(
            try await fs.readFileRaw("/.biscuits/master.key")
        ) { error in
            guard let fe = error as? FilesystemError,
                  case .credentialsLocked = fe else {
                return XCTFail("expected .credentialsLocked, got \(error)")
            }
        }
    }

    func testReadFileRefusesUppercaseMasterKeyPath() async {
        await XCTAssertThrowsErrorAsync(
            try await fs.readFileRaw("/.BISCUITS/MASTER.KEY")
        ) { error in
            guard let fe = error as? FilesystemError,
                  case .credentialsLocked = fe else {
                return XCTFail("expected .credentialsLocked, got \(error)")
            }
        }
    }

    func testReadFileRefusesMixedCaseApiJsonPath() async {
        await XCTAssertThrowsErrorAsync(
            try await fs.readFileRaw("/.Biscuits/Api.Json")
        ) { error in
            guard let fe = error as? FilesystemError,
                  case .credentialsLocked = fe else {
                return XCTFail("expected .credentialsLocked, got \(error)")
            }
        }
    }

    // MARK: - Sanity: a legitimate path is NOT denied

    func testReadFileAllowsLegitimateHomePath() async throws {
        let legitURL = AgentOSPaths.home.appendingPathComponent("greeting.txt")
        try Data("hi".utf8).write(to: legitURL)
        let content = try await fs.readFileRaw("/home/greeting.txt")
        XCTAssertEqual(content, "hi",
            "legitimate /home read must succeed; the deny is for Credentials only")
    }

    // MARK: - search nameOnly: containedURL re-route

    func testSearchNameOnlyDoesNotLeakCredentialsFilenames() async throws {
        // Drop a file with a recognisable name inside the vault and a
        // matching file inside /home. The search must return the home
        // hit but NOT the Credentials hit, even with `nameOnly: true`.
        let credentialsDir = tempRoot.appendingPathComponent(
            "Credentials", isDirectory: true
        )
        try Data("x".utf8).write(
            to: credentialsDir.appendingPathComponent("my_api_key.txt")
        )
        try Data("y".utf8).write(
            to: AgentOSPaths.home.appendingPathComponent("my_api_key.txt")
        )

        let results = try await fs.search(
            query: "my_api_key", agentPath: "/", nameOnly: true
        )
        // Must include the /home hit and must NOT include any
        // /Credentials hit. The fix: every name hit re-routes through
        // `containedURL`, which case-folds-denies Credentials.
        XCTAssertTrue(
            results.contains(where: { $0.path.contains("/home/my_api_key.txt") }),
            "expected legitimate /home hit; got: \(results)"
        )
        XCTAssertFalse(
            results.contains(where: {
                $0.path.lowercased().contains("/credentials/")
            }),
            "Credentials filenames must NOT leak via name search: \(results)"
        )
    }

    // MARK: - appendFile: baseAddress guard outside the loop

    func testAppendFileCreatesNewFileWithUTF8Content() async throws {
        // First append creates the file. The fix's baseAddress guard
        // means even an empty append wouldn't trap; here we use real
        // content to make sure the happy-path still works.
        try await fs.appendFile("/home/log.txt", content: "first\n")
        let read1 = try await fs.readFileRaw("/home/log.txt")
        XCTAssertEqual(read1, "first\n")

        // Second append goes through the open(O_APPEND | O_NOFOLLOW)
        // path with the hardened baseAddress capture. Must concatenate
        // correctly.
        try await fs.appendFile("/home/log.txt", content: "second\n")
        let read2 = try await fs.readFileRaw("/home/log.txt")
        XCTAssertEqual(read2, "first\nsecond\n")
    }
}

// MARK: - Async XCTAssertThrowsError helper

/// Async-friendly throws-assertion. XCTest's `XCTAssertThrowsError` is
/// synchronous-only; this wrapper expresses the same intent for `async
/// throws` expressions.
func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ errorHandler: (Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("expected expression to throw", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}
