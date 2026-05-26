import Foundation
import GRDB

// MARK: - Memory Key-Value Store
// Fast key-value access for preferences, settings, and frequently-read data.
// SQLite table + NSCache overlay for hot reads.

final class MemoryKVStore {
    private let dbPool: DatabasePool
    private let cache = NSCache<NSString, NSString>()

    init(database: AgentDatabase) {
        self.dbPool = database.dbPool
        cache.countLimit = 500
    }

    // MARK: - Composite key

    /// BUG FIX (MED-12): the previous implementation built composite primary
    /// keys with a single `:` separator. If a namespace contained `:` (or a
    /// key started with the next namespace's prefix), two logically distinct
    /// entries could collide on the same composite key and stomp each other
    /// on UPSERT. Example: `(ns="user:settings", key="theme")` and
    /// `(ns="user", key="settings:theme")` produced the same composite
    /// `"user:settings:theme"`. Reject colons in input — callers in this
    /// codebase don't use colon-bearing namespaces, so this is a tightening
    /// rather than a behaviour change. Falls back to a sanitised key (colon
    /// replaced with `\u{1F}` ASCII Unit Separator) so legacy callers that
    /// somehow slip a colon through aren't silently corrupting data.
    private static func compositeKey(namespace: String, key: String) -> String {
        let safeNamespace = namespace.replacingOccurrences(of: ":", with: "\u{1F}")
        let safeKey = key.replacingOccurrences(of: ":", with: "\u{1F}")
        if safeNamespace != namespace || safeKey != key {
            BiscuitsLog.storage.warning("MemoryKVStore: colon stripped from KV namespace/key (collision-prone); namespace='\(namespace, privacy: .public)' key='\(key, privacy: .public)'")
        }
        return "\(safeNamespace):\(safeKey)"
    }

    // MARK: - Read / Write

