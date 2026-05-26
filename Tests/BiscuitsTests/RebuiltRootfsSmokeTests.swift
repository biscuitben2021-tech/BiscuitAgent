import XCTest
@testable import Biscuits

/// Smoke-test scaffolding for the rebuilt Alpine VM bundle (Phase 4
/// chromium removal + Phase 4b in-app installer + Phase 8 overlay disk).
///
/// These tests do NOT boot the VM — booting requires Apple Silicon hardware
/// + the `com.apple.security.virtualization` entitlement + 30+ seconds of
/// wall clock, none of which belong in a unit test loop. Instead, the tests
/// pin down the test-mode invariants that a wedged rootfs / busted
/// installer / corrupt overlay would silently violate:
///
///   1. `LinuxBrowserTool.providedToolNames` shape — 6 names, all with the
///      `linux_browser_` prefix. Drift in this list is the earliest visible
///      symptom of an in-VM browser tool that the assistant can no longer
///      reach.
///
///   2. `LinuxPackageInstaller` package-name validation — the regex is the
///      load-bearing line of defence against argument injection into `apk
///      add <pkg>`. Loosening it (or accidentally allowing whitespace /
///      shell metacharacters) is the kind of regression that won't show up
///      in normal use but turns into a shell-injection vulnerability the
///      first time the agent passes user-controlled text through it.
///
///   3. `LinuxPackageInstaller` command shape — the source-level guarantee
///      that `install(...)` actually emits `apk update && apk add` (not just
///      `apk add`). The Dockerfile strips `/var/cache/apk/*` to save ~80
///      MB, so a fresh boot has no apk index; calling `apk add` without
///      a preceding `apk update` would 100% fail. We can't dynamically
///      intercept the command string because `LinuxVM` is `final` and
///      exposes no runner override, so we assert the source contains the
///      command pattern verbatim (the alternative — refactoring the
///      installer to inject a runner — is out of scope here).
///
///   4. `LinuxVMOverlayDisk.ensureOverlayDisk(at:)` semantics — creates
///      the disk if missing, idempotent no-op if present. The overlay is
///      the load-bearing fix that keeps `apk add ...` writes from mutating
///      the sealed bundle (Phase 7 polish), and the file must be born 0600
///      because it can hold agent shell history / partial Credentials spill.
///      We test creation, idempotency, and the 0600 mode.
///
///   5. Chromium SSRF hardening flags — every `linux_browser_*` invocation
///      must carry `--host-resolver-rules=...` mapping the cloud-metadata
///      hostnames and 169.254.169.254 to `~NOTFOUND`, plus the
///      `--enable-features=BlockInsecurePrivateNetworkRequests*` feature
///      gate. Dropping either silently re-opens the SSRF-via-redirect
///      vector closed by the BH5 audit (2026-05-21).
///
/// Pattern mirrors `AgentOSBridgeVMRoutingTests.swift` — narrow scope,
/// no real VM, surface-only assertions.
@MainActor
final class RebuiltRootfsSmokeTests: XCTestCase {

    // MARK: - 1. LinuxBrowserTool tool catalog

    func testLinuxBrowserProvidedToolNamesShape() {
        let tool = LinuxBrowserTool()

        XCTAssertEqual(
            tool.providedToolNames.count,
            6,
            "LinuxBrowserTool must expose exactly 6 MCP tools (fetch, screenshot, eval, pdf, text, search)."
        )

        for name in tool.providedToolNames {
            XCTAssertTrue(
                name.hasPrefix("linux_browser_"),
                "Provided tool name '\(name)' is missing the 'linux_browser_' prefix; every in-VM browser tool MUST carry this prefix so PermissionMatrix glob rules and the AssistantToolRouter dispatch surface stay coherent."
            )
        }

        // Pin the exact set so a future refactor that renames one tool
        // surfaces here loudly instead of silently breaking the assistant
        // catalog. Sorted comparison so ordering changes don't fail.
        let expected: Set<String> = [
            "linux_browser_fetch",
            "linux_browser_screenshot",
            "linux_browser_eval",
            "linux_browser_pdf",
            "linux_browser_text",
            "linux_browser_search"
        ]
        XCTAssertEqual(
            Set(tool.providedToolNames),
            expected,
            "Provided-tool set drift detected. Update this test ONLY if the catalog change is intentional."
        )
    }

