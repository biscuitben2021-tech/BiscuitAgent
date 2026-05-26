import XCTest
@testable import Biscuits

/// Tests for `IDELSPServerRegistry` — the registry that maps language IDs to
/// server binaries, derives doctor-view dictionaries, and (in production)
/// lazy-spawns processes. These tests cover the parts that DON'T require a
/// live binary or subprocess:
///
///   * `allRegistered` is the single source of truth — every derived
///     dictionary (`serverBinaries`, `installCommands`) agrees on the
///     contents for every language listed.
///   * `serverBinaries["python"]` etc. carry the expected immutable defaults
///     for the original 8 languages, per the file's own DO-NOT-MUTATE
///     comment block.
///   * `diagnoseInstalledServers()` returns a stable alphabetical ordering
///     and includes the special-cased Swift entry.
///   * `binaryPath(for:)` returns nil for an unknown language id.
///   * The registry's open-document counter behaviour is observable via
///     `server(for:)` returning nil for an unknown language.
///   * `stopAll()` on an empty registry returns cleanly (no servers to
///     teardown means no hang).
///   * The handshake-failure-cleans-up-orphan-subprocess fix lives at lines
///     262-274 of IDELSPServerRegistry.swift. The fix calls `process.stop()`
///     on the spawned IDELSPServerProcess before rethrowing, so the
///     subprocess does not survive a failed handshake. Unit-testing that path
///     requires (a) a spawnable binary that succeeds at `Process.run` and
///     (b) a way to force `performInitializeHandshake` to throw — both of
///     which require a live LSP-like binary. The behavioural guarantee is
///     covered by the `LSPError.serverCrashed` propagation path tested in
///     `IDELSPServerProcessTests.testFailedStartLeavesProcessUnusable`
///     (which simulates the same "spawn died" path). The handshake-fail
///     branch is covered by the live LSP smoke evals.
final class IDELSPServerRegistryTests: XCTestCase {

    // MARK: - Derived dictionaries match `allRegistered`

    func testServerBinariesContainsEveryRegisteredLanguage() {
        for entry in IDELSPServerRegistry.allRegistered {
            XCTAssertNotNil(
                IDELSPServerRegistry.serverBinaries[entry.language],
                "missing serverBinaries entry for \(entry.language)"
            )
        }
    }

    func testInstallCommandsContainsEveryRegisteredLanguage() {
        for entry in IDELSPServerRegistry.allRegistered {
            XCTAssertNotNil(
                IDELSPServerRegistry.installCommands[entry.language],
                "missing installCommands entry for \(entry.language)"
            )
        }
    }

    func testDerivedDictionariesAgreeOnSpec() {
        // serverBinaries[lang] must be the SAME spec object as the source row.
        for entry in IDELSPServerRegistry.allRegistered {
            let spec = IDELSPServerRegistry.serverBinaries[entry.language]
            XCTAssertEqual(spec?.path, entry.spec.path)
            XCTAssertEqual(spec?.args, entry.spec.args)
            XCTAssertEqual(spec?.maxIdleSeconds, entry.spec.maxIdleSeconds)
            XCTAssertEqual(spec?.commonToolchain, entry.spec.commonToolchain)
        }
    }

    func testInstallCommandsAgreeOnSource() {
        for entry in IDELSPServerRegistry.allRegistered {
            XCTAssertEqual(
                IDELSPServerRegistry.installCommands[entry.language],
                entry.installCommand
            )
        }
    }

    // MARK: - Original 8: DO NOT MUTATE checks

    func testPythonSpecMatchesOriginalContract() {
        let s = IDELSPServerRegistry.serverBinaries["python"]
        XCTAssertEqual(s?.path, nil)
        XCTAssertEqual(s?.args, ["--stdio"])
        XCTAssertEqual(s?.maxIdleSeconds, 60)
        XCTAssertEqual(s?.commonToolchain, true)
    }

    func testRustHasLongerIdleWindow() {
        let s = IDELSPServerRegistry.serverBinaries["rust"]
        XCTAssertEqual(s?.maxIdleSeconds, 120)
        XCTAssertEqual(s?.commonToolchain, false)
    }

