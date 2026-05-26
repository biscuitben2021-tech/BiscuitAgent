import XCTest
import BiscuitsEvals
@testable import Biscuits

/// Tests for `EvalCaseSource` — the loader / writer that finds eval cases on
/// disk and persists `EvalSuiteReport` JSON next to its peers. We do not
/// touch the real Application Support results dir; we only assert behaviour
/// against types and round-trip JSON shapes.
final class EvalCaseSourceTests: XCTestCase {

    // MARK: - resultsDirectory

    func testResultsDirectoryIsCreatedAndWritable() {
        // The directory is materialised by the call. We don't care WHERE it
        // lives (depends on AgentOSPaths configuration state) — only that
        // it's an existing writable folder.
        let url = EvalCaseSource.resultsDirectory()
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
                       "resultsDirectory must materialise the folder before returning")
        XCTAssertTrue(isDir.boolValue, "resultsDirectory must return a directory")

        // Round-trip a sentinel write to confirm it's writable.
        let probe = url.appendingPathComponent(".evalcase-source-probe-\(UUID().uuidString)")
        XCTAssertNoThrow(try Data("ok".utf8).write(to: probe))
        try? FileManager.default.removeItem(at: probe)
    }

    // MARK: - saveReport

    func testSaveReportPersistsJSONAndReturnsURL() throws {
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        let finished = started.addingTimeInterval(12)
        let result = EvalResult(
            caseName: "case-1",
            category: "tool-selection",
            passed: true,
            failures: [],
            capture: EvalRunCapture(
                toolSequence: ["files_read"],
                finalAssistantText: "done",
                durationSeconds: 1.2,
                loopCount: 1,
                tokensUsed: 200
            )
        )
        let report = EvalSuiteReport(
            startedAt: started,
            finishedAt: finished,
            modelName: "test/model",   // intentional slash to exercise the filename safe-rename
            providerName: "test-provider",
            results: [result]
        )

        guard let url = EvalCaseSource.saveReport(report) else {
            return XCTFail("saveReport returned nil")
        }
        addTeardownBlock { [url] in
            try? FileManager.default.removeItem(at: url)
        }

        // The filename's model component must not contain the slash that we
        // fed in — it'd otherwise create a phantom subdirectory and break
        // the per-day report listing.
        XCTAssertFalse(url.lastPathComponent.contains("/"))
        // Reload and verify the encoded report decodes back to the original.
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(EvalSuiteReport.self, from: data)
        XCTAssertEqual(decoded.modelName, report.modelName)
        XCTAssertEqual(decoded.providerName, report.providerName)
        XCTAssertEqual(decoded.results.count, report.results.count)
        XCTAssertEqual(decoded.results.first?.caseName, "case-1")
        XCTAssertEqual(decoded.results.first?.capture.toolSequence, ["files_read"])
    }
}
