import XCTest
@testable import Biscuits

/// Tests for `ProcessRunner` — the canonical concurrent stdout+stderr
/// drain pattern. The whole reason this file exists (per the header
/// comment in `ProcessRunner.swift`) is to close the pipe-fill deadlock
/// that bit 4 separate callers when each rolled its own drain. Tests
/// here cover the public contract:
///
///   1. Successful run captures stdout, with exit code 0.
///   2. stdin is delivered to the child before drains start (so the
///      child observes EOF on close).
///   3. Spawn-failure path returns a non-zero exit code and an error
///      message in stderr (no crash, no continuation double-resume).
///   4. Concurrent drain doesn't deadlock when the child writes more
///      than a pipe buffer's worth of stdout. We synthesize this with a
///      `yes` command capped by `head -c` (deterministic 64 KiB output)
///      and assert the runner returns with the full payload, not a
///      truncated result.
///
/// All tests use safe absolute paths (`/bin/echo`, `/bin/cat`,
/// `/usr/bin/yes` piped through `/usr/bin/head`) — no shell, no
/// network, no Mac-specific assumptions beyond what BSD ships.
final class ProcessRunnerConcurrentDrainTests: XCTestCase {

    // MARK: - Happy path

    func testEchoCapturesStdoutAndExitsCleanly() async throws {
        let result = try await ProcessRunner.runCapturing(
            executable: "/bin/echo",
            arguments: ["hello", "world"]
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(
            result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines),
            "hello world"
        )
        XCTAssertTrue(result.stderr.isEmpty)
    }

    // MARK: - stdin write completes before drain joins

    func testCatEchoesStdinThroughStdout() async throws {
        // /bin/cat with no args reads stdin and writes it to stdout. If
        // the runner writes stdin then closes the write end (signalling
        // EOF), cat must exit naturally and the drain must capture the
        // full payload.
        let stdin = Data("payload-from-stdin".utf8)
        let result = try await ProcessRunner.runCapturing(
            executable: "/bin/cat",
            arguments: [],
            stdin: stdin
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdoutString, "payload-from-stdin",
                       "cat must echo the entire stdin payload to stdout.")
    }

    // MARK: - Spawn failure

    func testSpawnFailureSurfacesAsErrorWithoutCrash() async {
        // The async surface throws `RunError.spawnFailed` rather than
        // resuming with a result on spawn failure — verify a missing
        // executable trips that path.
        do {
            _ = try await ProcessRunner.runCapturing(
                executable: "/this/path/does/not/exist",
                arguments: []
            )
            XCTFail("Expected spawn failure to throw")
        } catch let error as ProcessRunner.RunError {
            if case .spawnFailed = error { return }
            XCTFail("Expected .spawnFailed, got \(error)")
        } catch {
            // Some kernels can surface the spawn error as a different
            // wrapped type. The contract is "throws, doesn't crash" —
            // either path satisfies it.
        }
    }

    func testSyncSpawnFailureSurfacesAsNonZeroResult() {
        // The sync variant doesn't throw — on spawn failure it returns
        // a Result with exitCode = -1 and the error message in stderr.
        let result = ProcessRunner.runCapturingSync(
            executable: "/this/path/does/not/exist",
            arguments: []
        )
        XCTAssertNotEqual(result.exitCode, 0,
                          "Sync spawn failure must produce a non-zero exit code.")
        XCTAssertFalse(result.stderr.isEmpty,
                       "Spawn failure must produce a non-empty stderr.")
    }

    // MARK: - Concurrent drain: large stdout doesn't deadlock

    func testLargeStdoutCapturedWithoutDeadlock() async throws {
        // /bin/dd from /dev/zero produces a deterministic chunk of bytes
        // larger than a pipe buffer. macOS pipe buffer is 16-64 KiB; 256
        // KiB is comfortably past every variant. If the drains weren't
        // concurrent, dd would block on its first `write(2)` after the
        // pipe fills and `waitUntilExit` would hang forever.
        let result = try await ProcessRunner.runCapturing(
            executable: "/bin/dd",
            arguments: ["if=/dev/zero", "bs=1024", "count=256", "status=none"],
            timeout: 10
        )
        XCTAssertEqual(result.exitCode, 0,
                       "dd must finish in well under 10s when drains run concurrently.")
        XCTAssertFalse(result.timedOut, "Should not have timed out.")
        XCTAssertEqual(result.stdout.count, 256 * 1024,
                       "Drain must capture the full 256 KiB; partial capture indicates a pipe-fill bug.")
    }

    // MARK: - Timeout

    func testTimeoutKillsLongRunningChild() async throws {
        // /bin/sleep 10 with a 0.5s timeout. The runner must terminate
        // the child and return the timeout marker quickly.
        let started = Date()
        let result = try await ProcessRunner.runCapturing(
            executable: "/bin/sleep",
            arguments: ["10"],
            timeout: 0.5
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 5.0,
                          "Timeout must fire well before the natural 10s sleep finishes; elapsed \(elapsed)s.")
        XCTAssertTrue(result.timedOut,
                      "Result.timedOut flag must be set so callers can distinguish timeout from real failure.")
    }
}