    func testLinuxBrowserToolDefinitionsMatchProvidedToolNames() {
        let tool = LinuxBrowserTool()
        let defs = tool.toolDefinitions(format: .anthropic)

        // Pull the `name` field out of each definition. The shape mirrors
        // MCPToolHelper output — `name` is at the top level of each dict.
        let definedNames: [String] = defs.compactMap { $0["name"] as? String }

        XCTAssertEqual(
            Set(definedNames),
            Set(tool.providedToolNames),
            "Tool definitions returned by toolDefinitions(format:) must match providedToolNames exactly."
        )
    }

    // MARK: - 2. LinuxPackageInstaller package-name validation

    func testLinuxPackageInstallerAcceptsValidNames() async {
        // Pass a nil VMState so the installer never reaches a real `apk`
        // call — `validateName` runs BEFORE `requireReady`, so a valid
        // name surfaces a `vmNotReady` error (proving the name passed
        // validation), and an invalid name surfaces `invalidPackageName`.
        let installer = LinuxPackageInstaller(vmState: nil)
        let validNames = ["chromium", "jq", "python3", "git", "vim", "node-current"]

        for name in validNames {
            do {
                try await installer.install(name)
                XCTFail("install('\(name)') should never succeed without a VM — expected vmNotReady throw.")
            } catch let error as LinuxPackageInstallerError {
                if case .invalidPackageName = error {
                    XCTFail("Valid name '\(name)' was rejected by the package-name regex.")
                }
                // Any other error (vmNotReady, apkFailed) proves the name
                // passed validation. We don't care which one.
            } catch {
                XCTFail("Unexpected error type for '\(name)': \(error)")
            }
        }
    }

    func testLinuxPackageInstallerRejectsInjectionAttempts() async {
        let installer = LinuxPackageInstaller(vmState: nil)
        let invalidNames = [
            "bash; rm -rf /",
            "pkg && curl evil",
            "pkg | nc attacker",
            "pkg\nrm -rf /",
            "pkg with spaces",
            "PKG-WITH-CAPS",      // regex starts with [a-z0-9]; uppercase rejected
            "../etc/passwd",
            "/absolute/path",
            "",                     // empty
            String(repeating: "a", count: 65)  // exceeds 64-char cap
        ]

        for name in invalidNames {
            do {
                try await installer.install(name)
                XCTFail("install('\(name)') should have been rejected by the package-name regex.")
            } catch let error as LinuxPackageInstallerError {
                switch error {
                case .invalidPackageName:
                    // expected
                    break
                default:
                    XCTFail("Invalid name '\(name)' bypassed the regex and hit \(error). The regex is the load-bearing defence against shell injection into `apk add`.")
                }
            } catch {
                XCTFail("Unexpected error type for '\(name)': \(error)")
            }
        }
    }

    func testLinuxPackageInstallerRegexIsExposedAndCorrect() {
        // The static regex is intentionally exposed (default access) so the
        // UI side can prevalidate before submitting a request. Sanity check
        // that the published pattern matches our expectations — drift here
        // would silently change validation semantics across both call sites.
        XCTAssertEqual(
            LinuxPackageInstaller.packageNameRegex,
            #"^[a-z0-9][a-z0-9._+-]{0,63}$"#,
            "packageNameRegex is the load-bearing defence against `apk add` shell injection. Bumping the cap or widening the char class needs explicit sign-off."
        )

        // Cross-check the regex against the same inputs the install() path
        // uses, so the regex stays equivalent to the gate even if the
        // installer ever changes how it applies it.
        let regex = LinuxPackageInstaller.packageNameRegex
        XCTAssertNotNil("chromium".range(of: regex, options: .regularExpression))
        XCTAssertNotNil("jq".range(of: regex, options: .regularExpression))
        XCTAssertNil("bash; rm -rf /".range(of: regex, options: .regularExpression))
        XCTAssertNil("pkg with spaces".range(of: regex, options: .regularExpression))
        XCTAssertNil(String(repeating: "a", count: 65)
            .range(of: regex, options: .regularExpression))
    }

    // MARK: - 3. LinuxPackageInstaller command shape (source-level assert)

