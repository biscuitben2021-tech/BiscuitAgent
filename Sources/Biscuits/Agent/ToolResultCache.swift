import Foundation
import CryptoKit

// MARK: - Cache Policy

/// How a tool's results should be cached. Set per-tool by the provider that
/// owns the tool, or via the static defaults in `AssistantToolRouter`.
enum ToolCachePolicy: Equatable, Sendable {
    /// Don't cache. Use this for any tool with side effects, anything whose
    /// output isn't a pure function of its arguments, or anything where stale
    /// data would be actively harmful.
    case none
    /// Cache for the lifetime of one user-initiated turn (one `send()` call),
    /// with a 5-minute hard ceiling so cross-turn re-asks within a short window
    /// also hit the cache.
    case perTurn
    /// Cache for the given number of seconds, regardless of turn boundaries.
    case ttl(seconds: TimeInterval)
}

// MARK: - Cache

/// Content-addressed cache for read-only tool results. Lets the agent re-ask
/// for the same files / web search / calendar query inside one turn (or within
/// a short window across turns) without paying the latency or cost twice.
///
/// Keyed by `(toolName, sha256(JSON args))`. Only successful, non-error results
/// are stored — caching an error would mask a now-recoverable failure.
actor ToolResultCache {
    /// Hard ceiling on perTurn entries even if `beginTurn()` is never called.
    static let perTurnTTLSeconds: TimeInterval = 300

    private struct Entry {
        let payload: ToolResultPayload
        let toolName: String
        /// Canonical args copy used for selective invalidation (e.g. file path).
        let arguments: [String: ToolValue]
        let insertedAt: Date
        let policy: ToolCachePolicy
        /// The turn id at insertion. Only meaningful for `.perTurn` entries.
        let turnID: UUID
    }

    private let capacity: Int
    private var entries: [String: Entry] = [:]
    /// LRU order: oldest first, newest last. Strings here are cache keys.
    private var lruOrder: [String] = []
    private var currentTurnID: UUID = UUID()

    /// Lifetime hit/miss counters. Settings UI reads these via `stats()`.
    private(set) var hits: Int = 0
    private(set) var misses: Int = 0

    init(capacity: Int = 512) {
        self.capacity = capacity
    }

    // MARK: - Turn Lifecycle

    /// Called by `AssistantService` at the top of each `send()`. Drops every
    /// `.perTurn` entry from the previous turn so the model gets a fresh read
    /// when the user starts a new request, but TTL entries (web search, etc.)
    /// survive across turns.
    func beginTurn() {
        currentTurnID = UUID()
        let staleKeys = entries.compactMap { (key, entry) -> String? in
            if case .perTurn = entry.policy { return key }
            return nil
        }
        for key in staleKeys {
            entries.removeValue(forKey: key)
        }
        lruOrder.removeAll { entries[$0] == nil }
    }

    // MARK: - Lookup

    /// Returns a cached payload if one exists for `(toolName, args)` and is
    /// still fresh under its policy. Updates LRU order and hit/miss counters.
    ///
    /// BUG FIX (defense-in-depth): refuse to serve credentials-gated tool
    /// results from the cache regardless of how an entry might have ended
    /// up here. A cache hit bypasses the router's per-call provenance gate,
    /// so a `credentials_*` payload cached during a `.userChat` turn would
    /// otherwise be served verbatim into a subsequent `.toolResult`-driven
    /// turn — exactly the cross-trust-boundary leak the gate exists to
    /// prevent. Mirrors the bar in `put(...)`.
    func get(toolName: String, arguments: [String: ToolValue]) -> ToolResultPayload? {
        // Defense-in-depth: refuse to serve cached results for any
        // credentials-gated tool. Uses the canonical Redactor predicate
        // so cache and router cannot drift out of sync.
        if Redactor.isCredentialsGatedTool(toolName) {
            return nil
        }
        let key = Self.cacheKey(toolName: toolName, arguments: arguments)
        guard let entry = entries[key] else {
            misses += 1
            return nil
        }

        // Freshness check.
        let age = Date().timeIntervalSince(entry.insertedAt)
        switch entry.policy {
        case .none:
            // Shouldn't ever land in the cache, but be defensive.
            evict(key: key)
            misses += 1
            return nil
        case .perTurn:
            let sameTurn = entry.turnID == currentTurnID
            if !sameTurn || age > Self.perTurnTTLSeconds {
                evict(key: key)
                misses += 1
                return nil
            }
        case .ttl(let seconds):
            if age > seconds {
                evict(key: key)
                misses += 1
                return nil
            }
        }

        // Bump LRU order.
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
        hits += 1

        // Mark the returned payload as cached so callers (AssistantService) can
        // tag the corresponding event with cached: true and skip re-logging it.
        var cached = entry.payload
        cached.cached = true
        return cached
    }

    // MARK: - Insert

    /// Store a successful tool result under the given policy. Errors are
    /// silently dropped — caching a transient failure would prevent the
    /// self-healing executor from retrying with fresh state next time.
    ///
    /// BUG FIX (defense-in-depth): unconditionally refuse to cache results
    /// from credentials-gated tools, regardless of the policy a caller
    /// supplied. The router never sets a non-`.none` policy for
    /// `credentials_*` / `history_read`, but a future provider misconfig
    /// or a malicious plugin returning `.perTurn` for one of these names
    /// would otherwise leak the decrypted vault payload across turns and
    /// (worse) into provenance-changed turns, where the credentials gate
    /// at `execute(_:)` would NOT be re-consulted on a cache hit.
    func put(
        toolName: String,
        arguments: [String: ToolValue],
        payload: ToolResultPayload,
        policy: ToolCachePolicy
    ) {
        guard policy != .none else { return }
        guard !payload.isError else { return }
        // Hard bar at the cache layer for credentials-gated tool names.
        // Uses the canonical Redactor predicate so cache and router
        // cannot drift out of sync.
        if Redactor.isCredentialsGatedTool(toolName) {
            return
        }

        let key = Self.cacheKey(toolName: toolName, arguments: arguments)
        let entry = Entry(
            payload: payload,
            toolName: toolName,
            arguments: arguments,
            insertedAt: Date(),
            policy: policy,
            turnID: currentTurnID
        )
        entries[key] = entry
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)

        // Evict oldest until we're back under capacity.
        while lruOrder.count > capacity {
            let oldest = lruOrder.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    // MARK: - Invalidation

    /// Drop every entry for the given tool name. Used by the `tool_cache_invalidate`
    /// tool when the agent knows external state has changed.
    func invalidate(toolName: String) {
        let toRemove = entries.filter { $0.value.toolName == toolName }.map(\.key)
        for key in toRemove { evict(key: key) }
    }

    /// Drop every entry. Exposed via `tool_cache_invalidate` with no arguments.
    func invalidateAll() {
        entries.removeAll()
        lruOrder.removeAll()
    }

    /// When `files_write` / `files_append` / `files_delete` / `files_move` runs,
    /// any cached `files_read` whose `path` argument matches (or is a prefix of
    /// `files_list`'s directory) becomes stale. Called from the router right
    /// after a write-side files tool succeeds.
    func invalidateFilesRead(matchingPath path: String) {
        let normalized = Self.normalizePath(path)
        let toRemove = entries.filter { (_, entry) in
            switch entry.toolName {
            case "files_read":
                if let p = entry.arguments["path"]?.stringValue {
                    return Self.normalizePath(p) == normalized
                }
                return false
            case "files_list":
                // List of a directory is invalidated by any write inside it.
                if let dir = entry.arguments["path"]?.stringValue {
                    let d = Self.normalizePath(dir)
                    return normalized == d || normalized.hasPrefix(d + "/")
                }
                // Default list path is /root.
                return normalized.hasPrefix("/root")
            default:
                return false
            }
        }.map(\.key)
        for key in toRemove { evict(key: key) }
    }

    // MARK: - Stats

    /// Snapshot of the cache state for the settings UI counter.
    struct Stats: Equatable, Sendable {
        let hits: Int
        let misses: Int
        let size: Int
        let capacity: Int

        var hitRate: Double {
            let total = hits + misses
            return total > 0 ? Double(hits) / Double(total) : 0
        }
    }

    func stats() -> Stats {
        Stats(hits: hits, misses: misses, size: entries.count, capacity: capacity)
    }

    /// Reset the hit/miss counters (the entries themselves are kept).
    /// Settings exposes this so a user can re-measure cache effectiveness.
    func resetCounters() {
        hits = 0
        misses = 0
    }

    // MARK: - Internals

    private func evict(key: String) {
        entries.removeValue(forKey: key)
        lruOrder.removeAll { $0 == key }
    }

    /// Build a deterministic cache key from `(toolName, args)`. Args are
    /// canonicalized (sorted keys, recursively) before hashing so two calls
    /// with logically identical but differently-ordered arguments collide.
    static func cacheKey(toolName: String, arguments: [String: ToolValue]) -> String {
        let canonical = canonicalize(.object(arguments))
        let data = Data(canonical.utf8)
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(toolName):\(hex)"
    }

    /// Stable string representation of a `ToolValue` tree with object keys
    /// sorted at every level. Used purely for hashing — not human-readable.
    private static func canonicalize(_ value: ToolValue) -> String {
        switch value {
        case .string(let s): return "\"\(s.replacingOccurrences(of: "\"", with: "\\\""))\""
        case .number(let n): return String(n)
        case .boolean(let b): return b ? "true" : "false"
        case .null: return "null"
        case .array(let arr):
            return "[" + arr.map(canonicalize).joined(separator: ",") + "]"
        case .object(let dict):
            let sorted = dict.sorted { $0.key < $1.key }
            let body = sorted.map { "\"\($0.key)\":\(canonicalize($0.value))" }.joined(separator: ",")
            return "{" + body + "}"
        }
    }

    /// Strip trailing slash and collapse double slashes so `/root/foo` and
    /// `/root/foo/` compare equal during invalidation.
    private static func normalizePath(_ path: String) -> String {
        var p = path
        while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
        if p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }
}
