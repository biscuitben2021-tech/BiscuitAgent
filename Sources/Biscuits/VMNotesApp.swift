import Foundation

/// Notes app — create, read, and edit documents on the Linux filesystem.
/// GUI: rich text editor with file tabs. Agent: MCP tools for document operations.
/// All file operations go through LinuxBridge -> real Linux VM.
@MainActor
final class VMNotesApp: VMApp, ObservableObject {
    let descriptor = VMAppRegistry.descriptor(for: "notes") ?? VMAppDescriptor(
        id: "notes", name: "Notes", systemImage: "doc.text",
        colorHex: "#F59E0B", category: .productivity,
        isBuiltIn: true, isInstalled: true
    )
    let vmState: VMState
    let bridge: LinuxBridge

    /// The documents directory on the Linux filesystem.
    private let docsDir = "/root/documents"

    @Published var openDocPath: String?
    @Published var openDocContent: String = ""
    @Published var isDirty = false

    var snapshotCapture: EditSnapshotCapture?

    init(vmState: VMState, bridge: LinuxBridge) {
        self.vmState = vmState
        self.bridge = bridge
    }

    func readableState() -> String {
        guard let path = openDocPath else { return "Notes: no document open." }
        return "Notes: editing \(path)\nContent (\(openDocContent.count) chars):\n\(String(openDocContent.prefix(2000)))"
    }