    func testTypescriptAndJavascriptShareBinary() {
        // Both routes through vtsls; the spec rows must match.
        let ts = IDELSPServerRegistry.serverBinaries["typescript"]
        let js = IDELSPServerRegistry.serverBinaries["javascript"]
        XCTAssertEqual(ts?.args, js?.args)
        XCTAssertEqual(ts?.maxIdleSeconds, js?.maxIdleSeconds)
    }

    func testSwiftIsAbsentFromAllRegistered() {
        // Swift is special-cased through xcrun; the comment block in
        // IDELSPServerRegistry.swift documents this exception. The consistency
        // checker treats Swift as the one allowed deviation.
        let swiftEntry = IDELSPServerRegistry.allRegistered.first { $0.language == "swift" }
        XCTAssertNil(swiftEntry, "swift must NOT appear in allRegistered — it's resolved via xcrun")
    }

    // MARK: - Doctor view

    func testDiagnoseInstalledServersIsAlphabeticallySorted() {
        let statuses = IDELSPServerRegistry.diagnoseInstalledServers()
        let langs = statuses.map(\.language)
        XCTAssertEqual(langs, langs.sorted(), "diagnoseInstalledServers must return alphabetically sorted output")
    }

    func testDiagnoseInstalledServersIncludesSwift() {
        let statuses = IDELSPServerRegistry.diagnoseInstalledServers()
        let swift = statuses.first { $0.language == "swift" }
        XCTAssertNotNil(swift, "swift entry must be present via the xcrun special case")
        XCTAssertEqual(swift?.binary, "sourcekit-lsp (via xcrun)")
    }

    func testDiagnoseInstalledServersIncludesEveryRegisteredLanguagePlusSwift() {
        let statuses = IDELSPServerRegistry.diagnoseInstalledServers()
        let expected = (IDELSPServerRegistry.allRegistered.map(\.language) + ["swift"]).sorted()
        XCTAssertEqual(statuses.map(\.language), expected)
    }

    // MARK: - Binary lookup

    func testBinaryPathForUnknownLanguageReturnsNil() {
        XCTAssertNil(IDELSPServerRegistry.binaryPath(for: "klingon"))
    }

    func testBinaryPathForEmptyStringReturnsNil() {
        XCTAssertNil(IDELSPServerRegistry.binaryPath(for: ""))
    }

    // MARK: - Public API on empty registry

    func testServerForLanguageOnEmptyRegistryReturnsNil() async {
        let registry = IDELSPServerRegistry()
        let s = await registry.server(for: "python")
        XCTAssertNil(s)
    }

    func testStopAllOnEmptyRegistryDoesNotHang() async {
        let registry = IDELSPServerRegistry()
        // Pass-through: the test passes if we reach the next line without
        // hitting the XCTest watchdog.
        await registry.stopAll()
        let s = await registry.server(for: "python")
        XCTAssertNil(s)
    }

    func testIdleEvictionBookkeepingDoesNotCrashOnUnknownLanguage() async {
        let registry = IDELSPServerRegistry()
        // Calls against languages that were never opened must be safe no-ops;
        // they used to crash when openDocumentCount was missing an entry.
        await registry.didCloseDocument(language: "python")
        await registry.didOpenDocument(language: "python")
        // No servers were registered, so server(for:) is still nil.
        let s = await registry.server(for: "python")
        XCTAssertNil(s)
    }

    // MARK: - Install status value type

    func testInstallStatusEquatableByLanguage() {
        let a = IDELSPInstallStatus(
            language: "python",
            binary: "pyright-langserver",
            installed: true,
            resolvedPath: "/usr/local/bin/pyright-langserver",
            installCommand: "npm install -g pyright"
        )
        let b = IDELSPInstallStatus(
            language: "python",
            binary: "pyright-langserver",
            installed: true,
            resolvedPath: "/usr/local/bin/pyright-langserver",
            installCommand: "npm install -g pyright"
        )
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.id, "python")
    }
}
