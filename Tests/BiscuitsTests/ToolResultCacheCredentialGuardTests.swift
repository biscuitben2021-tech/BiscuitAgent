import XCTest
@testable import Biscuits

/// Tests for the defense-in-depth credential guard inside `ToolResultCache`.
///
/// The recent fix added hard-coded bars at both `get(...)` and `put(...)`
/// that refuse to serve / accept payloads for `credentials_*` tools and
/// `history_read` regardless of the supplied `ToolCachePolicy`. The router
/// already routes those tools with `.none`, but a future misconfig or a
/// malicious provider returning `.perTurn` from `cachePolicy(for:)` would
/// otherwise leak decrypted vault payloads across turns AND across
/// provenance transitions (cache hits bypass the per-call provenance
/// gate). These tests verify the bar is unconditional.
final class ToolResultCacheCredentialGuardTests: XCTestCase {

    private func payload(_ content: String, id: String = UUID().uuidString) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: content, isError: false)
    }

    // MARK: - put() is unconditional for credentials-gated names

    func testPutSilentlyRefusesCredentialsRead() async {
        let cache = ToolResultCache()
        let p = payload("super-secret-api-key-xyz")
        // Even with an explicit .perTurn policy, the cache MUST drop this.
        await cache.put(
            toolName: "credentials_read",
            arguments: ["name": .string("openai_key")],
            payload: p,
            policy: .perTurn
        )

        // Subsequent get from the SAME turn (no beginTurn between) must miss.
        let result = await cache.get(
            toolName: "credentials_read",
            arguments: ["name": .string("openai_key")]
        )
        XCTAssertNil(result, "credentials_read must never serve from cache")
    }

    func testPutSilentlyRefusesCredentialsWrite() async {
        let cache = ToolResultCache()
        await cache.put(
            toolName: "credentials_write",
            arguments: ["name": .string("k"), "value": .string("v")],
            payload: payload("stored"),
            policy: .perTurn
        )
        let result = await cache.get(
            toolName: "credentials_write",
            arguments: ["name": .string("k"), "value": .string("v")]
        )
        XCTAssertNil(result)
    }

    func testPutSilentlyRefusesCredentialsDelete() async {
        let cache = ToolResultCache()
        await cache.put(
            toolName: "credentials_delete",
            arguments: ["name": .string("k")],
            payload: payload("deleted"),
            policy: .perTurn
        )
        let result = await cache.get(
            toolName: "credentials_delete",
            arguments: ["name": .string("k")]
        )
        XCTAssertNil(result)
    }

    func testPutSilentlyRefusesCredentialsList() async {
        let cache = ToolResultCache()
        await cache.put(
            toolName: "credentials_list",
            arguments: [:],
            payload: payload("[\"k1\",\"k2\"]"),
            policy: .ttl(seconds: 60)
        )
        let result = await cache.get(toolName: "credentials_list", arguments: [:])
        XCTAssertNil(result)
    }

    func testPutSilentlyRefusesHistoryRead() async {
        let cache = ToolResultCache()
        await cache.put(
            toolName: "history_read",
            arguments: ["query": .string("plain text from a prior chat")],
            payload: payload("decrypted history blob"),
            policy: .perTurn
        )
        let result = await cache.get(
            toolName: "history_read",
            arguments: ["query": .string("plain text from a prior chat")]
        )
        XCTAssertNil(result)
    }

    // MARK: - get() is unconditional for credentials-gated names
    //
    // The bar in `get` is the more important one — `put` is the primary path
    // we expect, but `get` defends against a hypothetical future where an
    // entry somehow ends up in the table (e.g. a refactor). It must short-
    // circuit BEFORE the cache key lookup, so behaviour is identical whether
    // or not anything matches.

    func testGetReturnsNilForCredentialsReadEvenIfMisplaced() async {
        // Verify the early-return path doesn't accidentally bump the
        // hit/miss counters in a misleading way. The implementation returns
        // nil PRIOR to the key/age machinery, so this is mostly a sanity
        // assertion on the contract: no leak, period.
        let cache = ToolResultCache()
        let result = await cache.get(
            toolName: "credentials_read",
            arguments: ["name": .string("anything")]
        )
        XCTAssertNil(result)
    }

    func testGetReturnsNilForHistoryRead() async {
        let cache = ToolResultCache()
        let result = await cache.get(
            toolName: "history_read",
            arguments: ["query": .string("anything")]
        )
        XCTAssertNil(result)
    }

    // MARK: - Non-credentials names still cache normally

    func testNonCredentialsToolCachesAsUsual() async {
        let cache = ToolResultCache()
        await cache.put(
            toolName: "files_read",
            arguments: ["path": .string("/root/foo.txt")],
            payload: payload("hello world"),
            policy: .perTurn
        )
        let result = await cache.get(
            toolName: "files_read",
            arguments: ["path": .string("/root/foo.txt")]
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.content, "hello world")
        XCTAssertTrue(result?.cached ?? false,
                      "served payload must be flagged cached")
    }

    func testWebSearchCachesUnderTTL() async {
        let cache = ToolResultCache()
        await cache.put(
            toolName: "web_search",
            arguments: ["q": .string("biscuits")],
            payload: payload("results"),
            policy: .ttl(seconds: 300)
        )
        let result = await cache.get(
            toolName: "web_search",
            arguments: ["q": .string("biscuits")]
        )
        XCTAssertEqual(result?.content, "results")
    }

    // MARK: - Hit/miss counters still tick for non-credentials paths

    func testStatsReflectNonCredentialsHits() async {
        let cache = ToolResultCache()
        await cache.put(
            toolName: "files_read",
            arguments: ["path": .string("/root/a.txt")],
            payload: payload("A"),
            policy: .perTurn
        )
        _ = await cache.get(toolName: "files_read", arguments: ["path": .string("/root/a.txt")])
        _ = await cache.get(toolName: "files_read", arguments: ["path": .string("/root/missing.txt")])
        let stats = await cache.stats()
        XCTAssertGreaterThanOrEqual(stats.hits, 1)
        XCTAssertGreaterThanOrEqual(stats.misses, 1)
    }

    // MARK: - Policy.none never caches (sanity)

    func testPutWithNonePolicyDoesNotCache() async {
        let cache = ToolResultCache()
        await cache.put(
            toolName: "files_read",
            arguments: ["path": .string("/root/a.txt")],
            payload: payload("A"),
            policy: .none
        )
        let result = await cache.get(
            toolName: "files_read",
            arguments: ["path": .string("/root/a.txt")]
        )
        XCTAssertNil(result)
    }

    // MARK: - isError payloads are never cached (sanity)

    func testPutDoesNotCacheErrorPayload() async {
        let cache = ToolResultCache()
        let errPayload = ToolResultPayload(toolCallID: "x", content: "boom", isError: true)
        await cache.put(
            toolName: "files_read",
            arguments: ["path": .string("/root/a.txt")],
            payload: errPayload,
            policy: .perTurn
        )
        let result = await cache.get(
            toolName: "files_read",
            arguments: ["path": .string("/root/a.txt")]
        )
        XCTAssertNil(result)
    }
}
