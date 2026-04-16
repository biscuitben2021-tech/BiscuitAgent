import Foundation

/// History app — a timeline of every file edit the agent has performed.
/// GUI: split-view with timeline sidebar + diff viewer + revert controls.
/// Agent: MCP tools for querying and reverting edit history.
@MainActor
final class VMHistoryApp: VMApp, ObservableObject {
    let descriptor = VMAppRegistry.descriptor(for: "history") ?? VMAppDescriptor(
        id: "history", name: "History", systemImage: "clock.arrow.circlepath",
        colorHex: "#A78BFA", category: .productivity,
        isBuiltIn: true, isInstalled: true
    )
    let vmState: VMState
    let snapshotStore: EditSnapshotStore
    let bridge: LinuxBridge

    @Published var snapshots: [EditSnapshot] = []
    @Published var selectedSnapshotID: String?
    @Published var filterMode: FilterMode = .all
    @Published var filterValue: String = ""

    enum FilterMode: String, CaseIterable {
        case all, file, tool
    }

    var selectedSnapshot: EditSnapshot? {
        guard let id = selectedSnapshotID else { return nil }
        return snapshots.first { $0.id == id }
    }

    init(vmState: VMState, snapshotStore: EditSnapshotStore, bridge: LinuxBridge) {
        self.vmState = vmState
        self.snapshotStore = snapshotStore
        self.bridge = bridge
        refresh()
    }

    func onOpen(windowID: UUID) { refresh() }

    func refresh() {
        guard snapshotStore.isAvailable else {
            snapshots = []
            selectedSnapshotID = nil
            return
        }
        switch filterMode {
        case .all:
            snapshots = snapshotStore.allSnapshots(limit: 500)
        case .file:
            snapshots = filterValue.isEmpty
                ? snapshotStore.allSnapshots(limit: 500)
                : snapshotStore.snapshots(forFile: filterValue, limit: 500)
        case .tool:
            snapshots = filterValue.isEmpty
                ? snapshotStore.allSnapshots(limit: 500)
                : snapshotStore.search(query: filterValue, limit: 500)
        }
    }

    func readableState() -> String {
        guard snapshotStore.isAvailable else {
            return "History: unavailable because the snapshot database could not be initialized."
        }
        let count = snapshotStore.snapshotCount()
        if count == 0 { return "History: no edits recorded yet." }
        var lines = ["History: \(count) edit snapshot(s)"]
        for snap in snapshots.prefix(10) {
            let time = Self.shortTime(snap.timestamp)
            lines.append("  [\(time)] \(snap.operation) \(snap.fileName) via \(snap.toolName)")
        }
        if count > 10 { lines.append("  ... and \(count - 10) more") }
        return lines.joined(separator: "\n")
    }

    // MARK: - Revert

    func revertFile(to snapshot: EditSnapshot, useBefore: Bool) async throws {
        let content: String
        if useBefore {
            guard let c = snapshot.contentBefore else { throw RevertError.noContent }
            content = c
        } else {
            guard let c = snapshot.contentAfter else { throw RevertError.noContent }
            content = c
        }
        let currentContent = try? await bridge.readFile(snapshot.filePath)
        try await bridge.writeFile(snapshot.filePath, content: content)
        // Record the revert itself as a snapshot
        let seq = snapshotStore.nextSequenceNum()
        let revertSnap = EditSnapshot(
            filePath: snapshot.filePath,
            operation: "revert",
            toolName: "history_revert",
            appID: "history",
            contentBefore: currentContent,
            contentAfter: content,
            metadata: ["revertedToSnapshot": snapshot.id, "revertedTo": useBefore ? "before" : "after"],
            sequenceNum: seq
        )
        snapshotStore.record(revertSnap)
        vmState.logActivity(.fileModified, appID: "history", title: "Reverted \(snapshot.fileName)")
        vmState.refreshFileTree()
        refresh()
    }

