import XCTest
@testable import Biscuits

/// Tests for `MemoryKVStore` — covers raw and Codable round-trips, namespace
/// isolation, and key/list/clear semantics.
@MainActor
final class MemoryKVStoreTests: XCTestCase {

    private var tempDir: URL!
    private var database: AgentDatabase!
    private var kv: MemoryKVStore!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dbPath = tempDir.appendingPathComponent("agent.db").path
        database = try AgentDatabase(path: dbPath)
        kv = MemoryKVStore(database: database)
    }

    override func tearDown() async throws {
        kv = nil
        database = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Raw values

    func testGetReturnsNilForMissingKey() {
        XCTAssertNil(kv.get(namespace: "prefs", key: "missing"))
    }

    func testSetThenGetRoundTrips() {
        kv.set(namespace: "prefs", key: "theme", value: "dark")
        XCTAssertEqual(kv.get(namespace: "prefs", key: "theme"), "dark")
    }

    func testSetOverwritesExistingValue() {
        kv.set(namespace: "prefs", key: "theme", value: "dark")
        kv.set(namespace: "prefs", key: "theme", value: "light")
        XCTAssertEqual(kv.get(namespace: "prefs", key: "theme"), "light")
    }

    func testDeleteRemovesValue() {
        kv.set(namespace: "prefs", key: "theme", value: "dark")
        kv.delete(namespace: "prefs", key: "theme")
        XCTAssertNil(kv.get(namespace: "prefs", key: "theme"))
    }

    // MARK: - Namespace isolation

    func testNamespacesAreIsolated() {
        kv.set(namespace: "a", key: "k", value: "from-a")
        kv.set(namespace: "b", key: "k", value: "from-b")
        XCTAssertEqual(kv.get(namespace: "a", key: "k"), "from-a")
        XCTAssertEqual(kv.get(namespace: "b", key: "k"), "from-b")
    }

    func testKeysReturnsNamespaceLocalKeys() {
        kv.set(namespace: "ns1", key: "alpha", value: "1")
        kv.set(namespace: "ns1", key: "beta", value: "2")
        kv.set(namespace: "ns2", key: "gamma", value: "3")
        let keys = Set(kv.keys(in: "ns1"))
        XCTAssertEqual(keys, ["alpha", "beta"], "keys must strip the namespace prefix")
    }

    func testAllReturnsNamespaceLocalDict() {
        kv.set(namespace: "ns", key: "k1", value: "v1")
        kv.set(namespace: "ns", key: "k2", value: "v2")
        let dict = kv.all(in: "ns")
        XCTAssertEqual(dict, ["k1": "v1", "k2": "v2"])
    }

    func testClearNamespaceRemovesOnlyThatNamespace() {
        kv.set(namespace: "keep", key: "k", value: "v")
        kv.set(namespace: "drop", key: "k", value: "v")
        kv.clearNamespace("drop")
        XCTAssertNil(kv.get(namespace: "drop", key: "k"))
        XCTAssertEqual(kv.get(namespace: "keep", key: "k"), "v")
    }

    // MARK: - Codable round-trip

    struct ExamplePref: Codable, Equatable {
        let name: String
        let count: Int
    }

    func testCodableRoundTrip() {
        let value = ExamplePref(name: "alice", count: 7)
        kv.setCodable(namespace: "prefs", key: "p", value: value)
        let reloaded = kv.getCodable(namespace: "prefs", key: "p", type: ExamplePref.self)
        XCTAssertEqual(reloaded, value)
    }

    func testCodableGetReturnsNilWhenAbsent() {
        XCTAssertNil(kv.getCodable(namespace: "prefs", key: "absent", type: ExamplePref.self))
    }

    func testCodableGetReturnsNilOnCorruptJSON() {
        kv.set(namespace: "prefs", key: "p", value: "{not valid json")
        XCTAssertNil(kv.getCodable(namespace: "prefs", key: "p", type: ExamplePref.self))
    }
}
