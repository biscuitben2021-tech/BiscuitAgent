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

    // MARK: - Read / Write

    /// Get a value by namespace and key. Returns nil if not found.
    func get(namespace: String, key: String) -> String? {
        let cacheKey = NSString(string: "\(namespace):\(key)")

        // Check cache first
        if let cached = cache.object(forKey: cacheKey) {
            return cached as String
        }

        // Fall back to database
        do {
            let compositeKey = "\(namespace):\(key)"
            let value = try dbPool.read { db in
                try String.fetchOne(db, sql: "SELECT value FROM kv_store WHERE key = ?",
                                   arguments: [compositeKey])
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
        let cacheKey = NSString(string: "\(namespace):\(key)")
        cache.setObject(NSString(string: value), forKey: cacheKey)

        do {
            try dbPool.write { db in
                try db.execute(sql: """
                    INSERT INTO kv_store (key, namespace, value, updatedAt) VALUES (?, ?, ?, ?)
                    ON CONFLICT(key) DO UPDATE SET value = excluded.value, updatedAt = excluded.updatedAt
                    """, arguments: ["\(namespace):\(key)", namespace, value, Date()])
            }
        } catch {
            BiscuitsLog.storage.error("KV write failed: \(error.localizedDescription)")
        }
    }

    /// Delete a key.
    func delete(namespace: String, key: String) {
        let cacheKey = NSString(string: "\(namespace):\(key)")
        cache.removeObject(forKey: cacheKey)

        do {
            try dbPool.write { db in
                try db.execute(sql: "DELETE FROM kv_store WHERE key = ?", arguments: ["\(namespace):\(key)"])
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
                    // Strip namespace prefix
                    let prefix = "\(namespace):"
                    return fullKey.hasPrefix(prefix) ? String(fullKey.dropFirst(prefix.count)) : fullKey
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
                        let prefix = "\(namespace):"
                        let cleanKey = key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key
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
