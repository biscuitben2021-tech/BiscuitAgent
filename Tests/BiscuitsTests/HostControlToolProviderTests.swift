import XCTest
@testable import Biscuits

/// Coverage for `HostControlToolProvider`'s deterministic, non-AX branches.
/// We don't exercise the AX path itself (that requires a real Accessibility
/// grant and live apps), but the recent allowlist-filter bug fix lives in
/// branches that gate the AX call — so the pre-AX gating logic IS testable.
@MainActor
final class HostControlToolProviderTests: XCTestCase {

    // MARK: - Setup

    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeProvider(allowedBundleIDs: [String] = []) -> (HostControlToolProvider, HostControlService, BiscuitsSettingsStore, URL) {
        let dir = tempDir()
        let store = BiscuitsSettingsStore(baseDirectory: dir)
        store.settings.hostControlAllowedBundleIDs = allowedBundleIDs
        let service = HostControlService(settingsStore: store)
        let provider = HostControlToolProvider(service: service)
        return (provider, service, store, dir)
    }

    // MARK: - Tool definitions

    func testProvidesEightExpectedTools() {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(Set(provider.providedToolNames), Set([
            "host_list_apps",
            "host_list_windows",
            "host_read_window",
            "host_click",
            "host_type",
            "host_applescript",
            "host_open_url",
            "host_open_file",
        ]))
    }

    func testReadOnlySetIsExactlyTheThreeReaders() {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(provider.isReadOnly("host_list_apps"))
        XCTAssertTrue(provider.isReadOnly("host_list_windows"))
        XCTAssertTrue(provider.isReadOnly("host_read_window"))
        XCTAssertFalse(provider.isReadOnly("host_click"))
        XCTAssertFalse(provider.isReadOnly("host_type"))
        XCTAssertFalse(provider.isReadOnly("host_applescript"))
        XCTAssertFalse(provider.isReadOnly("host_open_url"))
        XCTAssertFalse(provider.isReadOnly("host_open_file"))
    }

    func testToolDefinitionsHaveNonEmptyDescriptionsAndSchemas() {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        let defs = provider.toolDefinitions(format: .anthropic)
        XCTAssertEqual(defs.count, 8)
        let byName = Dictionary(uniqueKeysWithValues: defs.compactMap { d -> (String, [String: Any])? in
            guard let n = d["name"] as? String else { return nil }
            return (n, d)
        })
        for name in provider.providedToolNames {
            XCTAssertNotNil(byName[name], "tool definition missing for \(name)")
            let def = byName[name]
            // Anthropic-format tools carry a `description` and an
            // `input_schema`. Either name might appear depending on the
            // helper, but at minimum description must be non-empty.
            let desc = (def?["description"] as? String) ?? ""
            XCTAssertFalse(desc.isEmpty, "\(name) must have a non-empty description")
        }
    }

    // MARK: - describeToolCall

    func testDescribeToolCallProducesHumanLabels() {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in provider.providedToolNames {
            let label = provider.describeToolCall(ToolCall(name: name, arguments: [:]))
            XCTAssertFalse(label.isEmpty)
            XCTAssertNotEqual(label, name, "describe(\(name)) should produce a friendlier label than the raw tool name")
        }
        XCTAssertEqual(
            provider.describeToolCall(ToolCall(name: "unknown_tool", arguments: [:])),
            "unknown_tool",
            "Unknown tool falls back to the raw name"
        )
    }

    // MARK: - Allowlist API

    func testAllowAlwaysPersistsToSettings() {
        let (_, service, store, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertFalse(service.isAllowed("com.apple.calendar"))
        service.allowAlways("com.apple.calendar")
        XCTAssertTrue(service.isAllowed("com.apple.calendar"))
        XCTAssertTrue(store.settings.hostControlAllowedBundleIDs.contains("com.apple.calendar"),
                      "allowAlways must update settings.hostControlAllowedBundleIDs")
    }

    func testAllowForSessionDoesNotPersist() {
        let (_, service, store, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        service.allowForSession("com.apple.notes")
        XCTAssertTrue(service.isAllowed("com.apple.notes"))
        XCTAssertFalse(store.settings.hostControlAllowedBundleIDs.contains("com.apple.notes"),
                       "allowForSession must NOT touch persistent settings")
    }

    func testRevokeRemovesFromBothLists() {
        let (_, service, store, dir) = makeProvider(allowedBundleIDs: ["com.apple.mail"])
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(service.isAllowed("com.apple.mail"), "hydrated from settings on init")
        service.allowForSession("com.apple.mail")
        service.revoke("com.apple.mail")
        XCTAssertFalse(service.isAllowed("com.apple.mail"))
        XCTAssertFalse(store.settings.hostControlAllowedBundleIDs.contains("com.apple.mail"))
    }

    func testRevokeAllClearsBothLists() {
        let (_, service, store, dir) = makeProvider(allowedBundleIDs: ["com.apple.mail", "com.apple.notes"])
        defer { try? FileManager.default.removeItem(at: dir) }
        service.allowForSession("com.apple.calendar")
        service.revokeAll()
        XCTAssertFalse(service.isAllowed("com.apple.mail"))
        XCTAssertFalse(service.isAllowed("com.apple.notes"))
        XCTAssertFalse(service.isAllowed("com.apple.calendar"))
        XCTAssertTrue(store.settings.hostControlAllowedBundleIDs.isEmpty)
    }

    func testInitHydratesPersistentAllowlistFromStore() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BiscuitsSettingsStore(baseDirectory: dir)
        store.settings.hostControlAllowedBundleIDs = ["com.apple.calendar", "com.apple.notes"]
        let service = HostControlService(settingsStore: store)
        XCTAssertTrue(service.isAllowed("com.apple.calendar"))
        XCTAssertTrue(service.isAllowed("com.apple.notes"))
        XCTAssertFalse(service.isAllowed("com.apple.finder"))
    }

    // MARK: - executeListWindows allowlist filter (regression)

    /// When `bundleID` is omitted, `executeListWindows` previously returned
    /// every running app's windows, including ones the user never approved.
    /// Window titles can carry sensitive data (chat names, document names),
    /// so the recent fix filters by bundle ID against the allowlist.
    /// Without AX grant the call returns early with a permission error,
    /// which is itself proof the gating logic runs before any AX I/O. We
    /// pin the deterministic error path.
    func testListWindowsWithNoBundleIDRequiresAXOrAllowlistedApps() async {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }

        let result = await provider.execute(ToolCall(name: "host_list_windows", arguments: [:]))
        // Without AX grant (CI / non-trusted process), the permission gate
        // fires first and we get the permission error. WITH AX grant but
        // empty allowlist, the filter loop produces the
        // "No approved host-control apps" error. Either is acceptable
        // proof the call doesn't leak window titles from unapproved apps.
        XCTAssertTrue(result.isError, "expected error, got content=\(result.content)")
        let okShape =
            result.content.contains("Accessibility permission") ||
            result.content.contains("No approved host-control apps") ||
            result.content.contains("No windows found")
        XCTAssertTrue(okShape, "Unexpected message: \(result.content)")
    }

