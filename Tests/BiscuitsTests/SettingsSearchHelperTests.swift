import XCTest
@testable import Biscuits

/// Tests for `SettingsSearchHelper.search(query:)` — the cross-tab
/// search index that powers the SettingsView search field. Pure
/// value-in / value-out; no UI, no I/O.
final class SettingsSearchHelperTests: XCTestCase {

    // MARK: - Empty / whitespace queries

    func testEmptyQueryReturnsEmpty() {
        XCTAssertTrue(SettingsSearchHelper.search(query: "").isEmpty,
                      "empty query must yield no results (avoid surfacing the entire catalog)")
    }

    func testWhitespaceOnlyQueryReturnsEmpty() {
        XCTAssertTrue(SettingsSearchHelper.search(query: "   ").isEmpty)
        XCTAssertTrue(SettingsSearchHelper.search(query: "\t\n").isEmpty)
    }

    // MARK: - Substring matching across label / section / tab

    func testQueryMatchesLabel() {
        let results = SettingsSearchHelper.search(query: "Soul")
        XCTAssertTrue(results.contains(where: { $0.label == "Soul File" }),
                      "query 'Soul' must surface the Soul File entry")
    }

    func testQueryMatchesSection() {
        let results = SettingsSearchHelper.search(query: "Authentication")
        XCTAssertTrue(results.contains(where: { $0.section == "Authentication" }),
                      "query 'Authentication' must surface entries in that section")
    }

    func testQueryMatchesTab() {
        let results = SettingsSearchHelper.search(query: "Diagnostics")
        XCTAssertTrue(results.contains(where: { $0.tab == "Diagnostics" }),
                      "query 'Diagnostics' must surface every Diagnostics-tab entry")
        // Sanity: there must be at least one Diagnostics entry.
        XCTAssertGreaterThanOrEqual(results.count, 1)
    }

    // MARK: - Case-insensitive matching

    func testCaseInsensitiveMatching() {
        let lower = SettingsSearchHelper.search(query: "api key")
        let upper = SettingsSearchHelper.search(query: "API KEY")
        let mixed = SettingsSearchHelper.search(query: "Api Key")
        XCTAssertEqual(lower.count, upper.count, "case must not affect match count")
        XCTAssertEqual(lower.count, mixed.count, "case must not affect match count")
        XCTAssertTrue(lower.contains(where: { $0.label == "API Key" }))
    }

    // MARK: - No-match query

    func testQueryWithNoMatchesReturnsEmpty() {
        XCTAssertTrue(SettingsSearchHelper.search(query: "zzzzzz-no-such-entry").isEmpty)
    }

    // MARK: - Catalog completeness sanity

    func testCatalogIncludesAllPrimaryTabs() {
        let tabs = Set(SettingsSearchHelper.entries.map { $0.tab })
        XCTAssertTrue(tabs.contains("General"),
                      "catalog must include at least one General-tab entry")
        XCTAssertTrue(tabs.contains("Model"),
                      "catalog must include at least one Model-tab entry")
        XCTAssertTrue(tabs.contains("Tools"),
                      "catalog must include at least one Tools-tab entry")
        XCTAssertTrue(tabs.contains("Diagnostics"),
                      "catalog must include at least one Diagnostics-tab entry")
    }

    func testCatalogEntriesAreNonEmpty() {
        for entry in SettingsSearchHelper.entries {
            XCTAssertFalse(entry.label.isEmpty)
            XCTAssertFalse(entry.tab.isEmpty)
            XCTAssertFalse(entry.section.isEmpty)
        }
    }

    // MARK: - Substring match (not whole-word)
    //
    // The view's helper does substring matching (not whole-word) so a
    // user typing "auth" surfaces "Authentication" entries too.

    func testPartialSubstringMatch() {
        let results = SettingsSearchHelper.search(query: "auth")
        XCTAssertTrue(results.contains(where: { $0.section == "Authentication" }),
                      "partial substring must match 'Authentication' via 'auth'")
    }

    // MARK: - Trimming behavior

    func testQueryIsNotTrimmedDestructively() {
        // The helper trims for the empty check but does NOT trim for the
        // match itself — a user typing " API " still matches API entries.
        let results = SettingsSearchHelper.search(query: " API ")
        // Behaviour: the lowercased query is " api " with surrounding
        // spaces. " api " is not a substring of any label/section/tab,
        // so no match. Pin the actual rule so a future "trim before
        // match" change surfaces here.
        XCTAssertTrue(results.isEmpty,
                      "the current rule does NOT trim before the substring match; if you want trimming, update both the impl and this test")
    }
}