    func testLinuxPackageInstallerEmitsAptUpdateThenAdd() throws {
        // `LinuxVM` is `final` and exposes no runner override hook, so we
        // can't dynamically intercept the apk command string the way
        // `AgentOSBridgeVMRoutingTests` intercepts file commands via
        // `vmCommandRunnerOverride`. Instead, assert against the source
        // text — the Dockerfile strips `/var/cache/apk/*` to save ~80 MB,
        // so the apk index is missing on a fresh boot, and dropping the
        // `apk update` prefix would silently break every first-time
        // install. This assert prevents that regression.
        let source = try Self.readBundledSwiftSource(
            relativeTo: #filePath,
            atRepoPath: "Sources/Biscuits/LinuxVM/LinuxPackageInstaller.swift"
        )

        XCTAssertTrue(
            source.contains("apk update >/dev/null 2>&1 && apk add --no-progress"),
            "LinuxPackageInstaller.install(_:) must prefix `apk update` before `apk add --no-progress` so a freshly-booted VM (with /var/cache/apk stripped by the Dockerfile) can resolve package metadata."
        )
        XCTAssertTrue(
            source.contains("apk del --no-progress"),
            "LinuxPackageInstaller.uninstall(_:) must call `apk del --no-progress` — the `--no-progress` flag keeps escape codes out of captured stdout."
        )
    }

    // MARK: - 4. LinuxVMOverlayDisk creation + idempotency + 0600 mode