    var providedToolNames: [String] {
        ["notes_create", "notes_open", "notes_read", "notes_edit", "notes_append", "notes_save", "notes_list"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "notes_create", description: "Create a new document with content",
                schema: h.schema(properties: ["name": h.stringProp("Filename, e.g. 'report.md'"),
                    "content": h.stringProp("Initial content")], required: ["name", "content"]), format: format),
            h.tool(name: "notes_open", description: "Open an existing document for editing",
                schema: h.schema(properties: ["path": h.stringProp("File path in documents/")], required: ["path"]), format: format),
            h.tool(name: "notes_read", description: "Read the currently open document",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "notes_edit", description: "Replace specific text in the open document",
                schema: h.schema(properties: ["old_text": h.stringProp("Text to find (exact match)"),
                    "new_text": h.stringProp("Replacement text")], required: ["old_text", "new_text"]), format: format),
            h.tool(name: "notes_append", description: "Append text to the open document",
                schema: h.schema(properties: ["text": h.stringProp("Text to append")], required: ["text"]), format: format),
            h.tool(name: "notes_save", description: "Save the open document",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "notes_list", description: "List all documents in the documents folder",
                schema: h.schema(properties: [:]), format: format),
        ]
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        do {
            switch call.name {
            case "notes_create":
                guard let name = call.arguments["name"]?.stringValue,
                      let content = call.arguments["content"]?.stringValue else { return err(id, "Missing name/content") }
                // Validate the filename: strictly basenames, no slashes,
                // no `..` segments, and no leading dot. Prevents the
                // LLM (or prompt-injected tool output) from writing to
                // arbitrary locations like `../../../root/.ssh/authorized_keys`
                // or `/etc/passwd`. (Fix for H5.)
                guard Self.isValidNotesFilename(name) else {
                    return err(id, "Invalid document name: '\(name)'. Names must not contain slashes, '..', or a leading dot; allowed characters are letters, digits, spaces, and .-_")
                }
                // Task 1 (April 2026): new documents land in
                // `/root/Workspace/Downloads/` by default. Existing
                // documents (the user re-runs notes_create on a name
                // that already lives in `docsDir`) stay in place.
                let downloadsPath = VMFilesApp.downloadsVMPath(filename: name)
                let legacyPath = "\(docsDir)/\(name)"
                let existingInLegacy = (try? await bridge.fileInfo(legacyPath)) != nil
                let path = existingInLegacy ? legacyPath : downloadsPath
                vmState.updateAgentStatus(.writing, task: "Creating \(name)", appID: "notes", file: path)
                try await bridge.writeFile(path, content: content)
                snapshotCapture?.record(filePath: path, operation: "create", toolName: "notes_create", appID: "notes", contentAfter: content)
                openDocPath = path; openDocContent = content; isDirty = false
                vmState.openWindow(appID: "notes", title: name)
                vmState.logActivity(.fileCreated, appID: "notes", title: "Created \(name)")
                vmState.refreshFileTree()
                return ok(id, "Created \(path) (\(content.count) chars)")

            case "notes_open":
                guard let path = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                let content = try await bridge.readFile(path)
                openDocPath = path; openDocContent = content; isDirty = false
                let name = (path as NSString).lastPathComponent
                vmState.openWindow(appID: "notes", title: name)
                return ok(id, "Opened \(path) (\(content.count) chars)")

            case "notes_read":
                guard openDocPath != nil else { return err(id, "No document open. Use notes_open first.") }
                return ok(id, openDocContent)

            case "notes_edit":
                guard openDocPath != nil else { return err(id, "No document open.") }
                guard let old = call.arguments["old_text"]?.stringValue,
                      let new = call.arguments["new_text"]?.stringValue else { return err(id, "Missing old_text/new_text") }
                let count = openDocContent.components(separatedBy: old).count - 1
                guard count == 1 else { return err(id, "Found \(count) occurrences, need exactly 1.") }
                let beforeContent = openDocContent
                vmState.updateAgentStatus(.writing, task: "Editing document", appID: "notes", file: openDocPath)
                openDocContent = openDocContent.replacingOccurrences(of: old, with: new)
                isDirty = true
                if let path = openDocPath {
                    snapshotCapture?.record(filePath: path, operation: "edit", toolName: "notes_edit", appID: "notes", contentBefore: beforeContent, contentAfter: openDocContent)
                }
                return ok(id, "Replaced text in \(openDocPath ?? "document")")

            case "notes_append":
                guard openDocPath != nil else { return err(id, "No document open.") }
                guard let text = call.arguments["text"]?.stringValue else { return err(id, "Missing text") }
                let beforeContent = openDocContent
                vmState.updateAgentStatus(.writing, task: "Appending to document", appID: "notes", file: openDocPath)
                openDocContent += text; isDirty = true
                if let path = openDocPath {
                    snapshotCapture?.record(filePath: path, operation: "append", toolName: "notes_append", appID: "notes", contentBefore: beforeContent, contentAfter: openDocContent)
                }
                return ok(id, "Appended \(text.count) chars")

            case "notes_save":
                guard let path = openDocPath else { return err(id, "No document open.") }
                let beforeContent = await snapshotCapture?.readBeforeContent(path: path)
                try await bridge.writeFile(path, content: openDocContent)
                snapshotCapture?.record(filePath: path, operation: "write", toolName: "notes_save", appID: "notes", contentBefore: beforeContent, contentAfter: openDocContent)
                isDirty = false
                vmState.logActivity(.fileModified, appID: "notes", title: "Saved \(path)")
                return ok(id, "Saved \(path)")

            case "notes_list":
                let nodes = try await bridge.listDirectory(docsDir)
                let list = nodes.map { "\($0.isDirectory ? "[dir]" : "[doc]") \($0.name)" }
                return ok(id, list.isEmpty ? "No documents yet." : list.joined(separator: "\n"))

            default: return err(id, "Unknown notes tool")
            }
        } catch { return err(id, error.localizedDescription) }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "notes_create": return "Create document: \(call.arguments["name"]?.stringValue ?? "")"
        case "notes_edit": return "Edit open document"
        default: return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["notes_read", "notes_list"].contains(toolName)
    }

    /// Notes filenames must be basenames only — no path separators, no
    /// `..` parent-dir traversal, and no leading dot (which would create
    /// hidden files outside the app's discovery surface). Whitelisted
    /// character set matches what the notes UI can display without escaping.
    private static func isValidNotesFilename(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 255 else { return false }
        if name.contains("/") || name.contains("\\") { return false }
        if name == "." || name == ".." || name.hasPrefix(".") { return false }
        // Reject explicit parent-dir fragments anywhere in the name.
        if name.contains("..") { return false }
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._- ")
        return name.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private func ok(_ id: String, _ c: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: c) }
    private func err(_ id: String, _ m: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: "Error: \(m)", isError: true) }
}
