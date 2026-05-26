import Foundation

// MARK: - Tunnel Manager
// Manages a cloudflared tunnel process to expose the local server via a public
// HTTPS URL. This enables webhook-based platforms (WhatsApp, Slack Events API)
// to reach the Biscuits server running on the user's Mac.
//
// Follows the same Process management pattern as PluginExecutor.

actor TunnelManager {
    private var process: Process?
    private var exitMonitorTask: Task<Void, Never>?
    /// Pipe whose readability handler must be cleared on stop. Captured here
    /// so `stop()` can unwind the DispatchIO source that `waitForURL` installed
    /// as a post-resolution drainer. If we don't clear it on stop, the handler
    /// stays attached to a dead file descriptor and keeps a GCD source alive.
    private var outputPipe: Pipe?
    private(set) var publicURL: String?
    private(set) var isRunning = false

    /// Start a Cloudflare Tunnel pointing to the given local port.
    /// Returns the generated public URL (e.g., https://abc123.trycloudflare.com).
    func start(localPort: UInt16) async throws -> String {
        guard !isRunning else {
            if let url = publicURL { return url }
            throw TunnelError.alreadyRunning
        }

        // Find cloudflared binary
        let cloudflaredPath = findCloudflared()
        guard let path = cloudflaredPath else {
            throw TunnelError.binaryNotFound
        }

        BiscuitsLog.gateway.info("Starting cloudflared tunnel on port \(localPort)")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = ["tunnel", "--url", "http://localhost:\(localPort)"]

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe  // cloudflared writes the URL to stderr

        // Mark running *before* awaiting `waitForURL` so a concurrent
        // re-entry into `start()` from another caller short-circuits on the
        // `isRunning` guard above instead of double-spawning the binary.
        self.isRunning = true
        do {
            try proc.run()
        } catch {
            self.isRunning = false
            try? pipe.fileHandleForReading.close()
            throw error
        }
        self.process = proc

        // Parse the tunnel URL from output. On any failure here, terminate
        // the process and unwind state so a retry can succeed.
        let url: String
        do {
            url = try await waitForURL(pipe: pipe, timeout: 15)
        } catch {
            proc.terminate()
            self.process = nil
            self.isRunning = false
            try? pipe.fileHandleForReading.close()
            throw error
        }
        self.publicURL = url
        self.outputPipe = pipe
        // Log at DEBUG, not INFO. The tunnel URL is effectively a bearer
        // credential under the cloudflared free-tier model — anyone with
        // the URL can POST to your webhook endpoints. Logging it at INFO
        // (or higher) bleeds it into macOS unified-logging, sysdiagnose
        // captures, and any support-tool log scrape. The UI surfaces a
        // sanitised "active" indicator and an explicit Copy button is the
        // documented way to reveal the URL.
        BiscuitsLog.gateway.debug("Cloudflare tunnel active: \(url)")
        BiscuitsLog.gateway.info("Cloudflare tunnel is active (URL not logged — use the UI Copy button to reveal)")

        // Monitor for unexpected exit. Stored so `stop()` can cancel it.
        // Capture the process identity so `handleExit` can no-op if the exit
        // event arrives for an already-torn-down instance (race with `stop()`
        // or rapid restart that would otherwise clobber the new publicURL).
        let watchedProcess = proc
        self.exitMonitorTask = Task { [weak self] in
            watchedProcess.waitUntilExit()
            await self?.handleExit(for: watchedProcess, code: watchedProcess.terminationStatus)
        }

        return url
    }

    func stop() {
        exitMonitorTask?.cancel()
        exitMonitorTask = nil
        // Clear the readability handler BEFORE terminating so GCD doesn't
        // deliver any last buffered bytes into the captured state after we've
        // torn down. Retains the pipe nil-out ordering: handler off, then
        // file handle nil, then process terminate.
        if let pipe = outputPipe {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
        outputPipe = nil
        guard let proc = process, proc.isRunning else {
            process = nil
            isRunning = false
            publicURL = nil
            return
        }
        proc.terminate()
        process = nil
        isRunning = false
        publicURL = nil
        BiscuitsLog.gateway.info("Cloudflare tunnel stopped")
    }

    // MARK: - Helpers

    private func findCloudflared() -> String? {
        let candidates = [
            "/usr/local/bin/cloudflared",
            "/opt/homebrew/bin/cloudflared",
            "/usr/bin/cloudflared"
        ]
        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        // BUG FIX (third pass audit, MEDIUM): `whichProc.waitUntilExit()`
        // used to block the `TunnelManager` actor's executor thread while
        // `/usr/bin/which` ran. Actors have cooperative executors; blocking
        // one stalls every other caller queued on this actor. Replaced the
        // subprocess entirely with a pure `FileManager.isExecutableFile`
        // walk of `$PATH` — same answer, zero process overhead, zero
        // actor-blocking syscalls. Matches the `hasOnPath` fix applied to
        // Tier-2 shell-out tools (audit #19).
        let pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        for dir in pathEntries {
            let candidate = (dir as NSString).appendingPathComponent("cloudflared")
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Reference-typed box so the readability handler and the timeout closure
    /// can both share the parse buffer + resolved flag without mutating
    /// captured `var`s in `@Sendable` closures (a Swift 6 error).
    // MARK: - Concurrency
    // `@unchecked Sendable` is correct because:
    //  - Both mutable fields (`resolved`, `accumulated`) are read and
    //    written only inside critical sections that begin with
    //    `lock.lock()` and end with `lock.unlock()` (or via `defer`).
    //  - The pipe readability handler and the timeout closure both
    //    enter the same lock before touching state.
    // All mutation is gated through the contained `lock: NSLock`.
    private final class URLWaitState: @unchecked Sendable {
        var resolved = false
        var accumulated = ""
        let lock = NSLock()
    }

    private func waitForURL(pipe: Pipe, timeout: TimeInterval) async throws -> String {
        return try await withCheckedThrowingContinuation { continuation in
            let state = URLWaitState()

            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }

                // After we've already resolved the URL, keep draining the
                // pipe so cloudflared's continued log output doesn't fill the
                // OS buffer and SIGPIPE the process. We just discard the data.
                state.lock.lock()
                if state.resolved {
                    state.lock.unlock()
                    return
                }
                let chunk = String(data: data, encoding: .utf8) ?? ""
                state.accumulated += chunk
                let buffer = state.accumulated
                state.lock.unlock()

                // cloudflared outputs a line like:
                // | https://some-random-words.trycloudflare.com |
                // or: INF +---+... https://...trycloudflare.com
                //
                // Word-boundary anchoring (`\b` before scheme, `\b` after
                // TLD) so an unrelated banner or help-text URL embedded
                // inside a longer token cannot be mis-extracted. The
                // hostname charset `[a-zA-Z0-9.-]+` is restrictive
                // enough that the typical false-positive surface is the
                // trailing port / path; the `\b` anchor closes that.
                if let range = buffer.range(of: "\\bhttps://[a-zA-Z0-9.-]+\\.trycloudflare\\.com\\b",
                                            options: .regularExpression) {
                    let url = String(buffer[range])
                    state.lock.lock()
                    let alreadyResolved = state.resolved
                    if !alreadyResolved { state.resolved = true }
                    state.lock.unlock()
                    if !alreadyResolved {
                        // Don't clear the handler — leave the no-op drainer
                        // above attached so cloudflared can keep logging
                        // without backpressure.
                        continuation.resume(returning: url)
                    }
                }
            }

            // Timeout
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                state.lock.lock()
                let alreadyResolved = state.resolved
                if !alreadyResolved { state.resolved = true }
                state.lock.unlock()
                if !alreadyResolved {
                    // Caller will terminate the process, which closes the pipe
                    // and tears down the readability source. Safe to clear here.
                    pipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: TunnelError.timeout)
                }
            }
        }
    }

    /// Invoked when the cloudflared process exits. Only acts if the exiting
    /// process is still the one we tracked as the current tunnel — a stale
    /// watcher (e.g., from a prior `start()` whose process was terminated
    /// during `stop()`) would otherwise clobber the new tunnel's state.
    private func handleExit(for exited: Process, code: Int32) {
        guard let current = self.process, current === exited else {
            // Stale watcher — ignore.
            return
        }
        self.process = nil
        if let pipe = outputPipe {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
        outputPipe = nil
        isRunning = false
        publicURL = nil
        if code != 0 {
            BiscuitsLog.gateway.error("Cloudflare tunnel exited unexpectedly with code \(code)")
        }
    }
}

// MARK: - Errors

enum TunnelError: LocalizedError {
    case binaryNotFound
    case alreadyRunning
    case timeout
    case unexpectedExit(Int32)

    var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "cloudflared not found. Install it with: brew install cloudflared"
        case .alreadyRunning:
            return "Tunnel is already running"
        case .timeout:
            return "Timed out waiting for tunnel URL"
        case .unexpectedExit(let code):
            return "Tunnel exited with code \(code)"
        }
    }
}
