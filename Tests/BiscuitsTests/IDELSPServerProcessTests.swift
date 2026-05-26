import XCTest
@testable import Biscuits

/// Tests for `IDELSPServerProcess` — the actor that owns a single language
/// server subprocess. These tests deliberately do NOT spawn a real language
/// server. They exercise the public actor API surface in the states that
/// don't require a live `Process`:
///
///   * `request(method:params:timeout:)` without a started process throws
///     `serverNotAvailable` immediately (the `guard process != nil` gate).
///   * `notify(method:params:)` without a started process throws
///     `serverNotAvailable`.
///   * `performShutdown()` on a never-started process is a no-op (does not
///     throw, does not hang).
///   * `stop()` on a never-started process clears state cleanly (no pending
///     continuations to fail, no handles to drain).
///   * `request(...)` followed by a synchronous failure on a never-started
///     process surfaces the error to the caller (the recent rollback fix:
///     the continuation must resume even when the write step throws — here
///     the write step doesn't get a chance because the `guard process != nil`
///     trips first, but the early-return path through the same code branch
///     must still surface the error).
///   * Two concurrent `request(...)` calls against a never-started process
///     both return `serverNotAvailable` — the early-guard does not leak any
///     continuation into the pendingRequests table.
///
/// Why this slice and not more? `start(arguments:workingDirectory:)` builds a
/// real `Process`, wires `Pipe()`s and a `readabilityHandler`, calls
/// `try proc.run()` — there is no way to unit-test the success path of that
/// without an actual binary on the host. The race-fix (continuation registered
/// BEFORE `writeMessage`) and the rollback-on-write-failure paths are both
/// inside `request(...)` and only fire AFTER the `guard process != nil` check
/// passes, so they require a running subprocess. The integration-level coverage
/// for those fixes lives in the live LSP smoke tests (`./build.sh eval --filter lsp`)
/// per the test-strategy direction in the project guardrails ("Live LSP servers: use stubs").
final class IDELSPServerProcessTests: XCTestCase {

    // MARK: - Pre-start guard

    func testRequestWithoutStartThrowsServerNotAvailable() async {
        let proc = IDELSPServerProcess(language: "python", executable: "/usr/bin/false")
        do {
            _ = try await proc.request(method: "textDocument/hover", params: nil, timeout: 1)
            XCTFail("expected serverNotAvailable")
        } catch let error as LSPError {
            guard case .serverNotAvailable(let lang) = error else {
                return XCTFail("expected serverNotAvailable, got \(error)")
            }
            XCTAssertEqual(lang, "python")
        } catch {
            XCTFail("expected LSPError, got \(error)")
        }
    }

    func testNotifyWithoutStartThrowsServerNotAvailable() async {
        let proc = IDELSPServerProcess(language: "rust", executable: "/usr/bin/false")
        do {
            try await proc.notify(method: "textDocument/didOpen", params: nil)
            XCTFail("expected serverNotAvailable")
        } catch let error as LSPError {
            guard case .serverNotAvailable(let lang) = error else {
                return XCTFail("expected serverNotAvailable, got \(error)")
            }
            XCTAssertEqual(lang, "rust")
        } catch {
            XCTFail("expected LSPError, got \(error)")
        }
    }

    // MARK: - Concurrent guards must NOT leak continuations

    /// Two concurrent `request` calls against a never-started process should
    /// BOTH surface `serverNotAvailable`. If either ends up parked on a
    /// continuation (a regression of the rollback fix), the await would hang
    /// past the 1s timeout and trip the XCTest watchdog.
    func testConcurrentRequestsAgainstUnstartedAllFailFast() async {
        let proc = IDELSPServerProcess(language: "go", executable: "/usr/bin/false")
        async let a: LSPMessage = proc.request(method: "x", params: nil, timeout: 1)
        async let b: LSPMessage = proc.request(method: "y", params: nil, timeout: 1)

        var caughtA: Error?
        var caughtB: Error?
        do { _ = try await a; XCTFail("a should throw") } catch { caughtA = error }
        do { _ = try await b; XCTFail("b should throw") } catch { caughtB = error }
        XCTAssertNotNil(caughtA)
        XCTAssertNotNil(caughtB)
        if case .serverNotAvailable = caughtA as? LSPError {} else { XCTFail("a wrong error: \(String(describing: caughtA))") }
        if case .serverNotAvailable = caughtB as? LSPError {} else { XCTFail("b wrong error: \(String(describing: caughtB))") }
    }

    // MARK: - Shutdown / stop on a never-started process

    /// `performShutdown` is documented to no-op when `process == nil` rather
    /// than hang waiting for a response that will never arrive.
    func testPerformShutdownOnUnstartedProcessIsNoOp() async {
        let proc = IDELSPServerProcess(language: "swift", executable: "/usr/bin/false")
        // Whole call must complete; the test passes if we reach the next
        // assertion without timing out.
        await proc.performShutdown()
        let initialized = await proc.isInitialized
        XCTAssertFalse(initialized)
    }

    func testStopOnUnstartedProcessClearsState() async {
        let proc = IDELSPServerProcess(language: "typescript", executable: "/usr/bin/false")
        await proc.stop()
        let initialized = await proc.isInitialized
        XCTAssertFalse(initialized)
        // After stop, requests still go through the guard and fail fast.
        do {
            _ = try await proc.request(method: "x", params: nil, timeout: 1)
            XCTFail("expected serverNotAvailable after stop on unstarted")
        } catch let error as LSPError {
            guard case .serverNotAvailable = error else {
                return XCTFail("wrong error: \(error)")
            }
        } catch {
            XCTFail("expected LSPError")
        }
    }

    // MARK: - Initial identity

    func testInitialStateBeforeStart() async {
        let proc = IDELSPServerProcess(language: "java", executable: "/path/that/does/not/exist")
        let lang = await proc.language
        let exec = await proc.executable
        XCTAssertEqual(lang, "java")
        XCTAssertEqual(exec, "/path/that/does/not/exist")
        let initialized = await proc.isInitialized
        XCTAssertFalse(initialized)
    }

    // MARK: - Failed start cleans up

    /// `start(arguments:workingDirectory:)` rethrows `LSPError.serverCrashed`
    /// when `Process.run()` throws. Crucially, the recent fix ensures the
    /// stdout AsyncStream / processor task we wired up BEFORE calling `run()`
    /// are torn down so the actor isn't left with a dangling processor task
    /// staring at a dead pipe. After this throws, `isInitialized` must remain
    /// false and a subsequent `request(...)` must hit the `guard process != nil`
    /// path (i.e. throw serverNotAvailable, not crash).
    func testFailedStartLeavesProcessUnusable() async {
        let proc = IDELSPServerProcess(
            language: "python",
            executable: "/nonexistent/path/to/binary/at/all/here"
        )
        do {
            try await proc.start(arguments: [], workingDirectory: nil)
            XCTFail("expected start to throw — binary does not exist")
        } catch let error as LSPError {
            guard case .serverCrashed = error else {
                return XCTFail("wrong error: \(error)")
            }
        } catch {
            XCTFail("expected LSPError")
        }
        // After the failed start, requests must still fast-fail through the
        // guard; if the failed-start cleanup left `process` non-nil, we'd
        // hang on a write to a closed pipe.
        do {
            _ = try await proc.request(method: "x", params: nil, timeout: 1)
            XCTFail("expected serverNotAvailable after failed start")
        } catch let error as LSPError {
            guard case .serverNotAvailable = error else {
                return XCTFail("wrong error after failed start: \(error)")
            }
        } catch {
            XCTFail("expected LSPError")
        }
    }
}
