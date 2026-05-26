// DownloadTool.swift — URL → workspace file (Tier 2 §2.14).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 3 MCP tools:
//   download_url:      fetch a URL and save to a workspace path
//   download_progress: report completion % for an in-flight download
//   download_cancel:   cancel an in-flight download
//
// Security:
//   - URL runs through `VMBrowserApp.validateURLForFetch` (SSRF defences:
//     localhost, private IPv4/IPv6, cloud metadata, DNS rebinding).
//   - `dest_path` contained within the workspace.
//   - Optional `expected_sha256` verified post-download; file is deleted
//     on mismatch.
//   - Max size cap (2 GB) enforced via Content-Length when provided;
//     otherwise bounded by manual stream length check.

import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

@MainActor
final class DownloadTool: AgentToolProvider {
    let appID = "agent_download"
    let providedToolNames = [
        "download_url",
        "download_progress",
        "download_cancel"
    ]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?

    /// Max size default (2 GB).
    static let maxDownloadBytes: Int64 = 2 * 1024 * 1024 * 1024

    private var sessions: [String: DownloadSession] = [:]

    init(workspace: WorkspaceHandle? = nil) {
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "download_url",
                   description: "Download a URL to a workspace path. SYNCHRONOUS — the call returns only after the transfer has finished (or failed). The returned `id` is for retrospective inspection via download_progress, not for polling an in-flight transfer.",
                   schema: h.schema(properties: [
                       "url": h.stringProp("Absolute URL (http / https)."),
                       "dest_path": h.stringProp("Workspace-relative destination file path."),
                       "expected_sha256": h.stringProp("Optional hex-encoded SHA-256 to verify (case-insensitive).")
                   ], required: ["url", "dest_path"]), format: format),
            h.tool(name: "download_progress",
                   description: "Report final byte counts for a previously-completed download. NOTE: download_url is synchronous — by the time this call lands, the download is already done. bytes_received == total_bytes on success.",
                   schema: h.schema(properties: [
                       "download_id": h.stringProp("ID returned by download_url.")
                   ], required: ["download_id"]), format: format),
            h.tool(name: "download_cancel",
                   description: "Cancel a download — NO-OP in the current implementation because download_url is synchronous and there is no in-flight transfer for the agent to cancel. Kept for forward compatibility.",
                   schema: h.schema(properties: [
                       "download_id": h.stringProp("ID returned by download_url.")
                   ], required: ["download_id"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "download_progress"
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "download_url":
            return "Download: \(call.arguments["url"]?.stringValue ?? "")"
        case "download_progress":
            return "Progress: \(call.arguments["download_id"]?.stringValue ?? "")"
        case "download_cancel":
            return "Cancel: \(call.arguments["download_id"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "download_url":        return await executeDownload(input, metadata: metadata)
        case "download_progress":   return executeProgress(input, metadata: metadata)
        case "download_cancel":     return executeCancel(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown download tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Tool impls

    private func executeDownload(_ input: AgentToolInput,
                                 metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let urlString = input.parameters["url"]?.stringValue,
              let url = URL(string: urlString) else {
            return .failure(.permanent("Missing or invalid 'url'"), metadata: metadata())
        }
        do {
            try VMBrowserApp.validateURLForFetch(url)
        } catch {
            return .failure(.permanent("URL rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        guard let destPath = input.parameters["dest_path"]?.stringValue else {
            return .failure(.permanent("Missing 'dest_path'"), metadata: metadata())
        }
        guard let ws = workspace else {
            return .failure(.permanent("Workspace not available"), metadata: metadata())
        }
        let destURL: URL
        do {
            destURL = try ws.resolveSubpath(destPath, containment: .workspaceExcludingCreds)
        } catch {
            return .failure(.permanent("dest_path rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        // Validate optional expected_sha256.
        var expectedHash: String? = nil
        let raw = (input.parameters["expected_sha256"]?.stringValue ?? "").trimmedBiscuitsValue
        if !raw.isEmpty {
            guard Self.isValidHexSHA256(raw) else {
                return .failure(.permanent("Invalid 'expected_sha256' (expected 64 hex chars)"),
                                metadata: metadata())
            }
            expectedHash = raw.lowercased()
        }

        let downloadID = UUID().uuidString
        let session = DownloadSession(
            url: url,
            dest: destURL,
            workspaceRoot: ws.rootURL,
            expectedSHA256: expectedHash
        )
        sessions[downloadID] = session

        // Perform the download synchronously (from the caller's POV).
        do {
            try WorkspaceSafeWriter.prepareParentDirectory(for: destURL, workspaceRoot: ws.rootURL)
            _ = try await session.run()
            sessions[downloadID] = session

            // The size cap + SHA-256 verify both run inside `session.run()`
            // now — on the staged temp file BEFORE it moves into the
            // workspace, eliminating the race where a mismatched file
            // briefly existed at dest.
            let size = session.bytesReceived
            let mimeType = session.contentType ?? "(unknown)"
            BiscuitsLog.gateway.info("Download complete: \(size, privacy: .public) bytes, type=\(mimeType, privacy: .public)")
            return .success(.text(
                "Downloaded \(size) bytes to \(destPath). id=\(downloadID). content-type=\(mimeType)"
            ), metadata: metadata())
        } catch {
            sessions.removeValue(forKey: downloadID)
            return .failure(.transient("Download failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeProgress(_ input: AgentToolInput,
                                 metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let id = input.parameters["download_id"]?.stringValue else {
            return .failure(.permanent("Missing 'download_id'"), metadata: metadata())
        }
        guard let session = sessions[id] else {
            return .failure(.notFound("No session \(id)"), metadata: metadata())
        }
        return .success(.text(
            "bytes_received=\(session.bytesReceived), total_bytes=\(session.totalBytes ?? -1)"
        ), metadata: metadata())
    }

    private func executeCancel(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        guard let id = input.parameters["download_id"]?.stringValue else {
            return .failure(.permanent("Missing 'download_id'"), metadata: metadata())
        }
        guard let session = sessions[id] else {
            return .failure(.notFound("No session \(id)"), metadata: metadata())
        }
        session.cancel()
        sessions.removeValue(forKey: id)
        return .success(.text("Cancelled \(id)"), metadata: metadata())
    }

    // MARK: - Helpers

    static func isValidHexSHA256(_ s: String) -> Bool {
        let t = s.trimmedBiscuitsValue.lowercased()
        guard t.count == 64 else { return false }
        let allowed = CharacterSet(charactersIn: "0123456789abcdef")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    nonisolated static func computeSHA256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 64 * 1024)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// One-shot download session. Synchronous-from-caller via async/await.
@MainActor
private final class DownloadSession {
    let url: URL
    let dest: URL
    let workspaceRoot: URL
    /// Optional expected SHA-256 (hex lowercase). Verified on the temp file
    /// BEFORE the move into `dest`, so a mismatched file never exists at
    /// the agent-visible path.
    let expectedSHA256: String?
    var bytesReceived: Int64 = 0
    var totalBytes: Int64? = nil
    var contentType: String? = nil

    private var task: Task<URL, Error>?

    init(url: URL, dest: URL, workspaceRoot: URL, expectedSHA256: String? = nil) {
        self.url = url
        self.dest = dest
        self.workspaceRoot = workspaceRoot
        self.expectedSHA256 = expectedSHA256
    }

    func run() async throws -> URL {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        // 5 minute total timeout for the streaming fetch (large downloads
        // can legitimately take that long over a slow connection). The
        // SSRFGuardedFetcher applies this as a deadline across the whole
        // request including redirects.
        request.setValue("Biscuits/1.0", forHTTPHeaderField: "User-Agent")

        // SSRF — `download_url` is fully LLM-controlled at the URL level,
        // which is the worst case for DNS rebinding: an attacker hosting
        // a malicious DNS record can flip the resolved IP between the
        // SSRF preflight resolve and the kernel's connect-time resolve.
        // We close that window by routing the entire fetch through
        // `SSRFGuardedFetcher.fetchToFile`, which:
        //   1. Re-resolves via getaddrinfo and re-validates every IP.
        //   2. Pins the kernel-level NWConnection to a validated IP.
        //   3. Sets TLS SNI to the original hostname so cert validation
        //      still succeeds.
        //   4. Re-runs SSRF validation (including the DNS pin) on every
        //      3xx redirect target — replaces the previous URLSession
        //      delegate-based redirect validator, which was correct on
        //      the host but DID NOT close the rebinding TOCTOU.
        // The previous URLSession-based code path WAS protected against
        // a single redirect to localhost, but URLSession's connect-time
        // resolve was unguarded; this migration is the SSRF completion.
        //
        // Stage to a sibling tempfile rather than directly to `dest`: the
        // size cap and SHA-256 verification need to run BEFORE the file
        // lands at the agent-visible path so a mismatched-hash file
        // never briefly exists at `dest` for another tool to read.
        let staging = dest.deletingLastPathComponent()
            .appendingPathComponent(".biscuits-staging-\(UUID().uuidString)")
        // Use Task.detached to avoid inheriting @MainActor isolation.
        // The SHA-256 hash + file copy are pure I/O work that should NOT
        // pin the main thread (a 2 GB file takes ~4-10s of synchronous compute).
        let outerTask: Task<URL, Error> = Task.detached { [request, staging, dest, workspaceRoot, expectedSHA256] in
            do {
                let (response, bytesWritten) = try await SSRFGuardedFetcher.fetchToFile(
                    request: request,
                    destination: staging,
                    maxBytes: DownloadTool.maxDownloadBytes,
                    timeout: 300
                )
                if response.statusCode < 200 || response.statusCode >= 300 {
                    try? FileManager.default.removeItem(at: staging)
                    throw NSError(domain: "DownloadTool", code: response.statusCode,
                                  userInfo: [NSLocalizedDescriptionKey:
                                    "HTTP \(response.statusCode)"])
                }
                // Verify SHA-256 BEFORE the move. If verification fails the
                // staged file is removed; `dest` is never written.
                if let expected = expectedSHA256 {
                    let computed = try DownloadTool.computeSHA256(of: staging)
                    if computed != expected {
                        try? FileManager.default.removeItem(at: staging)
                        throw NSError(domain: "DownloadTool", code: -3,
                                      userInfo: [NSLocalizedDescriptionKey:
                                        "SHA-256 mismatch: expected \(expected), got \(computed). File not delivered to workspace."])
                    }
                }
                // Publish through the shared workspace writer. This preserves
                // the staged-then-deliver behavior while refusing symlinked
                // workspace parents or final targets before the file appears
                // at the agent-visible path.
                try WorkspaceSafeWriter.copyFile(
                    from: staging,
                    to: dest,
                    workspaceRoot: workspaceRoot,
                    permissions: 0o600
                )
                try? FileManager.default.removeItem(at: staging)
                _ = bytesWritten // size is captured into the session below
                return dest
            } catch {
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
        }
        self.task = outerTask
        let movedURL: URL
        do {
            movedURL = try await outerTask.value
        } catch {
            // Defensive cleanup — outerTask already attempts to remove the
            // staging file; this catch is for any path that escapes that.
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        // Pick up final size + content-type from the destination file.
        let finalSize = (try? FileManager.default.attributesOfItem(atPath: movedURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        self.bytesReceived = finalSize
        self.totalBytes = finalSize
        // SSRFGuardedFetcher returns the response headers; we don't bubble
        // them up here because the existing session.contentType field is
        // best-effort and the agent typically infers content type from the
        // file extension or magic bytes. Leaving as nil keeps behavior
        // backward-compatible with downloads where the server omitted
        // Content-Type.
        return movedURL
    }

    func cancel() {
        task?.cancel()
    }
}

// MARK: - Concurrency
//
// `DownloadRedirectGuard` is gone — the URLSession-based path it
// supported is replaced by `SSRFGuardedFetcher.fetchToFile`, which
// re-validates every 3xx target through `VMBrowserApp.validateURLForFetch`
// AND re-pins DNS at the kernel level on each hop. The previous delegate
// only validated the redirect target's hostname; it did NOT close the
// kernel-side rebinding TOCTOU between URLSession's internal resolves.
// SSRFGuardedFetcher's NWConnection-on-validated-IP design closes that
// window for downloads as well as for browser_fetch / RSS / verify_completion.
