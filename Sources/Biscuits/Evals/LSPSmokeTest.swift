// LSPSmokeTest.swift — End-to-end probe for every registered language
// server: spawn the binary, perform the LSP initialize handshake, send
// shutdown+exit, kill the process. Asserts the round-trip completes
// within a per-language budget.
// Location: Sources/Biscuits/v2/Evals/
//
// Invoked through the eval CLI: `./build.sh eval --lsp-smoke`. The flag
// short-circuits the regular eval suite — no model calls, no rubric, no
// case loader. Output is a per-language line plus a final summary
// line. Exit code is 0 if every installed server responded; 1 if any
// installed server failed the handshake; 0 if zero servers were
// installed (a "not configured" environment is not a failure — we report
// it and move on).
//
// Threading: the smoke runner is `@MainActor` to match the eval CLI's
// actor stance; the per-language probe spawns the actor-isolated
// IDELSPServerProcess and `await`s the handshake.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

@MainActor
enum LSPSmokeTest {

    /// Per-language outcome of a smoke probe.
    enum Outcome: Equatable {
        /// Server was installed and the initialize handshake completed.
        case verified(elapsedSeconds: Double)
        /// Server was not installed on the host. Not a failure — we just
        /// can't verify it.
        case skippedNotInstalled
        /// Server was installed but the probe failed. The string captures
        /// the failure reason (timeout, parse error, RPC error, etc.).
        case failed(String)

        var symbol: String {
            switch self {
            case .verified: return "OK"
            case .skippedNotInstalled: return "skip"
            case .failed: return "FAIL"
            }
        }

        var isFailure: Bool {
            if case .failed = self { return true } else { return false }
        }

        var isVerified: Bool {
            if case .verified = self { return true } else { return false }
        }
    }

    struct Result {
        let language: String
        let binary: String
        let outcome: Outcome
    }

    /// Entry point invoked from `EvalCLI.runAndExit` when `--lsp-smoke`
    /// is passed on the argv. Runs every probe sequentially (the language
    /// servers themselves are stateful subprocesses that don't appreciate
    /// being started in parallel from the same workspace), prints results
    /// as they land, and exits with the appropriate status code.
    static func runAndExit() -> Never {
        // Build a tmp workspace dir for the probe. Kept entirely
        // self-contained — never touches the user's real workspace.
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("biscuits-lsp-smoke-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        } catch {
            stderr("error: failed to create smoke-test workspace: \(error.localizedDescription)")
            exit(2)
        }
        // Ensure cleanup even on early exit. `exit(_:)` skips deferred
        // closures so we register an `atexit` that rmdir-rs the tree.
        //
        // BUG FIX (silent cleanup failures): the previous implementation
        // used `try?` and dropped any error on the floor — repeated CI
        // runs that fail to clean up accumulated tmp dirs in
        // `~/Library/Caches/` for days. Log the failure to stderr so the
        // CI logs surface the leak.
        let tmpPath = tmpRoot.path
        _ = atexit_b {
            do {
                try FileManager.default.removeItem(atPath: tmpPath)
            } catch {
                FileHandle.standardError.write(Data(
                    "biscuits-lsp-smoke: cleanup failed for \(tmpPath): \(error.localizedDescription)\n".utf8
                ))
            }
        }

        let statuses = IDELSPServerRegistry.diagnoseInstalledServers()
        let total = statuses.count

        print("biscuits-lsp-smoke: probing \(total) registered languages…")
        print("workspace: \(tmpRoot.path)")
        print("")

        // Drive the async probe loop on a semaphore so we can stay in the
        // top-level CLI flow without an outer Task.
        let semaphore = DispatchSemaphore(value: 0)
        var results: [Result] = []

        Task { @MainActor in
            for status in statuses {
                let result = await probeLanguage(status: status, workspaceRoot: tmpRoot)
                printResult(result)
                results.append(result)
            }
            semaphore.signal()
        }
        semaphore.wait()

        let installed = results.filter { $0.outcome != .skippedNotInstalled }.count
        let verified = results.filter(\.outcome.isVerified).count
        let failed = results.filter(\.outcome.isFailure).count
        let skipped = results.count - installed

        print("")
        print("==================================================")
        print("biscuits-lsp-smoke: \(verified)/\(installed) servers verified, \(skipped) not installed (skipped)\(failed > 0 ? ", \(failed) failed" : "")")

        if failed > 0 {
            print("")
            print("Failures:")
            for r in results where r.outcome.isFailure {
                if case .failed(let detail) = r.outcome {
                    print("  - \(r.language) (\(r.binary)): \(detail)")
                }
            }
            exit(1)
        }

        exit(0)
    }

