import XCTest
@testable import Biscuits

/// Tests for `WorkspaceProvisioner`. We exercise the policy gates
/// (`validateRootPath`, `isProvisioned`) and the public surface — not the
/// full `provision(at:)` flow, which would write to disk + spin up real
/// subsystems. Where we DO call `provision`, we land it in an isolated tmp
/// dir and clean up in tearDown.
@MainActor
final class WorkspaceProvisionerTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceProvisionerTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    // MARK: - validateRootPath: blocklist

    func testValidateRejectsSystemPathPrefixes() {
        for prefix in WorkspaceProvisioner.systemPathPrefixes {
            // Both exact match and prefixed subdir should reject.
            let exact = URL(fileURLWithPath: prefix, isDirectory: true)
            XCTAssertThrowsError(try WorkspaceProvisioner.validateRootPath(exact)) { error in
                guard case WorkspaceProvisioningError.rootInsideSystemPath = error else {
                    return XCTFail("Expected rootInsideSystemPath for \(prefix), got \(error)")
                }
            }
            let nested = URL(fileURLWithPath: prefix + "/biscuits", isDirectory: true)
            XCTAssertThrowsError(try WorkspaceProvisioner.validateRootPath(nested)) { error in
                guard case WorkspaceProvisioningError.rootInsideSystemPath = error else {
                    return XCTFail("Expected rootInsideSystemPath for \(prefix)/biscuits, got \(error)")
                }
            }
        }
    }

    func testValidateRejectsBareHomeDirectory() {
        let home = FileManager.default.homeDirectoryForCurrentUser
            .standardizedFileURL.resolvingSymlinksInPath()
        XCTAssertThrowsError(try WorkspaceProvisioner.validateRootPath(home)) { error in
            guard case WorkspaceProvisioningError.rootIsHomeDirectory = error else {
                return XCTFail("Expected rootIsHomeDirectory for bare ~, got \(error)")
            }
        }
    }

    func testValidateRejectsEmptyPath() {
        // URL backed by an empty string — `.path` is empty so the empty-path
        // guard fires.
        let empty = URL(fileURLWithPath: "", isDirectory: true)
        XCTAssertThrowsError(try WorkspaceProvisioner.validateRootPath(empty)) { error in
            // Foundation often normalises empty paths to "/", which trips the
            // system-path block instead of rootPathEmpty. Either outcome is
            // a hard refusal — both prevent provisioning.
            switch error {
            case WorkspaceProvisioningError.rootPathEmpty,
                 WorkspaceProvisioningError.rootInsideSystemPath:
                break
            default:
                XCTFail("Expected rootPathEmpty or rootInsideSystemPath, got \(error)")
            }
        }
    }

    func testValidateAcceptsTmpSubfolder() {
        // Our tempDir lives under whatever the test runner picks
        // (`getconf DARWIN_USER_TEMP_DIR`). On macOS that's typically
        // `/var/folders/.../T/` which is NOT in the system-path block — the
        // blocklist hits `/tmp` and `/private/tmp` specifically, not the
        // per-user tmp folder.
        XCTAssertNoThrow(try WorkspaceProvisioner.validateRootPath(tempDir))
    }

    // MARK: - isProvisioned

    func testIsProvisionedFalseOnEmptyFolder() {
        XCTAssertFalse(WorkspaceProvisioner.isProvisioned(tempDir))
    }

    func testIsProvisionedTrueOnceManifestExists() throws {
        // Synthesize the on-disk shape `isProvisioned` checks for.
        let metadata = tempDir.appendingPathComponent(".biscuits", isDirectory: true)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        let manifest = metadata.appendingPathComponent("manifest.json")
        try Data("{}".utf8).write(to: manifest)

        XCTAssertTrue(WorkspaceProvisioner.isProvisioned(tempDir))
    }

    // MARK: - Manifest schema constant

    func testCurrentSchemaVersionIsAtLeastOne() {
        XCTAssertGreaterThanOrEqual(WorkspaceProvisioner.currentSchemaVersion, 1,
                                     "Schema version must be a positive integer")
    }

    // MARK: - Manifest round-trip

    func testManifestEncodesAndDecodesCleanly() throws {
        let manifest = WorkspaceProvisioner.Manifest(
            schemaVersion: WorkspaceProvisioner.currentSchemaVersion,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            appVersion: "test-1.2.3"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(WorkspaceProvisioner.Manifest.self, from: data)
        XCTAssertEqual(decoded.schemaVersion, manifest.schemaVersion)
        XCTAssertEqual(decoded.appVersion, manifest.appVersion)
        XCTAssertEqual(decoded.createdAt.timeIntervalSince1970,
                       manifest.createdAt.timeIntervalSince1970,
                       accuracy: 0.001)
    }

    // MARK: - End-to-end provision (canonical subfolders + .biscuits)

    func testProvisionCreatesCanonicalSubfoldersAndMetadata() throws {
        let root = tempDir.appendingPathComponent("workspace", isDirectory: true)
        let handle = try WorkspaceProvisioner.provision(at: root)

        let fm = FileManager.default
        // Top-level user-visible dirs.
        XCTAssertTrue(fm.fileExists(atPath: handle.downloadsURL.path), "Downloads/")
        XCTAssertTrue(fm.fileExists(atPath: handle.documentsURL.path), "Documents/")
        XCTAssertTrue(fm.fileExists(atPath: handle.projectsURL.path), "Projects/")
        // Hidden metadata + internal subtree.
        XCTAssertTrue(fm.fileExists(atPath: handle.metadataURL.path), ".biscuits/")
        XCTAssertTrue(fm.fileExists(atPath: handle.chatHistoryURL.path), ".biscuits/chat-history/")
        XCTAssertTrue(fm.fileExists(atPath: handle.skillsURL.path), ".biscuits/skills/")
        XCTAssertTrue(fm.fileExists(atPath: handle.filesURL.path), ".biscuits/files/")
        XCTAssertTrue(fm.fileExists(atPath: handle.schedulesURL.path), ".biscuits/schedules/")
        XCTAssertTrue(fm.fileExists(atPath: handle.routinesURL.path), ".biscuits/routines/")
        // Credentials/ lives at the TOP level (capital-C).
        XCTAssertTrue(fm.fileExists(atPath: handle.credentialsURL.path), "Credentials/")
        // Manifest was written.
        let manifestPath = handle.metadataURL.appendingPathComponent("manifest.json").path
        XCTAssertTrue(fm.fileExists(atPath: manifestPath))
        // Detection helper agrees.
        XCTAssertTrue(WorkspaceProvisioner.isProvisioned(root))
    }

    func testProvisionIsIdempotent() throws {
        let root = tempDir.appendingPathComponent("workspace", isDirectory: true)
        let first = try WorkspaceProvisioner.provision(at: root)
        // Drop a marker file into Documents/ — a second provision must NOT
        // wipe the user's data.
        let marker = first.documentsURL.appendingPathComponent("marker.txt", isDirectory: false)
        try Data("hello".utf8).write(to: marker)

        _ = try WorkspaceProvisioner.provision(at: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path),
                       "Re-provisioning must not delete pre-existing user files")
    }
}
