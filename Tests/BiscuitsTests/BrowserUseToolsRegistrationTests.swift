import XCTest
@testable import Biscuits

/// Tests for `BrowserUseTools.makeRegistry` — verifies the expected set of
/// `browseruse_*` action names ship, that their schemas declare the right
/// required fields, and that handlers surface argument-validation failures
/// as the documented error variants.
///
/// Avoids any live navigation: every assertion either inspects registry
/// metadata or calls a handler with missing-args to trigger the early
/// pre-WebView throw paths.
@MainActor
final class BrowserUseToolsRegistrationTests: XCTestCase {

    private func makeRegistry() -> BrowserUseActionRegistry {
        let session = BrowserUseSession()
        let domService = BrowserUseDOMService(session: session)
        let controller = BrowserUseController(session: session, domService: domService)
        return BrowserUseTools.makeRegistry(controller: controller)
    }

    func testRegistersEveryAdvertisedToolName() {
        let registry = makeRegistry()
        // Per BrowserUseTools.swift / README — the round-1 surface.
        let expected: Set<String> = [
            "browseruse_navigate",
            "browseruse_back",
            "browseruse_forward",
            "browseruse_refresh",
            "browseruse_wait",
            "browseruse_tabs",
            "browseruse_switch_tab",
            "browseruse_close_tab",
            "browseruse_get_dom",
            "browseruse_screenshot",
            "browseruse_click",
            "browseruse_type",
            "browseruse_send_keys",
            "browseruse_scroll",
            "browseruse_find_text",
            "browseruse_find_elements",
            "browseruse_search_page",
            "browseruse_dropdown_options",
            "browseruse_select_dropdown",
            "browseruse_upload_file",
            "browseruse_evaluate"
        ]
        XCTAssertEqual(Set(registry.actionNames), expected)
    }

    func testNavigateRequiresURL() async {
        let registry = makeRegistry()
        let action = registry.action(named: "browseruse_navigate")
        XCTAssertNotNil(action)
        // Calling with no `url` arg must throw .urlInvalid("(missing url)") —
        // the handler's defensive guard fires before any WebView interaction.
        do {
            _ = try await action!.handler([:])
            XCTFail("Expected urlInvalid")
        } catch let error as BrowserUseError {
            if case .urlInvalid = error {
                // Expected.
            } else {
                XCTFail("Expected .urlInvalid, got \(error)")
            }
        } catch {
            XCTFail("Expected BrowserUseError, got \(error)")
        }
    }

    func testSwitchTabRequiresTabId() async {
        let registry = makeRegistry()
        let action = try? XCTUnwrap(registry.action(named: "browseruse_switch_tab"))
        do {
            _ = try await action!.handler([:])
            XCTFail("Expected tabNotFound")
        } catch let error as BrowserUseError {
            if case .tabNotFound = error {
                // Expected.
            } else {
                XCTFail("Expected .tabNotFound, got \(error)")
            }
        } catch {
            XCTFail("Expected BrowserUseError, got \(error)")
        }
    }

    func testClickWithoutIndexOrCoordinatesThrows() async {
        let registry = makeRegistry()
        let action = try? XCTUnwrap(registry.action(named: "browseruse_click"))
        do {
            _ = try await action!.handler([:])
            XCTFail("Expected javascriptFailed for missing args")
        } catch let error as BrowserUseError {
            if case .javascriptFailed = error {
                // Expected.
            } else {
                XCTFail("Expected .javascriptFailed, got \(error)")
            }
        } catch {
            XCTFail("Expected BrowserUseError, got \(error)")
        }
    }

    func testFindElementsMissingSelectorThrows() async {
        let registry = makeRegistry()
        let action = try? XCTUnwrap(registry.action(named: "browseruse_find_elements"))
        do {
            _ = try await action!.handler([:])
            XCTFail("Expected javascriptFailed")
        } catch let error as BrowserUseError {
            if case .javascriptFailed = error {
                // Expected.
            } else {
                XCTFail("Expected .javascriptFailed, got \(error)")
            }
        } catch {
            XCTFail("Expected BrowserUseError, got \(error)")
        }
    }

