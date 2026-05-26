import XCTest
@testable import Biscuits

/// Tests for IDEDiagnosticsCache — snapshot semantics + cross-subscriber
/// fanout.
final class IDEDiagnosticsCacheTests: XCTestCase {

    func testSnapshotReturnsEmptyForUnknownURI() async {
        let cache = IDEDiagnosticsCache()
        let diags = await cache.snapshot(for: "file:///absent")
        XCTAssertTrue(diags.isEmpty)
    }

    func testPublishStoresLatestSnapshot() async {
        let cache = IDEDiagnosticsCache()
        let uri = "file:///tmp/a.py"
        let diagnostic = LSPDiagnostic(
            range: LSPRange(start: LSPPosition(line: 0, character: 0),
                            end: LSPPosition(line: 0, character: 5)),
            severity: .error,
            source: "pyright",
            message: "undefined",
            code: nil
        )
        await cache.publish(uri: uri, diagnostics: [diagnostic])

        let snapshot = await cache.snapshot(for: uri)
        XCTAssertEqual(snapshot.count, 1)
        XCTAssertEqual(snapshot.first?.message, "undefined")
    }

    func testPublishReplacesPrevious() async {
        let cache = IDEDiagnosticsCache()
        let uri = "file:///tmp/a.py"

        await cache.publish(uri: uri, diagnostics: [sampleError(line: 1)])
        await cache.publish(uri: uri, diagnostics: [sampleError(line: 5),
                                                    sampleError(line: 10)])

        let snapshot = await cache.snapshot(for: uri)
        // Replacement must be whole-list — the line-1 diagnostic from the
        // first publish is gone, replaced by the two from the second.
        XCTAssertEqual(snapshot.count, 2)
        XCTAssertTrue(snapshot.allSatisfy { $0.range.start.line != 0 })
    }

    func testClearRemovesSnapshot() async {
        let cache = IDEDiagnosticsCache()
        let uri = "file:///tmp/a.py"
        await cache.publish(uri: uri, diagnostics: [sampleError(line: 1)])
        await cache.clear(uri: uri)
        let snapshot = await cache.snapshot(for: uri)
        XCTAssertTrue(snapshot.isEmpty)
    }

    func testAllSnapshotsSortedByURI() async {
        let cache = IDEDiagnosticsCache()
        await cache.publish(uri: "file:///z.py", diagnostics: [sampleError(line: 1)])
        await cache.publish(uri: "file:///a.py", diagnostics: [sampleError(line: 1)])
        await cache.publish(uri: "file:///m.py", diagnostics: [sampleError(line: 1)])

        let all = await cache.allSnapshots()
        XCTAssertEqual(all.map(\.uri), ["file:///a.py", "file:///m.py", "file:///z.py"])
    }

    // MARK: - Helpers

    private func sampleError(line: Int) -> LSPDiagnostic {
        LSPDiagnostic(
            range: LSPRange(start: LSPPosition(line: line, character: 0),
                            end: LSPPosition(line: line, character: 1)),
            severity: .error,
            source: "test",
            message: "err line \(line)",
            code: nil
        )
    }
}
