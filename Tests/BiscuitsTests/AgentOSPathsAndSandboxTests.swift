import XCTest
@testable import Biscuits

/// Tests for `AgentOSPaths` and `AgentOSSandbox` — the support layers
/// that the filesystem + shell rely on.
///
/// Focus areas:
///   - `AgentOSPaths.legacyRoot`: the recent fix replaced a force-unwrap
///     of `urls(for:in:).first` with a fall-back to the home-directory
///     layout. Crash-class guard: legacy path probe must not trap.
///   - `AgentOSSandbox.ensureProfileWritten`: uses `Data(.utf8)` instead
///     of the optional `String.data(using:)` — the SBPL profile is
///     pure ASCII so encoding never fails, but the fix is about
///     removing a Swift Optional force-unwrap surface.
///   - `AgentOSSandbox.sbplQuote`: escaping for SBPL string literals
///     so an adversarial workspace path can't break out of the
///     `(subpath "<PATH>")` quoted form.
final class AgentOSPathsAndSandboxTests: XCTestCase {

    // MARK: - AgentOSPaths.legacyRoot

    func testLegacyRootDoesNotCrashAndReturnsBiscuitsPath() {
        // The fix turned `urls(...).first!` into a nil-coalesced
        // fall-back. Calling it must never trap regardless of
        // sandboxed runner state.
        let legacy = AgentOSPaths.legacyRoot
        XCTAssertTrue(legacy.path.contains("Biscuits"),
            "legacyRoot must point at a Biscuits-owned path; got: \(legacy.path)")
        XCTAssertTrue(legacy.path.hasSuffix("/AgentOS"),
            "legacyRoot must end at AgentOS; got: \(legacy.path)")
    }

    func testLegacyRootIsStableAcrossCalls() {
        // Pure function — every call must yield the same URL.
        let a = AgentOSPaths.legacyRoot
        let b = AgentOSPaths.legacyRoot
        XCTAssertEqual(a, b)
    }

    // MARK: - AgentOSSandbox.ensureProfileWritten

    func testEnsureProfileWrittenSucceedsAndWritesFile() throws {
        // The recent fix replaced `desired.data(using:.utf8)!` with
        // `Data(desired.utf8)` — the SBPL profile is pure ASCII so
        // encoding never fails in practice, but the test guards the
        // crash surface.
        let savedRoot = UserDefaults.standard.string(
            forKey: AgentOSPaths.rootPathDefaultsKey
        )
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentos-sb-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        AgentOSPaths.setRoot(tempRoot)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            if let saved = savedRoot {
                UserDefaults.standard.set(saved,
                    forKey: AgentOSPaths.rootPathDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: AgentOSPaths.rootPathDefaultsKey
                )
            }
        }

        XCTAssertNoThrow(try AgentOSSandbox.ensureProfileWritten())

        // Profile file must exist with the expected SBPL header and
        // 0o600 permissions.
        let dest = AgentOSPaths.sandboxProfile
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path),
            "profile file must be written at \(dest.path)")

        let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
        if let perm = attrs[.posixPermissions] as? NSNumber {
            XCTAssertEqual(perm.uint16Value & 0o777, 0o600,
                "profile must be created with 0o600 permissions")
        }

        let content = try String(contentsOf: dest, encoding: .utf8)
        XCTAssertTrue(content.contains("(deny default)"),
            "profile must start from deny default")
        XCTAssertTrue(content.contains("Credentials"),
            "profile must deny the Credentials vault")
    }

    func testEnsureProfileWrittenIsIdempotent() throws {
        // Second call with identical inputs must NOT rewrite the file
        // (the early-return path). The function should still succeed.
        let savedRoot = UserDefaults.standard.string(
            forKey: AgentOSPaths.rootPathDefaultsKey
        )
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentos-sb-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        AgentOSPaths.setRoot(tempRoot)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            if let saved = savedRoot {
                UserDefaults.standard.set(saved,
                    forKey: AgentOSPaths.rootPathDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: AgentOSPaths.rootPathDefaultsKey
                )
            }
        }

        try AgentOSSandbox.ensureProfileWritten()
        let firstWriteAttrs = try FileManager.default.attributesOfItem(
            atPath: AgentOSPaths.sandboxProfile.path
        )
        let firstModified = firstWriteAttrs[.modificationDate] as? Date

        // Second call — should be a no-op short-circuit (file content
        // matches `desired`).
        XCTAssertNoThrow(try AgentOSSandbox.ensureProfileWritten())
        let secondWriteAttrs = try FileManager.default.attributesOfItem(
            atPath: AgentOSPaths.sandboxProfile.path
        )
        let secondModified = secondWriteAttrs[.modificationDate] as? Date
        // The idempotency path short-circuits before writing so mtime
        // should be unchanged.
        XCTAssertEqual(firstModified, secondModified)
    }

    // MARK: - AgentOSSandbox.sbplQuote

    func testSbplQuoteWrapsBareStringInDoubleQuotes() {
        XCTAssertEqual(AgentOSSandbox.sbplQuote("/Users/biscuits/AgentOS"),
                       "\"/Users/biscuits/AgentOS\"")
    }

    func testSbplQuoteEscapesEmbeddedDoubleQuote() {
        // An adversarial workspace path containing a `"` would break
        // out of the `(subpath "<PATH>")` literal. The escape must
        // turn `"` into `\"`.
        let raw = #"My"Workspace"#
        let quoted = AgentOSSandbox.sbplQuote(raw)
        XCTAssertEqual(quoted, "\"My\\\"Workspace\"")
    }

    func testSbplQuoteEscapesEmbeddedBackslash() {
        let raw = #"path\with\backslash"#
        let quoted = AgentOSSandbox.sbplQuote(raw)
        // `\` must double to `\\` so SBPL doesn't interpret the
        // single backslash as the start of an escape sequence.
        XCTAssertEqual(quoted, "\"path\\\\with\\\\backslash\"")
    }

    func testBuildProfileEscapesAdversarialRoot() {
        // The full profile build must include the escaped path verbatim
        // — the literal `\"` and `\\` sequences should appear inside
        // the file-read* / file-write* subpath forms.
        let raw = #"/Users/My"Folder"#
        let profile = AgentOSSandbox.buildProfile(rootPath: raw)
        XCTAssertTrue(profile.contains("(allow file-read*"),
                      "profile must allow reads on the workspace root")
        XCTAssertTrue(profile.contains("(deny default)"))
        XCTAssertTrue(profile.contains("My\\\"Folder"),
                      "embedded quote must be escaped in the rendered profile")
    }
}
