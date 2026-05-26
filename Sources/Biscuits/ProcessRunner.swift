// ProcessRunner.swift — Canonical run-and-capture utility for one-shot
// subprocess invocations.
// Location: Sources/Biscuits/v2/
//
// WHY THIS EXISTS
// ---------------
// We've now closed the same pipe-drain deadlock four separate times across
// fixes #92 (PluginExecutor), #128 (IDELSPServerRegistry), #139 (EmailTool
// curl stdout), and #141 (DaemonControl.launchctl). The defect is identical
// every time: a caller assigns a Pipe to a Process, calls `waitUntilExit()`,
// then reads the pipe at the end. macOS pipe buffers are 16-64 KB; once a
// chatty child fills the buffer, its next `write(2)` blocks, and the parent
// hangs forever in `waitUntilExit()` waiting for an exit that can't happen.
//
// Every fix re-implemented the same drain pattern from scratch — slightly
// differently each time. This file is the single canonical implementation
// every one-shot subprocess caller should route through. The Tier 1-4 tool
// helpers (DockerTool, SSHTool, FFMpegTool, PackageManagerTool, GitForgeAPITool,
// ShortcutsTool) all hand-roll their own version using `_ProcessIOBox` +
// `_OnceFlag` from `SSHTool.swift` — they're correct but duplicated.
//
// THE CONTRACT
// ------------
// 1. Both stdout AND stderr are drained on background queues started BEFORE
//    `process.run()`. The drains read to EOF; they don't trim, parse, or
//    interpret bytes.
// 2. `waitUntilExit()` is bounded — it never waits longer than a child that's
//    actively making progress would (because we're draining concurrently).
// 3. Optional timeout: if the child exceeds `timeout`, it's `terminate()`d
//    and the call returns with `exitCode = -SIGTERM` plus whatever output the
//    drains captured before the kill.
// 4. Optional stdin: if provided, written and closed before the drains begin
//    so the child sees EOF when it tries to read past the buffer.
// 5. No actor/main-thread coupling. The synchronous variant blocks the calling
//    thread and is safe to call from a non-main thread (most static helpers
//    qualify). The async variant suspends the calling Task without binding to
//    any actor — `withCheckedThrowingContinuation` resumes from a background
//    queue.
//
// WHAT THIS DOES NOT REPLACE
// --------------------------
// - Long-lived children with bidirectional JSON-RPC (PluginExecutor's MCP
//   sessions, IDELSPServerProcess language servers). Those need streaming
//   stdout parsers + persistent stdin pipes — fundamentally different model.
// - The legacy `AgentOSShell.exec` path which runs through the seatbelt
//   sandbox profile — that has its own SBPL wrap and shadow-mode check.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum ProcessRunner {

    // MARK: - Public types

    /// Outcome of a one-shot subprocess invocation. `stdout` and `stderr` are
    /// the FULL captured byte streams — neither is trimmed. Callers that want
    /// trimmed strings should `.trimmingCharacters(in: .whitespacesAndNewlines)`
    /// the converted strings explicitly.
    struct Result {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        /// True when the timeout fired and the child was `terminate()`d. In
        /// that case `exitCode` reflects the POSIX terminate signal (typically
        /// `-SIGTERM`) rather than a real exit value — callers that care
        /// about distinguishing kill-by-timeout from real failure should
        /// branch on this flag.
        let timedOut: Bool

        /// Convenience accessors that decode bytes as UTF-8. Invalid UTF-8 is
        /// replaced with U+FFFD — appropriate for human-readable shell output;
        /// callers handling binary stdout (rare for run-and-capture) must use
        /// the raw `.stdout` / `.stderr` Data.
        var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
        var stderrString: String { String(decoding: stderr, as: UTF8.self) }
    }

    /// Errors emitted by the runner itself — distinct from a non-zero exit
    /// of the child, which is reported via `Result.exitCode`.
    enum RunError: Error, LocalizedError {
        case spawnFailed(underlying: Error)
        case stdinWriteFailed(underlying: Error)
        var errorDescription: String? {
            switch self {
            case .spawnFailed(let err):
                return "Failed to spawn subprocess: \(err.localizedDescription)"
            case .stdinWriteFailed(let err):
                return "Failed to write stdin: \(err.localizedDescription)"
            }
        }
    }

    // MARK: - Configuration

    /// What to do with the child if it runs longer than this. `nil` means no
    /// timeout — the runner waits forever. The default is generous because
    /// most callers either know their child finishes fast (xcrun, launchctl)
    /// or have their own bounded LLM-facing timeout layered above.
    typealias Timeout = TimeInterval

    // MARK: - Async run-and-capture
    //
    // The async variant is the right fit for tool providers (Tier 1-4 tools,
    // any AgentToolProvider). It suspends the calling Task without binding to
    // any actor — the continuation is resumed from a background queue.
    //
    // Compared to the legacy hand-rolled patterns in DockerTool/SSHTool, this
    // version unifies:
    //   - exactly-once continuation resume (via OnceFlag)
    //   - concurrent stdout+stderr drain (via DispatchGroup + IOBox)
    //   - timeout-driven terminate that races the natural-exit path
    //   - stdin write completed before drain begins so the child sees EOF
    //   - resilience to spawn failure (no leaked drain queues)

    /// Run a process to completion, capturing stdout and stderr.
    ///
    /// - Parameters:
    ///   - executable: Absolute path to the binary to run.
    ///   - arguments: argv excluding `argv[0]` (Process supplies that).
    ///   - environment: Optional environment override. `nil` = inherit parent.
    ///   - currentDirectory: Optional working directory.
    ///   - stdin: Optional bytes to write to the child's stdin. Will be written
    ///       and the write end closed before the drains begin.
    ///   - timeout: Optional wall-clock cap. On elapse the child is
    ///       `terminate()`d; the runner still returns whatever the drains
    ///       captured.
    /// - Returns: `Result` describing the exit and captured streams.
    static func runCapturing(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil,
        stdin: Data? = nil,
        timeout: Timeout? = nil
    ) async throws -> Result {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Result, Error>) in
            let resumed = OnceFlag()
            do {
                try _runOnBackgroundQueue(
                    executable: executable,
                    arguments: arguments,
                    environment: environment,
                    currentDirectory: currentDirectory,
                    stdin: stdin,
                    timeout: timeout
                ) { result in
                    if resumed.setIfUnset() {
                        cont.resume(returning: result)
                    }
                } onSpawnFailure: { error in
                    if resumed.setIfUnset() {
                        cont.resume(throwing: RunError.spawnFailed(underlying: error))
                    }
                }
            } catch {
                if resumed.setIfUnset() {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Synchronous run-and-capture
    //
    // The sync variant is for callers where async is awkward — static helpers
    // in DaemonControl / IDELSPServerRegistry, command-line subcommands, eval
    // harness fixtures, etc. It blocks the calling thread until the child
    // exits or the timeout fires.
    //
    // SAFETY: never call this from MainActor on the GUI process. Use the
    // async variant from any UI-facing path. The daemon's launchctl wrapper
    // is the canonical legitimate sync caller — it runs on a per-connection
    // background thread and the launchctl invocation is bounded.

    /// Run a process synchronously, capturing stdout and stderr. Blocks the
    /// calling thread.
    @discardableResult
    static func runCapturingSync(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil,
        stdin: Data? = nil,
        timeout: Timeout? = nil
    ) -> Result {
        // MEDIUM fix (M7, 2026-05-18 core-services audit): hard-fail if a
        // caller invokes this from the main thread. The doc comment above
        // says "never call this from MainActor on the GUI process," but a
        // polite comment is not a guardrail — a future maintainer wiring
        // this to a SwiftUI action handler would deadlock the entire UI
        // thread on `semaphore.wait()`. The precondition surfaces that
        // landmine immediately. The async variant exists for any UI-facing
        // path.
        precondition(
            !Thread.isMainThread,
            "ProcessRunner.runCapturingSync must not be called on the main thread — use runCapturing() async instead"
        )
        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = ResultBox()

        do {
            try _runOnBackgroundQueue(
                executable: executable,
                arguments: arguments,
                environment: environment,
                currentDirectory: currentDirectory,
                stdin: stdin,
                timeout: timeout
            ) { result in
                resultBox.set(result)
                semaphore.signal()
            } onSpawnFailure: { error in
                resultBox.set(Result(
                    exitCode: -1,
                    stdout: Data(),
                    stderr: Data(error.localizedDescription.utf8),
                    timedOut: false
                ))
                semaphore.signal()
            }
        } catch {
            return Result(
                exitCode: -1,
                stdout: Data(),
                stderr: Data(error.localizedDescription.utf8),
                timedOut: false
            )
        }

        semaphore.wait()
        return resultBox.value ?? Result(
            exitCode: -1,
            stdout: Data(),
            stderr: Data(),
            timedOut: false
        )
    }

    // MARK: - Internal: shared spawn-and-drain implementation
    //
    // Both public entry points funnel here. The completion is invoked exactly
    // once on a background queue with the captured Result; the spawnFailure
    // closure is invoked instead if `process.run()` itself throws.

    private static func _runOnBackgroundQueue(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        currentDirectory: URL?,
        stdin: Data?,
        timeout: Timeout?,
        onCompletion: @escaping (Result) -> Void,
        onSpawnFailure: @escaping (Error) -> Void
    ) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let environment { proc.environment = environment }
        if let currentDirectory { proc.currentDirectoryURL = currentDirectory }

        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe: Pipe? = (stdin != nil) ? Pipe() : nil
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        if let inPipe { proc.standardInput = inPipe }

        // Concurrent drains. Each runs on its own queue, NSLock-guarded box
        // for the captured bytes. Drain-to-EOF is fine because we're calling
        // it on a queue that will not block any caller — the Process's pipes
        // close on exit and EOF naturally arrives.
        let ioBox = IOBox()
        let drainQueue = DispatchQueue(
            label: "ProcessRunner.drain",
            attributes: .concurrent
        )
        let drainGroup = DispatchGroup()

        drainGroup.enter()
        drainQueue.async {
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            ioBox.setStdout(data)
            drainGroup.leave()
        }
        drainGroup.enter()
        drainQueue.async {
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            ioBox.setStderr(data)
            drainGroup.leave()
        }

        // Timeout watchdog. If the child runs longer than `timeout`, terminate
        // it. The drains stay in flight — they'll see EOF when the kernel
        // closes the pipe ends after the kill, then deliver the captured bytes
        // to the completion. The `timedOut` flag travels with the Result so
        // callers can distinguish a kill-by-timeout from a real failure.
        let timedOut = AtomicFlag()
        let timeoutWorkItem: DispatchWorkItem? = timeout.map { t in
            let item = DispatchWorkItem { [weak proc] in
                guard let proc, proc.isRunning else { return }
                timedOut.set()
                proc.terminate()
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + t,
                execute: item
            )
            return item
        }

        // Termination handler: fires exactly once per Process. Wait for the
        // drains to finish (they will — EOF arrives after exit) then deliver
        // the result. Cancel the timeout watchdog if it's still pending.
        proc.terminationHandler = { p in
            timeoutWorkItem?.cancel()
            drainGroup.notify(queue: drainQueue) {
                let result = Result(
                    exitCode: p.terminationStatus,
                    stdout: ioBox.stdout,
                    stderr: ioBox.stderr,
                    timedOut: timedOut.value
                )
                onCompletion(result)
            }
        }

        // Spawn. If this throws, the drains are still pending on the queue —
        // close the pipe write ends so they hit EOF and unwind cleanly.
        do {
            try proc.run()
        } catch {
            // Close the write ends so the drains see EOF.
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            try? inPipe?.fileHandleForWriting.close()
            // Wait for the drains to unwind so we don't leak the queues.
            drainGroup.wait()
            timeoutWorkItem?.cancel()
            onSpawnFailure(error)
            return
        }

        // Stdin write — done AFTER spawn so the child has a stdin to read from,
        // but BEFORE we wait for completion. Closing the write end signals EOF.
        if let inPipe, let stdinData = stdin {
            let writeHandle = inPipe.fileHandleForWriting
            do {
                if #available(macOS 10.15.4, *) {
                    try writeHandle.write(contentsOf: stdinData)
                } else {
                    writeHandle.write(stdinData)
                }
            } catch {
                // The child's already running; let it observe EOF on stdin.
                BiscuitsLog.assistant.warning(
                    "ProcessRunner stdin write failed: \(error.localizedDescription)"
                )
            }
            try? writeHandle.close()
        }
    }
}