    /// Probe a single language. Returns the outcome; never throws.
    static func probeLanguage(status: IDELSPInstallStatus, workspaceRoot: URL) async -> Result {
        guard status.installed, let path = status.resolvedPath else {
            return Result(language: status.language, binary: status.binary, outcome: .skippedNotInstalled)
        }

        // Look up args for the language. swift uses the xcrun-resolved
        // binary directly with no extra args.
        let args: [String]
        if status.language == "swift" {
            args = []
        } else {
            args = IDELSPServerRegistry.serverBinaries[status.language]?.args ?? []
        }

        let process = IDELSPServerProcess(language: status.language, executable: path)
        let start = Date()
        do {
            try await runProbe(process: process, args: args, workspaceRoot: workspaceRoot)
            let elapsed = Date().timeIntervalSince(start)
            return Result(language: status.language, binary: status.binary, outcome: .verified(elapsedSeconds: elapsed))
        } catch {
            // Always tear the process down on failure so we don't leak.
            await process.stop()
            let detail: String
            if let lspErr = error as? LSPError {
                detail = lspErr.errorDescription ?? "\(lspErr)"
            } else {
                detail = error.localizedDescription
            }
            return Result(language: status.language, binary: status.binary, outcome: .failed(detail))
        }
    }

    /// Spawn the server, run the initialize handshake within a 10-second
    /// budget, then shutdown + stop. Returns normally on success; throws
    /// on any failure (timeout, RPC error, parse failure).
    private static func runProbe(
        process: IDELSPServerProcess,
        args: [String],
        workspaceRoot: URL
    ) async throws {
        try await process.start(arguments: args, workingDirectory: workspaceRoot)

        // Perform the handshake under a 10s ceiling. The handshake itself
        // already has a 30s timeout for the initialize request inside the
        // process actor; we wrap the call in a TaskGroup race so SLOW
        // servers (rust-analyzer, jdtls) don't blow the smoke-test budget.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await process.performInitializeHandshake(
                    workspaceRoot: workspaceRoot,
                    clientCapabilities: IDELSPServerRegistry.clientCapabilities
                )
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                throw LSPError.timeout(method: "smoke-test handshake", seconds: 10.0)
            }
            // Take whichever finishes first. Cancel the rest.
            try await group.next()
            group.cancelAll()
        }

        // Graceful shutdown.
        await process.performShutdown()
        await process.stop()
    }

    // MARK: - Output helpers

    private static func printResult(_ r: Result) {
        // BUG FIX (CRITICAL): %s is the C-string specifier; passing a Swift
        // String (which bridges as NSString*) crashes every time. Use %@
        // which is the correct Obj-C / Swift format specifier for objects.
        let status = r.outcome.symbol
        switch r.outcome {
        case .verified(let elapsed):
            print(String(format: "  [%-4@] %-12@ %-40@ %.2fs", status, r.language, r.binary, elapsed))
        case .skippedNotInstalled:
            print(String(format: "  [%-4@] %-12@ %-40@ (not installed)", status, r.language, r.binary))
        case .failed(let detail):
            print(String(format: "  [%-4@] %-12@ %-40@ %@", status, r.language, r.binary, detail))
        }
    }

    private static func stderr(_ msg: String) {
        FileHandle.standardError.write(Data((msg + "\n").utf8))
    }
}

// MARK: - atexit_b shim

/// Block-style `atexit` for cleanup callbacks. macOS exposes this as
/// `atexit_b`. The block captures local state and runs at process exit
/// even if `exit(_:)` is called directly.
@_silgen_name("atexit_b") private func atexit_b(_ block: @convention(block) () -> Void) -> Int32
