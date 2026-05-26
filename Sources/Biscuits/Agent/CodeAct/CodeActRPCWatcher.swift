import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - CodeAct RPC Watcher

/// Polls the per-call inbox directory while a `python_act` block is running.
/// For each `<uuid>.req.json` file the Python wrapper drops in, the watcher:
///   1. Decodes `{"tool": "...", "args": {...}}`
///   2. Builds a ToolCall and dispatches it through
///      `AssistantToolRouter.executeBypassingMatrix(_:)` so the matrix doesn't
///      re-prompt for every line of Python.
///   3. Writes a `<uuid>.resp.json` with the result, which the Python side is
///      busy-polling for.
///   4. Logs the dispatch into the event store with `parentToolCallID` set so
///      the chat bubble's CodeActCallView can group children under their parent.
@MainActor
final class CodeActRPCWatcher {
    private let conversationID: UUID
    private let parentToolCallID: String
    private let parentMessageID: String?
    private let inboxDir: URL
    private let outboxDir: URL
    private let router: AssistantToolRouter
    private let eventStore: AgentEventStore?
    /// 30ms poll interval — fast enough that the inner Python busy-wait
    /// (10ms) doesn't see large gaps, slow enough to keep main-actor cost
    /// negligible.
    private let pollIntervalNs: UInt64 = 30_000_000
    private var task: Task<Void, Never>?
    /// Filenames already processed this session, so we don't re-dispatch the
    /// same request after the response file is written but before the python
    /// side has had a chance to delete the request file.
    private var seenRequests: Set<String> = []

    init(
        conversationID: UUID,
        parentToolCallID: String,
        parentMessageID: String?,
        inboxDir: URL,
        outboxDir: URL,
        router: AssistantToolRouter,
        eventStore: AgentEventStore?
    ) {
        self.conversationID = conversationID
        self.parentToolCallID = parentToolCallID
        self.parentMessageID = parentMessageID
        self.inboxDir = inboxDir
        self.outboxDir = outboxDir
        self.router = router
        self.eventStore = eventStore
    }