// MARK: - Internal helpers
//
// These are file-local copies of the patterns previously hand-rolled in
// SSHTool.swift (`_ProcessIOBox` + `_OnceFlag`). Same construction; named
// without the leading underscore because they're project-level utilities now,
// not private to one file.

/// NSLock-guarded box for accumulating captured pipe bytes from two drain
/// queues. Read once after the drain group joins.
// MARK: - Concurrency
// `@unchecked Sendable` is correct because every mutable field is read and
// written exclusively inside `lock`-guarded blocks. The two drain queues
// each call `setStdout`/`setStderr` exactly once at EOF; readers acquire
// the same lock before touching the captured bytes.
private final class IOBox: @unchecked Sendable {
    private var _stdout = Data()
    private var _stderr = Data()
    private let lock = NSLock()
    func setStdout(_ d: Data) { lock.lock(); _stdout = d; lock.unlock() }
    func setStderr(_ d: Data) { lock.lock(); _stderr = d; lock.unlock() }
    var stdout: Data { lock.lock(); defer { lock.unlock() }; return _stdout }
    var stderr: Data { lock.lock(); defer { lock.unlock() }; return _stderr }
}

/// One-shot latch so `terminationHandler` and the spawn-failure path cannot
/// both deliver a completion (which would double-resume a continuation).
// MARK: - Concurrency
// `@unchecked Sendable` is correct because the single mutable field is
// updated only inside `setIfUnset` under `lock`. The fail-fast nature of
// the latch means subsequent calls return false and never mutate.
private final class OnceFlag: @unchecked Sendable {
    private var fired = false
    private let lock = NSLock()
    func setIfUnset() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

/// Like `OnceFlag` but stores a bool value rather than firing once. Used by
/// the timeout watchdog so the completion can stamp `timedOut` on the Result.
// MARK: - Concurrency — `@unchecked Sendable` justification matches OnceFlag.
private final class AtomicFlag: @unchecked Sendable {
    private var _value = false
    private let lock = NSLock()
    func set() { lock.lock(); _value = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return _value }
}

/// Thread-safe holder for the completion's Result so the synchronous variant
/// can hand the value back to the calling thread after `semaphore.wait()`.
// MARK: - Concurrency — single set, single read; lock-guarded.
private final class ResultBox: @unchecked Sendable {
    private var _value: ProcessRunner.Result?
    private let lock = NSLock()
    func set(_ v: ProcessRunner.Result) { lock.lock(); _value = v; lock.unlock() }
    var value: ProcessRunner.Result? { lock.lock(); defer { lock.unlock() }; return _value }
}