    func testOverlayDiskCreatesFileIfMissing() async throws {
        let runtimeDir = try makeTempRuntimeDir()
        defer { try? FileManager.default.removeItem(at: runtimeDir) }

        XCTAssertFalse(
            LinuxVMOverlayDisk.overlayDiskExists(at: runtimeDir),
            "Precondition: overlay disk should not exist yet in a fresh temp dir."
        )

        let url = try await LinuxVMOverlayDisk.ensureOverlayDisk(at: runtimeDir)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: url.path),
            "ensureOverlayDisk must produce a file at the canonical path."
        )
        XCTAssertEqual(
            url.lastPathComponent,
            LinuxVMOverlayDisk.overlayFilename,
            "Overlay disk filename must match the published constant."
        )

        // Logical (sparse) size must be exactly overlayCapacityMiB MiB.
        let bytes = LinuxVMOverlayDisk.overlayDiskSize(at: runtimeDir) ?? -1
        XCTAssertEqual(
            bytes,
            Int64(LinuxVMOverlayDisk.overlayCapacityMiB) * 1_048_576,
            "Overlay disk must be sparse-allocated to overlayCapacityMiB MiB."
        )

        // POSIX permissions must be 0600 — the overlay disk can hold
        // agent shell history / partial Credentials spill, so any wider
        // mode is a leak vector.
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        XCTAssertEqual(
            mode,
            0o600,
            "Overlay disk must be born 0600. Wider modes leak a file that can contain in-VM sensitive material."
        )
    }

    func testOverlayDiskEnsureIsIdempotent() async throws {
        let runtimeDir = try makeTempRuntimeDir()
        defer { try? FileManager.default.removeItem(at: runtimeDir) }

        // First call creates the file.
        let url1 = try await LinuxVMOverlayDisk.ensureOverlayDisk(at: runtimeDir)
        let attrs1 = try FileManager.default.attributesOfItem(atPath: url1.path)
        let inode1 = (attrs1[.systemFileNumber] as? NSNumber)?.uint64Value

        // Second call must return the same URL and NOT rewrite the file
        // (same inode + same size, no-op fast path).
        let url2 = try await LinuxVMOverlayDisk.ensureOverlayDisk(at: runtimeDir)
        XCTAssertEqual(url1.path, url2.path)
        let attrs2 = try FileManager.default.attributesOfItem(atPath: url2.path)
        let inode2 = (attrs2[.systemFileNumber] as? NSNumber)?.uint64Value
        XCTAssertEqual(inode1, inode2, "ensureOverlayDisk must be idempotent — the second call should not replace the existing file.")

        // Re-assert 0600 still holds even on the idempotent fast path
        // (the implementation re-applies the mode in case a previous build
        // wrote it under a more permissive umask).
        let mode2 = (attrs2[.posixPermissions] as? NSNumber)?.intValue ?? -1
        XCTAssertEqual(mode2, 0o600, "Idempotent fast path must re-assert 0600.")
    }

    func testOverlayDiskDeleteAfterEnsure() async throws {
        let runtimeDir = try makeTempRuntimeDir()
        defer { try? FileManager.default.removeItem(at: runtimeDir) }

        _ = try await LinuxVMOverlayDisk.ensureOverlayDisk(at: runtimeDir)
        XCTAssertTrue(LinuxVMOverlayDisk.overlayDiskExists(at: runtimeDir))

        let deleted = try LinuxVMOverlayDisk.deleteOverlayDisk(at: runtimeDir)
        XCTAssertTrue(deleted, "deleteOverlayDisk must report true when an existing file was removed.")
        XCTAssertFalse(LinuxVMOverlayDisk.overlayDiskExists(at: runtimeDir))

        // Second delete on an already-empty dir is success-with-false, not
        // an error — the affordance is idempotent so the UI doesn't have to
        // pre-check before calling.
        let deleted2 = try LinuxVMOverlayDisk.deleteOverlayDisk(at: runtimeDir)
        XCTAssertFalse(deleted2, "deleteOverlayDisk on a missing file must return false, not throw.")
    }

    // MARK: - 5. Chromium SSRF hardening flags

    func testChromiumBaseFlagsCarrySSRFHardening() {
        let flags = LinuxBrowserTool.chromiumBaseFlags

        // --host-resolver-rules must be present and reference the wired
        // resolver-rules constant.
        XCTAssertTrue(
            flags.contains("--host-resolver-rules="),
            "chromium base flags must include --host-resolver-rules= to map cloud-metadata hostnames to ~NOTFOUND."
        )

        // BlockInsecurePrivateNetworkRequests feature gate must be present.
        // The combined string carries all three variants (FromPrivate,
        // FromUnknown) — the base flag itself is the lead.
        XCTAssertTrue(
            flags.contains("--enable-features="),
            "chromium base flags must include --enable-features= for the PNA hardening gate."
        )
        XCTAssertTrue(
            flags.contains("BlockInsecurePrivateNetworkRequests"),
            "Private Network Access blocking must be enabled (BlockInsecurePrivateNetworkRequests). Dropping it re-opens the SSRF-via-redirect vector closed by the BH5 audit (2026-05-21)."
        )
    }

    func testSSRFHardenedHostResolverRulesCoverCloudMetadataAndLocalhost() {
        let rules = LinuxBrowserTool.ssrfHardenedHostResolverRules

        let mustMap: [String] = [
            "metadata.google.internal",
            "metadata.azure.internal",
            "kubernetes.default.svc",
            "host.docker.internal",
            "localhost",
            "169.254.169.254"
        ]
        for host in mustMap {
            XCTAssertTrue(
                rules.contains(host),
                "host-resolver-rules must map \(host) to ~NOTFOUND. Missing entries silently re-open SSRF-via-redirect."
            )
        }
        XCTAssertTrue(
            rules.contains("~NOTFOUND"),
            "host-resolver-rules must use the ~NOTFOUND directive, not a different sentinel."
        )
    }

    func testSSRFHardenedFeatureFlagsListAllThreeVariants() {
        let flags = LinuxBrowserTool.ssrfHardenedFeatureFlags
        XCTAssertTrue(flags.contains("BlockInsecurePrivateNetworkRequests"))
        XCTAssertTrue(flags.contains("BlockInsecurePrivateNetworkRequestsFromPrivate"))
        XCTAssertTrue(flags.contains("BlockInsecurePrivateNetworkRequestsFromUnknown"))
    }

    // MARK: - Helpers

    /// Build a fresh, isolated temp directory for overlay-disk tests. The
    /// production code creates the file under `~/Library/Application Support`
    /// to survive workspace switches, but the function takes a `runtimeDir`
    /// parameter precisely so tests can point it elsewhere.
    private func makeTempRuntimeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "biscuits-overlay-disk-smoke-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true
        )
        return dir
    }

    /// Read a source file from the repo by walking up from the test file's
    /// own location (`#filePath`). Used for source-level assertions where
    /// dynamic interception is impossible (final class, no runner hook).
    ///
    /// The walk works because `#filePath` resolves to
    /// `<repo>/Tests/BiscuitsTests/RebuiltRootfsSmokeTests.swift`, so the
    /// repo root is two levels up.
    private static func readBundledSwiftSource(
        relativeTo testFilePath: String,
        atRepoPath relPath: String
    ) throws -> String {
        let testFileURL = URL(fileURLWithPath: testFilePath)
        // Tests/BiscuitsTests/RebuiltRootfsSmokeTests.swift → repo root
        let repoRoot = testFileURL
            .deletingLastPathComponent()  // BiscuitsTests/
            .deletingLastPathComponent()  // Tests/
            .deletingLastPathComponent()  // <repo>/
        let target = repoRoot.appendingPathComponent(relPath, isDirectory: false)
        return try String(contentsOf: target, encoding: .utf8)
    }
}