    /// Get a value by namespace and key. Returns nil if not found.
    func get(namespace: String, key: String) -> String? {
        let compositeKey = Self.compositeKey(namespace: namespace, key: key)
        let cacheKey = NSString(string: compositeKey)

        // Check cache first
        if let cached = cache.object(forKey: cacheKey) {
            return cached as String
        }

        // Fall back to database
        do {
            var value = try dbPool.read { db in
                try String.fetchOne(db, sql: "SELECT value FROM kv_store WHERE key = ?",
                                   arguments: [compositeKey])
            }
            // BUG FIX (HIGH): legacy rows written before the colon-substitution
            // change used the raw `namespace:key` composite. If the new-format
            // lookup misses and the key/namespace contained colons, try the
            // legacy composite so pre-upgrade data is not silently lost.
            if value == nil {
                let legacyKey = "\(namespace):\(key)"
                if legacyKey != compositeKey {
                    value = try dbPool.read { db in
                        try String.fetchOne(db, sql: "SELECT value FROM kv_store WHERE key = ?",
                                           arguments: [legacyKey])
                    }
                }
            }
            if let value {
                cache.setObject(NSString(string: value), forKey: cacheKey)
            }
            return value
        } catch {
            BiscuitsLog.storage.error("KV read failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Set a value. Overwrites if key already exists.
    func set(namespace: String, key: String, value: String) {
        let compositeKey = Self.compositeKey(namespace: namespace, key: key)
        let cacheKey = NSString(string: compositeKey)
        cache.setObject(NSString(string: value), forKey: cacheKey)

        do {
            try dbPool.write { db in
                try db.execute(sql: """
                    INSERT INTO kv_store (key, namespace, value, updatedAt) VALUES (?, ?, ?, ?)
                    ON CONFLICT(key) DO UPDATE SET value = excluded.value, updatedAt = excluded.updatedAt
                    """, arguments: [compositeKey, namespace, value, Date()])
            }
        } catch {
            BiscuitsLog.storage.error("KV write failed: \(error.localizedDescription)")
        }
    }

    /// Delete a key.
    func delete(namespace: String, key: String) {
        let compositeKey = Self.compositeKey(namespace: namespace, key: key)
        let cacheKey = NSString(string: compositeKey)
        cache.removeObject(forKey: cacheKey)

        do {
            try dbPool.write { db in
                try db.execute(sql: "DELETE FROM kv_store WHERE key = ?", arguments: [compositeKey])
            }
        } catch {
            BiscuitsLog.storage.error("KV delete failed: \(error.localizedDescription)")
        }
    }

    /// Get all keys in a namespace.
    func keys(in namespace: String) -> [String] {
        do {
            return try dbPool.read { db in
                let rows = try Row.fetchAll(db, sql: "SELECT key FROM kv_store WHERE namespace = ?", arguments: [namespace])
                return rows.compactMap { row -> String? in
                    guard let fullKey: String = row["key"] else { return nil }
                    // Strip namespace prefix (using the safe separator)
                    // BUG FIX (HIGH): the safe namespace prefix uses \u{1F} instead
                    // of `:` when the original namespace contained colons. Try
                    // both forms so we match regardless of whether the row was
                    // written before or after the colon-substitution change.
                    let safeNamespace = namespace.replacingOccurrences(of: ":", with: "\u{1F}")
                    let safePrefix = "\(safeNamespace):"
                    let rawPrefix = "\(namespace):"
                    var stripped: String
                    if fullKey.hasPrefix(safePrefix) {
                        stripped = String(fullKey.dropFirst(safePrefix.count))
                    } else if fullKey.hasPrefix(rawPrefix) {
                        stripped = String(fullKey.dropFirst(rawPrefix.count))
                    } else {
                        stripped = fullKey
                    }
                    // BUG FIX (HIGH): reverse the \u{1F} → `:` substitution so
                    // callers see the original key they stored. Without this,
                    // `set(ns, "file:/path", v); keys(in: ns)` returned
                    // "file\u{1F}/path" instead of "file:/path", breaking
                    // round-trip invariants (VMFileIndex `hasPrefix("file:")`).
                    return stripped.replacingOccurrences(of: "\u{1F}", with: ":")
                }
            }
        } catch {
            return []
        }
    }

    /// Get all key-value pairs in a namespace.
    func all(in namespace: String) -> [String: String] {
        do {
            return try dbPool.read { db in
                let rows = try Row.fetchAll(db, sql: "SELECT key, value FROM kv_store WHERE namespace = ?", arguments: [namespace])
                var result: [String: String] = [:]
                for row in rows {
                    if let key: String = row["key"], let value: String = row["value"] {
                        let safeNamespace = namespace.replacingOccurrences(of: ":", with: "\u{1F}")
                        let safePrefix = "\(safeNamespace):"
                        let rawPrefix = "\(namespace):"
                        var cleanKey: String
                        if key.hasPrefix(safePrefix) {
                            cleanKey = String(key.dropFirst(safePrefix.count))
                        } else if key.hasPrefix(rawPrefix) {
                            cleanKey = String(key.dropFirst(rawPrefix.count))
                        } else {
                            cleanKey = key
                        }
                        // BUG FIX (HIGH): reverse colon substitution.
                        cleanKey = cleanKey.replacingOccurrences(of: "\u{1F}", with: ":")
                        result[cleanKey] = value
                    }
                }
                return result
            }
        } catch {
            return [:]
        }
    }

    /// Delete all keys in a namespace.
    func clearNamespace(_ namespace: String) {
        cache.removeAllObjects()
        do {
            try dbPool.write { db in
                try db.execute(sql: "DELETE FROM kv_store WHERE namespace = ?", arguments: [namespace])
            }
        } catch {
            BiscuitsLog.storage.error("KV clear namespace failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Typed Accessors

    /// Get a Codable value.
    func getCodable<T: Codable>(namespace: String, key: String, type: T.Type) -> T? {
        guard let json = get(namespace: namespace, key: key),
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Set a Codable value.
    func setCodable<T: Codable>(namespace: String, key: String, value: T) {
        guard let data = try? JSONEncoder().encode(value),
              let json = String(data: data, encoding: .utf8) else { return }
        set(namespace: namespace, key: key, value: json)
    }
}