    enum RevertError: LocalizedError {
        case noContent
        var errorDescription: String? { "No content available to revert to." }
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] {
        ["history_timeline", "history_file", "history_diff", "history_revert", "history_search", "history_snapshot"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "history_timeline", description: "Get the global edit timeline showing all file changes the agent has made",
                schema: h.schema(properties: [
                    "limit": h.intProp("Max entries to return (default: 50)"),
                ]), format: format),
            h.tool(name: "history_file", description: "Get the edit history for a specific file path",
                schema: h.schema(properties: [
                    "path": h.stringProp("File path to query"),
                    "limit": h.intProp("Max entries (default: 50)"),
                ], required: ["path"]), format: format),
            h.tool(name: "history_diff", description: "Show the unified diff for a specific edit snapshot",
                schema: h.schema(properties: [
                    "snapshot_id": h.stringProp("Snapshot ID"),
                ], required: ["snapshot_id"]), format: format),
            h.tool(name: "history_revert", description: "Revert a file to its state before or after a specific edit snapshot",
                schema: h.schema(properties: [
                    "snapshot_id": h.stringProp("Snapshot ID to revert to"),
                    "to": h.stringProp("'before' or 'after' — which state to restore (default: before)"),
                ], required: ["snapshot_id"]), format: format),
            h.tool(name: "history_search", description: "Search edit snapshots by file path, tool name, or operation",
                schema: h.schema(properties: [
                    "query": h.stringProp("Search term"),
                    "limit": h.intProp("Max results (default: 50)"),
                ], required: ["query"]), format: format),
            h.tool(name: "history_snapshot", description: "Get full details of a specific edit snapshot including content",
                schema: h.schema(properties: [
                    "snapshot_id": h.stringProp("Snapshot ID"),
                ], required: ["snapshot_id"]), format: format),
        ]
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        guard snapshotStore.isAvailable else {
            return err(id, "History is unavailable because the snapshot database could not be initialized.")
        }
        switch call.name {
        case "history_timeline":
            let limit = call.arguments["limit"]?.intValue ?? 50
            let snaps = snapshotStore.allSnapshots(limit: limit)
            if snaps.isEmpty { return ok(id, "No edit history yet.") }
            let lines = snaps.map { s in
                "[\(Self.shortTime(s.timestamp))] \(s.operation.uppercased()) \(s.filePath) via \(s.toolName) (id: \(s.id))"
            }
            return ok(id, "Edit Timeline (\(snaps.count) entries):\n" + lines.joined(separator: "\n"))

        case "history_file":
            guard let path = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
            let limit = call.arguments["limit"]?.intValue ?? 50
            let snaps = snapshotStore.snapshots(forFile: path, limit: limit)
            if snaps.isEmpty { return ok(id, "No edit history for \(path).") }
            let lines = snaps.map { s in
                "[\(Self.shortTime(s.timestamp))] \(s.operation) via \(s.toolName) (id: \(s.id))"
            }
            return ok(id, "History for \(path) (\(snaps.count) entries):\n" + lines.joined(separator: "\n"))

        case "history_diff":
            guard let snapID = call.arguments["snapshot_id"]?.stringValue else { return err(id, "Missing snapshot_id") }
            guard let snap = snapshotStore.snapshot(id: snapID) else { return err(id, "Snapshot not found.") }
            return ok(id, snap.unifiedDiff())

        case "history_revert":
            guard let snapID = call.arguments["snapshot_id"]?.stringValue else { return err(id, "Missing snapshot_id") }
            guard let snap = snapshotStore.snapshot(id: snapID) else { return err(id, "Snapshot not found.") }
            let useBefore = (call.arguments["to"]?.stringValue ?? "before") == "before"
            do {
                try await revertFile(to: snap, useBefore: useBefore)
                let state = useBefore ? "before" : "after"
                return ok(id, "Reverted \(snap.filePath) to state \(state) snapshot \(snapID)")
            } catch {
                return err(id, error.localizedDescription)
            }

        case "history_search":
            guard let query = call.arguments["query"]?.stringValue else { return err(id, "Missing query") }
            let limit = call.arguments["limit"]?.intValue ?? 50
            let snaps = snapshotStore.search(query: query, limit: limit)
            if snaps.isEmpty { return ok(id, "No results for '\(query)'.") }
            let lines = snaps.map { s in
                "[\(Self.shortTime(s.timestamp))] \(s.operation) \(s.filePath) via \(s.toolName) (id: \(s.id))"
            }
            return ok(id, "Search results (\(snaps.count)):\n" + lines.joined(separator: "\n"))

        case "history_snapshot":
            guard let snapID = call.arguments["snapshot_id"]?.stringValue else { return err(id, "Missing snapshot_id") }
            guard let snap = snapshotStore.snapshot(id: snapID) else { return err(id, "Snapshot not found.") }
            var detail = """
            Snapshot: \(snap.id)
            File: \(snap.filePath)
            Operation: \(snap.operation)
            Tool: \(snap.toolName)
            App: \(snap.appID)
            Time: \(snap.timestamp)
            Sequence: \(snap.sequenceNum)
            """
            if let before = snap.contentBefore {
                detail += "\n\n--- Content Before (\(before.count) chars) ---\n\(String(before.prefix(2000)))"
                if before.count > 2000 { detail += "\n... (truncated)" }
            }
            if let after = snap.contentAfter {
                detail += "\n\n--- Content After (\(after.count) chars) ---\n\(String(after.prefix(2000)))"
                if after.count > 2000 { detail += "\n... (truncated)" }
            }
            return ok(id, detail)

        default:
            return err(id, "Unknown history tool")
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "history_timeline": return "View edit timeline"
        case "history_file": return "View history for \(call.arguments["path"]?.stringValue ?? "file")"
        case "history_revert": return "Revert file to previous state"
        default: return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName != "history_revert"
    }

    // MARK: - Helpers

    private func ok(_ id: String, _ c: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: c) }
    private func err(_ id: String, _ m: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: "Error: \(m)", isError: true) }

    static func shortTime(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: date)
    }

    static func relativeDate(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        let fmt = DateFormatter()
        fmt.dateFormat = "MMM d"
        return fmt.string(from: date)
    }
}