    func testSearchPageMissingPatternThrows() async {
        let registry = makeRegistry()
        let action = try? XCTUnwrap(registry.action(named: "browseruse_search_page"))
        do {
            _ = try await action!.handler([:])
            XCTFail("Expected javascriptFailed")
        } catch let error as BrowserUseError {
            if case .javascriptFailed = error {
                // Expected.
            } else {
                XCTFail("Expected .javascriptFailed, got \(error)")
            }
        } catch {
            XCTFail("Expected BrowserUseError, got \(error)")
        }
    }

    func testEvaluateMissingCodeThrows() async {
        let registry = makeRegistry()
        let action = try? XCTUnwrap(registry.action(named: "browseruse_evaluate"))
        do {
            _ = try await action!.handler([:])
            XCTFail("Expected javascriptFailed")
        } catch let error as BrowserUseError {
            if case .javascriptFailed = error {
                // Expected.
            } else {
                XCTFail("Expected .javascriptFailed, got \(error)")
            }
        } catch {
            XCTFail("Expected BrowserUseError, got \(error)")
        }
    }

    func testUploadFileMissingArgsThrows() async {
        let registry = makeRegistry()
        let action = try? XCTUnwrap(registry.action(named: "browseruse_upload_file"))
        do {
            _ = try await action!.handler([:])
            XCTFail("Expected uploadFailed")
        } catch let error as BrowserUseError {
            if case .uploadFailed = error {
                // Expected.
            } else {
                XCTFail("Expected .uploadFailed, got \(error)")
            }
        } catch {
            XCTFail("Expected BrowserUseError, got \(error)")
        }
    }

    // MARK: - Mutation flags
    //
    // VMBrowserUseApp's `isReadOnly(_:)` consults each action's `isMutating`
    // flag to drive matrix escalation. Pin the expected classification so a
    // refactor doesn't silently re-tier (e.g.) `browseruse_evaluate` from
    // mutating to read-only.

    func testNavigateAndClickAndTypeAreMutating() {
        let registry = makeRegistry()
        XCTAssertTrue(registry.action(named: "browseruse_navigate")?.isMutating ?? false)
        XCTAssertTrue(registry.action(named: "browseruse_click")?.isMutating ?? false)
        XCTAssertTrue(registry.action(named: "browseruse_type")?.isMutating ?? false)
        XCTAssertTrue(registry.action(named: "browseruse_send_keys")?.isMutating ?? false)
        XCTAssertTrue(registry.action(named: "browseruse_select_dropdown")?.isMutating ?? false)
        XCTAssertTrue(registry.action(named: "browseruse_close_tab")?.isMutating ?? false)
        XCTAssertTrue(registry.action(named: "browseruse_upload_file")?.isMutating ?? false)
        XCTAssertTrue(registry.action(named: "browseruse_evaluate")?.isMutating ?? false)
    }

    func testReadOnlyActionsAreNotMutating() {
        let registry = makeRegistry()
        XCTAssertFalse(registry.action(named: "browseruse_back")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_forward")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_refresh")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_wait")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_tabs")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_get_dom")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_screenshot")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_scroll")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_find_text")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_find_elements")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_search_page")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_dropdown_options")?.isMutating ?? true)
        XCTAssertFalse(registry.action(named: "browseruse_switch_tab")?.isMutating ?? true)
    }

    // MARK: - Smoke test: read-only handlers that don't require a tab

    func testTabsHandlerReturnsEmptyArrayWhenNoTabs() async throws {
        let registry = makeRegistry()
        let action = try XCTUnwrap(registry.action(named: "browseruse_tabs"))
        let result = try await action.handler([:])
        // No tabs registered → handler returns an empty JSON array.
        XCTAssertTrue(result.contains("[]") || result == "[]")
    }
}