    /// Start the watch loop. Returns immediately; cancel via `stop()`.
    func start() {
        task = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.drainInbox()
                try? await Task.sleep(nanoseconds: self.pollIntervalNs)
            }
        }
    }

    /// Stop the watch loop and process any final pending requests that landed
    /// between the last poll and python's exit. Cleans up the seen-requests
    /// set so a follow-up call gets a clean slate.
    func stop() async {
        task?.cancel()
        task = nil
        await drainInbox()
        seenRequests.removeAll()
    }

    private func drainInbox() async {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: inboxDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }

        // Sort by filename so requests fire in the order Python emitted them.
        // The wrapper uses monotonically-increasing UUIDs but lexicographic
        // ordering is also fine because each call is independent.
        let requests = entries
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasSuffix(".req.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        for reqURL in requests {
            let name = reqURL.lastPathComponent
            if seenRequests.contains(name) { continue }
            seenRequests.insert(name)
            await dispatch(requestURL: reqURL)
        }
    }

    private func dispatch(requestURL: URL) async {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: requestURL) else {
            // BUG FIX: previously we returned silently here, leaving the
            // request file on disk indefinitely. Try to clean it up so the
            // session directory doesn't accumulate dead requests across
            // long-running conversations.
            try? fm.removeItem(at: requestURL)
            return
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let toolName = obj["tool"] as? String else {
            // Malformed request — write a structured error response so the
            // python side doesn't hang forever.
            writeResponse(for: requestURL, content: "Malformed CodeAct RPC request", isError: true, toolCallID: "")
            // BUG FIX: also remove the malformed request file so it doesn't
            // accumulate on disk for the lifetime of the session.
            try? fm.removeItem(at: requestURL)
            return
        }
        let argsAny = obj["args"] as? [String: Any] ?? [:]
        var args: [String: ToolValue] = [:]
        for (k, v) in argsAny {
            args[k] = ToolValue.from(jsonObject: v)
        }
        let call = ToolCall(name: toolName, arguments: args)

        // Pre-dispatch matrix tier check — `executeBypassingMatrix` strips
        // the `.isBlocked` check so a single `python_act` approval doesn't
        // cascade into per-line prompts, but `.restricted` and `.blocked`
        // tiers MUST still hold the line. Python inside a `python_act` block
        // is LLM-authored, so it's prompt-injectable; without this floor a
        // poisoned tool result can run host_applescript / credentials_*
        // (the credentials gate inside `executeBypassingMatrix` covers
        // credentials specifically, but other restricted/blocked tools like
        // host_applescript would slip through).
        if let matrix = router.permissionMatrix {
            let tier = matrix.permissionLevel(for: call.name, arguments: args)
            if tier == .restricted || tier == .blocked {
                let start = Date()
                let denial = ToolResultPayload(
                    toolCallID: call.id,
                    content: "Tool '\(call.name)' is \(tier.rawValue) — cannot be dispatched from python_act without explicit approval. Call it directly from chat to use the standard approval flow.",
                    isError: true
                )
                writeResponse(
                    for: requestURL,
                    content: denial.content,
                    isError: true,
                    toolCallID: call.id
                )
                let duration = Date().timeIntervalSince(start) * 1000
                eventStore?.log(AgentEvent(
                    type: .toolCall,
                    level: .userFacing,
                    toolName: toolName,
                    outputStatus: false,
                    durationMs: duration,
                    errorCode: "MATRIX_TIER_REJECTED",
                    metadata: [
                        "parentToolCallID": parentToolCallID,
                        "origin": "codeact",
                        "depth": "1",
                        "toolCallID": call.id,
                        "tier": tier.rawValue
                    ],
                    conversationID: conversationID.uuidString,
                    messageID: parentMessageID
                ))
                try? fm.removeItem(at: requestURL)
                return
            }
        }

        // If the nested tool is credentials-gated, mark the parent python_act
        // call as credentials-touching so downstream redaction pipelines
        // (replay store, FTS5, SLL, memory, export) treat the conversation as
        // having touched credentials. Without this, the nested tool's output
        // leaks into every persistence sink because the conversation-level
        // check only sees the parent "python_act" tool name.
        if AssistantToolRouter.isCredentialsGatedTool(call.name) {
            router.markConversationTouchedCredentials()
        }

        let start = Date()
        let result = await router.executeBypassingMatrix(call)
        let duration = Date().timeIntervalSince(start) * 1000

        writeResponse(
            for: requestURL,
            content: result.content,
            isError: result.isError,
            toolCallID: call.id
        )

        // Log into the event store with parent linkage so CodeActCallView's
        // child-event subscription picks it up.
        var metadata: [String: String] = [
            "parentToolCallID": parentToolCallID,
            "origin": "codeact",
            "depth": "1",
            "toolCallID": call.id,
            "outputBytes": "\(result.content.utf8.count)",
            "startEpochMs": String(format: "%.0f", start.timeIntervalSince1970 * 1000),
            "endEpochMs": String(format: "%.0f", Date().timeIntervalSince1970 * 1000)
        ]
        if let inputData = try? JSONSerialization.data(withJSONObject: argsAny) {
            metadata["inputBytes"] = "\(inputData.count)"
        }
        eventStore?.log(AgentEvent(
            type: .toolCall,
            level: .userFacing,
            toolName: toolName,
            outputStatus: !result.isError,
            durationMs: duration,
            errorCode: result.isError ? "TOOL_ERROR" : nil,
            metadata: metadata,
            conversationID: conversationID.uuidString,
            messageID: parentMessageID
        ))

        // Best-effort delete the request file so the directory stays bounded.
        // The python side has already moved on by the time the response file
        // is visible — but we keep `seenRequests` as a belt-and-braces guard.
        try? fm.removeItem(at: requestURL)
    }

    private func writeResponse(for requestURL: URL, content: String, isError: Bool, toolCallID: String) {
        let respName = requestURL.lastPathComponent
            .replacingOccurrences(of: ".req.json", with: ".resp.json")
        let respURL = outboxDir.appendingPathComponent(respName)
        let payload: [String: Any] = [
            "content": content,
            "isError": isError,
            "tool_call_id": toolCallID
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return
        }
        // Write atomically so the python poller never reads a half-written file.
        // TOCTOU guard (drift from fix #91 pattern): response payloads routinely
        // include decrypted credential output (credentials_read), browser fetch
        // bodies with secrets pulled from a session cookie, memory KV values, and
        // any tool result the agent chose to surface into Python. Without the
        // umask wrap the atomic-write temp file is born 0644 during the
        // rename→open window. Narrow to 0600 before the write; belt-and-suspenders
        // setAttributes for any pre-existing file being overwritten.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try? data.write(to: respURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: respURL.path)
    }
}
