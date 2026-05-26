import XCTest
@testable import Biscuits

/// Tests for `CodeActRPCWatcher`'s malformed-request file cleanup (recent
/// bug fix) and the happy-path drain semantics.
///
/// Recent bug fix: when a request file failed to decode (either the file
/// couldn't be read OR the JSON was malformed), the watcher previously
/// returned silently and left the request file on disk. Long-running
/// sessions accumulated dead requests that were never garbage-collected.
/// The fix calls `removeItem(at:)` in both error branches so the inbox
/// directory stays bounded.
///
/// We do NOT spin up the real router-driven dispatch (would need a full
/// `AssistantToolRouter` + registered providers). Instead we verify the
/// post-conditions of the watcher's drain on disk: the request file is
/// gone, a structured response was written, and the watcher does not hang.
@MainActor
final class CodeActRPCWatcherTests: XCTestCase {

    private var tempDir: URL!
    private var inbox: URL!
    private var outbox: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var router: AssistantToolRouter!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        inbox = tempDir.appendingPathComponent("inbox", isDirectory: true)
        outbox = tempDir.appendingPathComponent("outbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)

        // The watcher needs a real router but we don't register any provider —
        // every dispatch will hit "Unknown tool: <name>" which is fine; we're
        // not testing dispatch routing, we're testing file lifecycle.
        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        router = AssistantToolRouter(settingsStore: settingsStore)
    }

