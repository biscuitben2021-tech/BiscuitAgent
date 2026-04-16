import Foundation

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
        guard let data = try? Data(contentsOf: requestURL) else { return }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let toolName = obj["tool"] as? String else {
            // Malformed request — write a structured error response so the
            // python side doesn't hang forever.
            writeResponse(for: requestURL, content: "Malformed CodeAct RPC request", isError: true, toolCallID: "")
            return
        }
        let argsAny = obj["args"] as? [String: Any] ?? [:]
        var args: [String: ToolValue] = [:]
        for (k, v) in argsAny {
            args[k] = ToolValue.from(jsonObject: v)
        }
        let call = ToolCall(name: toolName, arguments: args)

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
        try? data.write(to: respURL, options: .atomic)
    }
}
