// AgentOSShell.swift — Runs shell commands for AgentOS inside a sandbox-exec
// profile. Replaces LinuxBridge's serial-console transport with a plain
// Process() on the host Mac, wrapped by `/usr/bin/sandbox-exec -f <profile>`.
// Location: Sources/Biscuits/v2/
//
// Actor-isolated so concurrent callers serialize through one instance —
// matches the one-command-at-a-time model LinuxBridge exposed.
//
// Plan Mode (post-2026-04 rebrand)
// --------------------------------
// `AgentOSShell.exec` and every other I/O entry point execute for real.
// Plan Mode is now a UI visualization layer that produces a phase-by-phase
// plan card BEFORE tools fire — it does NOT short-circuit the executor.
// Pre-rebrand, this file held a `[SHADOW] would have run` synthetic
// response and an `AgentOSShellShadowFlag` global to mirror the toggle;
// both have been removed.

import Foundation

// POSIX API brought in via Darwin.
#if canImport(Darwin)
import Darwin
#endif

actor AgentOSShell {
    struct Result {
        let stdout: String
        let exitCode: Int32
    }

    /// Execute a single `/bin/zsh -c <command>` inside the sandbox profile.
    /// Output is stdout + stderr merged and truncated at 1 MB (matching the
    /// Linux bridge's behaviour of serial-console framed output).
    func exec(
        _ command: String,
        timeout: TimeInterval,
        extraEnvironment: [String: String] = [:]
    ) async -> Result {
        // CRITICAL fix (C5, 2026-05-18 core-services audit): the SBPL
        // profile is the load-bearing security boundary for every command
        // we run. A profile-write failure means `sandbox-exec -f <profile>`
        // will read a stale profile, refuse to start, or (worst case)
        // silently fall back to a less-restrictive mode on future macOS.
        // The previous `exitCode = -1` with the error text inlined into
        // `stdout` taught the LLM to "work around" the failure with
        // alternative shell invocations that might bypass the wrapper. Log
        // it as a security event and return an unambiguous shell exit code
        // (-127 / "command not found") so callers can branch on the hard
        // failure instead of trying to parse stdout.
        // BUG FIX (CRITICAL): the previous `-f <path>` approach read the
        // SBPL profile from a file inside the sandbox's writable area,
        // creating a TOCTOU window where a concurrent agent shell could
        // overwrite the profile between ensureProfileWritten() and the
        // kernel's read inside sandbox-exec. Pass the profile inline via
        // `-p <text>` so the profile is in argv and not subject to
        // file-based races. The on-disk write is kept for diagnostics
        // but is no longer the load-bearing path.
        let profileText = AgentOSSandbox.buildProfile(rootPath: AgentOSPaths.root.path)
        // Still write to disk for diagnostic inspection, but don't
        // gate on it — the inline `-p` path is authoritative.
        try? AgentOSSandbox.ensureProfileWritten()

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        task.arguments = [
            "-p", profileText,
            "/bin/zsh", "-c", command
        ]
        task.currentDirectoryURL = AgentOSPaths.home
        task.environment = Self.defaultEnvironment().merging(extraEnvironment) { _, scoped in scoped }

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe

        // BUG FIX (third pass audit, HIGH): `task.waitUntilExit()` used to
        // run on the actor's executor thread, blocking this actor for the
        // full duration of the child process (up to `timeout`). Concurrent
        // callers of the actor (every other agent tool going through the
        // shared `AgentOSBridge` -> `AgentOSShell`) were queued behind that
        // blocking call. Switched to a `terminationHandler`-driven resume on
        // a background queue so the actor thread is free to service other
        // callers while the subprocess runs. Matches the Tier-2 shell-out
        // tool fix pattern (audit #15-19).
        //
        // The pipe read (`readUntilEOF` below) runs concurrently with the
        // process so a child that writes more than the 64 KB pipe buffer
        // doesn't deadlock on its write() call.
        let terminationQueue = DispatchQueue(label: "com.biscuits.agentos.shell.term", qos: .userInitiated)

        // Timeout: spawn a task that kills the process if it runs too long.
        //
        // HIGH fix (H4, 2026-05-18 core-services audit): the previous form
        // touched `task.isRunning` and `task.terminate()` from an arbitrary
        // Task context. Foundation does not document `Process` as thread-
        // safe; concurrent access from the actor's run path and the killer
        // Task could trip its internal state when the timeout fires near
        // natural process exit (sporadic crashes, wrong exit code reporting).
        // Replace the `isRunning` peek with a lock-guarded "still running"
        // flag set/cleared by the actor itself and the terminationHandler,
        // and call `terminate()` only while holding the flag. Same pattern
        // the other Tier-2 shell-outs use.
        let runningFlag = ShellRunningFlag()
        // HIGH fix (deep-bug-hunt): clamp timeout to non-negative. A negative
        // timeout would crash at UInt64(_:) with "Double value cannot be
        // converted to UInt64 because it is less than UInt64.min". try? does
        // NOT catch the trap — it's a precondition failure, not a thrown error.
        let safeTimeout = max(0, timeout)
        let killer = Task {
            try? await Task.sleep(nanoseconds: UInt64(safeTimeout * 1_000_000_000))
            runningFlag.terminateIfRunning(task: task)
        }
        defer { killer.cancel() }

        // Read output off the pipe concurrently with the process running so
        // large stdout doesn't block the child's write() on a full pipe.
        async let outputData: Data = Self.readUntilEOF(pipe.fileHandleForReading)

        // Wait for process exit via terminationHandler instead of
        // `waitUntilExit()` so we don't block the actor executor.
        //
        // BUG FIX: track whether `task.run()` succeeded. If it throws, the
        // write end of `pipe.fileHandleForWriting` is still held by the
        // parent process (Foundation only dup-and-closes it on a successful
        // run). Without explicitly closing it, the concurrent
        // `readUntilEOF(pipe.fileHandleForReading)` blocks forever waiting
        // for an EOF that will never arrive — and so does the actor.
        var runSucceeded = false
        let exitCode: Int32 = await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
            let once = ShellOnceFlag()
            task.terminationHandler = { proc in
                // Clear the running flag inside the same lock the killer
                // takes so a `terminate()` racing process exit is a no-op
                // on the just-died Process. Order: mark not-running first,
                // then drain through the once-flag.
                runningFlag.markNotRunning()
                terminationQueue.async {
                    guard once.setIfUnset() else { return }
                    cont.resume(returning: proc.terminationStatus)
                }
            }
            do {
                try task.run()
                runningFlag.markRunning()
                runSucceeded = true
            } catch {
                if once.setIfUnset() {
                    cont.resume(returning: -1)
                }
            }
        }
        if !runSucceeded {
            // Close the parent's write end so `readDataToEndOfFile` returns
            // immediately with whatever was already buffered (typically empty).
            // Errors here are unrecoverable and uninteresting — the run already
            // failed and we just need to avoid hanging.
            try? pipe.fileHandleForWriting.close()
        }

        let data = await outputData
        let raw = String(data: data, encoding: .utf8) ?? ""
        let truncated = raw.count > 1_048_576 ? String(raw.prefix(1_048_576)) + "\n[output truncated]" : raw
        return .init(stdout: truncated, exitCode: exitCode)
    }

    /// One-shot flag guarding a continuation resume. Matches the shared
    /// pattern used across Tier 2 shell-out tools so a `terminationHandler`
    /// fire and a `run()` throw can't both resume the same continuation.
    // MARK: - Concurrency
    // `@unchecked Sendable` is correct because:
    //  - The single mutable field `set: Bool` is read and written only
    //    inside `setIfUnset()`, which acquires `lock` first.
    //  - This is a one-shot latch — once `set == true`, every subsequent
    //    `setIfUnset()` returns false and never mutates again.
    // All mutation is gated through the private `lock: NSLock`.
    private final class ShellOnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var set = false
        func setIfUnset() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if set { return false }
            set = true
            return true
        }
    }

    /// Lock-guarded "the child is still running" flag. Replaces the previous
    /// `if task.isRunning { task.terminate() }` peek from arbitrary Task
    /// context — Foundation's `Process.isRunning` is undocumented for
    /// concurrent access and the killer Task could trip its internal state.
    /// All four operations (`markRunning`, `markNotRunning`,
    /// `terminateIfRunning`) take the same lock so terminate-vs-natural-exit
    /// is a true mutex.
    // MARK: - Concurrency
    // `@unchecked Sendable` is correct because:
    //  - `isRunning: Bool` is mutated only behind `lock.lock()` / `unlock()`.
    //  - `terminateIfRunning(task:)` reads `isRunning` AND calls
    //    `task.terminate()` while still holding the lock, so the
    //    terminationHandler clearing the flag racing the killer's terminate
    //    is serialized.
    private final class ShellRunningFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var isRunning = false
        func markRunning() {
            lock.lock(); defer { lock.unlock() }
            isRunning = true
        }
        func markNotRunning() {
            lock.lock(); defer { lock.unlock() }
            isRunning = false
        }
        func terminateIfRunning(task: Process) {
            lock.lock(); defer { lock.unlock() }
            guard isRunning else { return }
            task.terminate()
            isRunning = false
        }
    }

    private static func readUntilEOF(_ handle: FileHandle) async -> Data {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let data = handle.readDataToEndOfFile()
                cont.resume(returning: data)
            }
        }
    }

    private static func defaultEnvironment() -> [String: String] {
        // CRITICAL: do NOT inherit the host process's env.
        // ProcessInfo.processInfo.environment includes whatever the user
        // has exported in their login shell — AWS_ACCESS_KEY_ID,
        // ANTHROPIC_API_KEY, GITHUB_TOKEN, SSH_AUTH_SOCK, OPENAI_API_KEY,
        // etc. Since the sandbox allows outbound HTTPS to any host, an
        // agent-authored command could `echo $AWS_SECRET_ACCESS_KEY | curl`
        // straight to an attacker, defeating the whole point of the
        // sandbox. Start from a minimal seed and add only the env vars
        // Biscuits explicitly wants the sandboxed shell to see.
        var env: [String: String] = [:]
        env["HOME"] = AgentOSPaths.home.path
        env["PWD"] = AgentOSPaths.home.path
        env["AGENTOS_ROOT"] = AgentOSPaths.root.path
        // TMPDIR honored by many CLIs — point at a per-user temp that
        // exists regardless of shell config.
        if let hostTmp = ProcessInfo.processInfo.environment["TMPDIR"] {
            env["TMPDIR"] = hostTmp
        }

        // Redirect `npm -g` installs to a writable location under the
        // AgentOS root. Without this, `npm install -g @anthropic-ai/claude-code`
        // tries to write into /opt/homebrew/lib/node_modules which requires
        // group-write permission on a directory the user typically doesn't
        // own. Redirecting here means the agent can globally install Node
        // CLIs and we pick them up on PATH automatically.
        let npmPrefix = AgentOSPaths.root.appendingPathComponent(".npm-global").path
        env["NPM_CONFIG_PREFIX"] = npmPrefix
        // npm also writes caches + logs. By default that's ~/.npm which
        // is outside the sandbox. Redirect everything into the AgentOS root.
        let npmCache = AgentOSPaths.root.appendingPathComponent(".npm-cache").path
        env["NPM_CONFIG_CACHE"] = npmCache
        env["NPM_CONFIG_LOGS_DIR"] = AgentOSPaths.root.appendingPathComponent(".npm-logs").path
        env["NPM_CONFIG_TMP"] = "/tmp"

        // Same for pip (`pip install --user` → ~/.local). Many agents try
        // this and it fails silently otherwise.
        env["PYTHONUSERBASE"] = AgentOSPaths.root.appendingPathComponent(".python").path
        env["PIP_CACHE_DIR"] = AgentOSPaths.root.appendingPathComponent(".pip-cache").path

        // Pretend to be a reasonably modern color terminal so TUIs behave.
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = "en_US.UTF-8"
        env["LC_ALL"] = "en_US.UTF-8"

        // Useful defaults some CLIs expect.
        env["SHELL"] = "/bin/zsh"
        // LOW fix (L2, 2026-05-18 core-services audit): use a synthetic
        // username so an agent-authored `echo $USER` doesn't leak the host
        // login name (useful identifier for a prompt-injection attacker).
        // CLIs that key off USER for behaviour (git default commit identity,
        // shell prompts) still see a stable value. Git commits should set
        // `git config --global user.name "Biscuits Agent"` explicitly so
        // the username here is only a fallback identity.
        env["USER"] = "agent"
        env["LOGNAME"] = "agent"

        // PATH: AgentOS-local binaries first (so user-installed CLIs win
        // over Homebrew duplicates), then Homebrew, then system.
        env["PATH"] = [
            "\(npmPrefix)/bin",
            AgentOSPaths.root.appendingPathComponent(".python/bin").path,
            AgentOSPaths.home.appendingPathComponent(".local/bin").path,
            AgentOSPaths.home.appendingPathComponent("bin").path,
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/local/sbin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ].joined(separator: ":")
        return env
    }
}

// (`AgentOSShellShadowFlag` removed 2026-04-30 — Plan Mode no longer
// short-circuits execution, so the process-global gate has nothing to do.)