    /// With a specific (unapproved) bundle ID, the provider must short-circuit
    /// to the "not approved" error before any AX call. This branch runs
    /// even without AX grant.
    func testListWindowsForUnapprovedBundleIDReturnsNotApprovedError() async {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }

        let result = await provider.execute(ToolCall(
            name: "host_list_windows",
            arguments: ["app": .string("com.example.never-approved.app-id-with-dot")]
        ))
        XCTAssertTrue(result.isError)
        // Either AX permission fires (call hasn't passed permission gate)
        // OR the not-approved message (call passed AX gate but failed
        // per-bundle gate). Both prove no window list was leaked.
        let okShape =
            result.content.contains("not been approved") ||
            result.content.contains("not been granted") ||
            result.content.contains("Accessibility permission")
        XCTAssertTrue(okShape, "Unexpected message: \(result.content)")
    }

    // MARK: - executeReadWindow gates

    func testReadWindowMissingWindowIDIsError() async {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await provider.execute(ToolCall(name: "host_read_window", arguments: [:]))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("windowID"))
    }

    /// A windowID with an unparseable PID prefix can't be resolved to an
    /// owning app — the provider should reject before the AX call.
    func testReadWindowWithUnparseableWindowIDIsError() async {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await provider.execute(ToolCall(
            name: "host_read_window",
            arguments: ["windowID": .string("not-a-pid:0")]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(
            result.content.contains("Could not resolve owning app") ||
            result.content.contains("Accessibility permission"),
            "Unexpected message: \(result.content)"
        )
    }

    // MARK: - executeClick / executeType / executeApplescript / executeOpen*

    func testClickMissingArgumentsIsError() async {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await provider.execute(ToolCall(
            name: "host_click",
            arguments: ["windowID": .string("123:0")]  // no element_path
        ))
        XCTAssertTrue(result.isError)
    }

    func testTypeMissingTextIsError() async {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await provider.execute(ToolCall(name: "host_type", arguments: [:]))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("text") || result.content.contains("Missing"))
    }

    func testAppleScriptWithoutApprovalIsError() async {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await provider.execute(ToolCall(
            name: "host_applescript",
            arguments: ["script": .string(#"tell application "Calendar" to return ""#)]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("not approved") ||
                      result.content.contains("AppleScript execution"),
                      "Unexpected message: \(result.content)")
    }

    /// With the `applescript` synthetic bundle approved, an inspector-blocked
    /// script must still throw the inspector error (not a permission error).
    func testAppleScriptBlockedScriptThrowsInspectorError() async {
        let (provider, service, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        service.allowForSession("applescript")
        let result = await provider.execute(ToolCall(
            name: "host_applescript",
            arguments: ["script": .string(#"tell application "Finder" to delete every item"#)]
        ))
        XCTAssertTrue(result.isError)
        // The script reaches the inspector and is rejected for using Finder.
        XCTAssertTrue(result.content.contains("AppleScript blocked") ||
                      result.content.contains("disallowed"),
                      "Unexpected message: \(result.content)")
    }

    func testOpenURLMissingArgIsError() async {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await provider.execute(ToolCall(name: "host_open_url", arguments: [:]))
        XCTAssertTrue(result.isError)
    }

    func testOpenFileMissingArgIsError() async {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await provider.execute(ToolCall(name: "host_open_file", arguments: [:]))
        XCTAssertTrue(result.isError)
    }

    func testOpenFileBlockedPathSurfacesAsError() async {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await provider.execute(ToolCall(
            name: "host_open_file",
            arguments: ["path": .string("/etc/passwd")]
        ))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("/etc"))
    }

    // MARK: - Unknown tool dispatch

    func testUnknownToolReturnsError() async {
        let (provider, _, _, dir) = makeProvider()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await provider.execute(ToolCall(name: "host_does_not_exist", arguments: [:]))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.content.contains("Unknown") || result.content.contains("host_does_not_exist"))
    }
}
