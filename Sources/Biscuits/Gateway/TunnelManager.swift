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
        BiscuitsLog.gateway.info("Cloudflare tunnel active: \(url)")

        // Monitor for unexpected exit. Stored so `stop()` can cancel it.
        self.exitMonitorTask = Task { [weak self] in
            proc.waitUntilExit()
            await self?.handleExit(code: proc.terminationStatus)
        }

        return url
    }

    func stop() {
        exitMonitorTask?.cancel()
        exitMonitorTask = nil
        guard let proc = process, proc.isRunning else {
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
        // Try `/usr/bin/which cloudflared` as a last resort. Only wait on the
        // process if `run()` actually succeeded — otherwise `waitUntilExit()`
        // would block forever on a process that never started.
        let whichProc = Process()
        whichProc.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        whichProc.arguments = ["cloudflared"]
        let pipe = Pipe()
        whichProc.standardOutput = pipe
        do {
            try whichProc.run()
        } catch {
            try? pipe.fileHandleForReading.close()
            return nil
        }
        whichProc.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmedBiscuitsValue
        try? pipe.fileHandleForReading.close()
        if let output, !output.isEmpty, FileManager.default.isExecutableFile(atPath: output) {
            return output
        }
        return nil
    }

    /// Reference-typed box so the readability handler and the timeout closure
    /// can both share the parse buffer + resolved flag without mutating
    /// captured `var`s in `@Sendable` closures (a Swift 6 error).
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
                if let range = buffer.range(of: "https://[a-zA-Z0-9.-]+\\.trycloudflare\\.com",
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

    private func handleExit(code: Int32) {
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