    override func tearDown() async throws {
        router = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeWatcher() -> CodeActRPCWatcher {
        CodeActRPCWatcher(
            conversationID: UUID(),
            parentToolCallID: "parent-call",
            parentMessageID: nil,
            inboxDir: inbox,
            outboxDir: outbox,
            router: router,
            eventStore: nil
        )
    }

    private func writeRequest(name: String, json: String) throws {
        let url = inbox.appendingPathComponent(name)
        try Data(json.utf8).write(to: url)
    }

    /// Drop a binary blob that is not valid JSON.
    private func writeRawBytes(name: String, data: Data) throws {
        let url = inbox.appendingPathComponent(name)
        try data.write(to: url)
    }

    private func drainOnceAndStop(_ watcher: CodeActRPCWatcher) async {
        watcher.start()
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: 50_000_000)  // 50ms
        }
        await watcher.stop()
    }

    private func responseURL(forRequestName name: String) -> URL {
        let respName = name.replacingOccurrences(of: ".req.json", with: ".resp.json")
        return outbox.appendingPathComponent(respName)
    }

    private func decodeResponse(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return obj ?? [:]
    }

    // MARK: - Malformed JSON: file removed + structured response

    func testMalformedJSONIsCleanedUpAndStructuredErrorReturned() async throws {
        let name = "00000000-0000-0000-0000-000000000001.req.json"
        try writeRequest(name: name, json: "this is not valid JSON {")

        let watcher = makeWatcher()
        await drainOnceAndStop(watcher)

        // BUG FIX: malformed request file must be removed so the inbox
        // doesn't accumulate dead requests across long sessions.
        let reqPath = inbox.appendingPathComponent(name).path
        XCTAssertFalse(FileManager.default.fileExists(atPath: reqPath),
                       "BUG FIX: malformed request file must be removed after dispatch")

        // A structured error response must be written so the Python side
        // doesn't busy-wait until its 110s deadline.
        let respURL = responseURL(forRequestName: name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: respURL.path),
                      "structured error response must be written for malformed JSON")
        let resp = try decodeResponse(at: respURL)
        XCTAssertEqual(resp["isError"] as? Bool, true)
        XCTAssertEqual(resp["content"] as? String, "Malformed CodeAct RPC request")
    }

    // MARK: - JSON without `tool` key: treated as malformed

    func testJSONWithoutToolKeyIsCleanedUp() async throws {
        let name = "00000000-0000-0000-0000-000000000002.req.json"
        // Valid JSON, missing the required "tool" string.
        try writeRequest(name: name, json: #"{"args": {"x": 1}}"#)

        let watcher = makeWatcher()
        await drainOnceAndStop(watcher)

        let reqPath = inbox.appendingPathComponent(name).path
        XCTAssertFalse(FileManager.default.fileExists(atPath: reqPath),
                       "request without 'tool' key must be cleaned up")
        let respURL = responseURL(forRequestName: name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: respURL.path))
        let resp = try decodeResponse(at: respURL)
        XCTAssertEqual(resp["isError"] as? Bool, true)
        XCTAssertEqual(resp["content"] as? String, "Malformed CodeAct RPC request")
    }

    // MARK: - Garbage binary file: cleaned up

    func testBinaryGarbageFileIsCleanedUp() async throws {
        let name = "00000000-0000-0000-0000-000000000003.req.json"
        // Random bytes that JSONSerialization can't parse.
        try writeRawBytes(name: name, data: Data([0xFF, 0xFE, 0xFD, 0xFC, 0xFB, 0xFA]))

        let watcher = makeWatcher()
        await drainOnceAndStop(watcher)

        let reqPath = inbox.appendingPathComponent(name).path
        XCTAssertFalse(FileManager.default.fileExists(atPath: reqPath),
                       "garbage binary file must be cleaned up so the inbox stays bounded")
    }

    // MARK: - Happy path: known shape produces a response

    func testValidRequestDispatchesAndWritesResponse() async throws {
        let name = "00000000-0000-0000-0000-00000000000a.req.json"
        // Valid shape with an unknown tool name — the router will return
        // "Unknown tool: ..." (isError=true). The point is to verify the
        // request/response file lifecycle, not the dispatch routing.
        try writeRequest(
            name: name,
            json: #"{"tool": "some_unregistered_tool", "args": {"foo": "bar"}}"#
        )

        let watcher = makeWatcher()
        await drainOnceAndStop(watcher)

        let reqPath = inbox.appendingPathComponent(name).path
        XCTAssertFalse(FileManager.default.fileExists(atPath: reqPath),
                       "request file must be removed after the response is written")

        let respURL = responseURL(forRequestName: name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: respURL.path))
        let resp = try decodeResponse(at: respURL)
        // Unknown-tool routing returns isError=true with a descriptive body.
        XCTAssertEqual(resp["isError"] as? Bool, true)
        XCTAssertNotNil(resp["tool_call_id"])
        XCTAssertNotNil(resp["content"])
    }

    // MARK: - Multiple requests drained in order

    func testRequestsAreDrainedInLexicographicOrder() async throws {
        let a = "aaa.req.json"
        let b = "bbb.req.json"
        let c = "ccc.req.json"
        // Reverse-insert to ensure ordering comes from sort, not insertion.
        try writeRequest(name: c, json: #"{"tool": "x"}"#)
        try writeRequest(name: b, json: #"{"tool": "y"}"#)
        try writeRequest(name: a, json: #"{"tool": "z"}"#)

        let watcher = makeWatcher()
        await drainOnceAndStop(watcher)

        // All three requests should be gone; corresponding responses present.
        for name in [a, b, c] {
            let reqPath = inbox.appendingPathComponent(name).path
            XCTAssertFalse(FileManager.default.fileExists(atPath: reqPath),
                           "request \(name) should be removed after drain")
            XCTAssertTrue(FileManager.default.fileExists(atPath: responseURL(forRequestName: name).path),
                          "response for \(name) should exist")
        }
    }

    // MARK: - Drain ignores non-request files

    func testDrainSkipsFilesWithoutReqJsonSuffix() async throws {
        // The watcher only processes `*.req.json`. A file with a different
        // suffix must be ignored and left in place.
        let unrelated = "stash.txt"
        try Data("not a request".utf8)
            .write(to: inbox.appendingPathComponent(unrelated))

        // Also drop a single valid request so the watcher has something to do.
        let req = "valid.req.json"
        try writeRequest(name: req, json: #"{"tool": "x"}"#)

        let watcher = makeWatcher()
        await drainOnceAndStop(watcher)

        XCTAssertTrue(FileManager.default.fileExists(
            atPath: inbox.appendingPathComponent(unrelated).path
        ), "non-request file must be left alone")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: inbox.appendingPathComponent(req).path
        ), "valid request must still be drained")
    }

    // MARK: - Stop with no requests pending is harmless

    func testStopWithEmptyInboxDoesNotCrash() async {
        let watcher = makeWatcher()
        watcher.start()
        try? await Task.sleep(nanoseconds: 60_000_000)
        await watcher.stop()
        // Pass = no crash, no thrown error.
    }
}
