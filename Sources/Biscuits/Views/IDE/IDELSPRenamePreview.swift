// IDELSPRenamePreview.swift — Confirm UI for `lsp_rename` and
// `lsp_code_action`. Shows the list of files that will change and a
// per-file inline preview of the edits BEFORE anything is applied.
// Location: Sources/Biscuits/v2/Views/IDE/
//
// The rename/code_action tools are .confirm-tier per the permission matrix.
// This view renders the `LSPWorkspaceEdit` returned by the server and
// exposes Accept / Reject callbacks — the caller only applies the edit
// after Accept. Rejection is a clean no-op; the server-side state is
// untouched because rename/code_action NEVER mutates files directly.

import SwiftUI

struct IDELSPRenamePreview: View {

    /// The edit to preview. `totalEdits == 0` renders an explanatory empty
    /// state; the caller should still offer Reject so the user can close
    /// the dialog cleanly.
    let edit: LSPWorkspaceEdit

    /// Workspace handle for rendering URIs as workspace-relative paths.
    let workspace: WorkspaceHandle?

    /// Callback invoked when the user taps Accept. The caller applies the
    /// edit to disk (or delegates to whatever actually owns the buffers).
    let onAccept: () -> Void

    /// Callback invoked when the user taps Reject or cancels the dialog.
    let onReject: () -> Void

    @State private var expandedURIs: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            Divider()

            if edit.totalEdits == 0 {
                emptyState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(edit.affectedURIs, id: \.self) { uri in
                            fileCard(uri: uri)
                        }
                    }
                }
            }

            Divider()

            buttonRow
        }
        .padding(16)
        .frame(minWidth: 480, minHeight: 320)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "pencil.circle")
                    .foregroundColor(.accentColor)
                Text("Rename preview")
                    .font(.headline)
            }
            Text("\(edit.affectedURIs.count) file\(edit.affectedURIs.count == 1 ? "" : "s"), \(edit.totalEdits) edit\(edit.totalEdits == 1 ? "" : "s")")
                .foregroundColor(.secondary)
                .font(.caption)
        }
    }

    private var emptyState: some View {
        HStack {
            Image(systemName: "info.circle")
                .foregroundColor(.secondary)
            Text("The language server produced no rename preview. The symbol may not be renameable from this position.")
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Per-file cards

    /// Hard cap on edits rendered per expanded file. A massive rename
    /// (e.g. renaming a common identifier across a project) can produce
    /// thousands of edits per file; mounting that many HStacks inside an
    /// unbounded ForEach stalls layout. Mirrors anti-pattern #5 in
    /// the project guardrails.
    private static let perFileEditCap = 200

    private func fileCard(uri: String) -> some View {
        let edits = edit.changes[uri] ?? []
        let isExpanded = expandedURIs.contains(uri)
        let relative = IDELSPURIMapper.workspaceRelativePath(fromURI: uri, workspace: workspace) ?? uri
        let cappedEdits = Array(edits.prefix(Self.perFileEditCap))
        let overflowCount = max(0, edits.count - cappedEdits.count)

        return VStack(alignment: .leading, spacing: 4) {
            Button(action: { toggleExpanded(uri: uri) }) {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .foregroundColor(.secondary)
                    Text(relative)
                        .font(.system(.body, design: .monospaced))
                    Spacer()
                    Text("\(edits.count)")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(cappedEdits.enumerated()), id: \.offset) { _, edit in
                        editLine(edit: edit)
                    }
                    if overflowCount > 0 {
                        Text("+ \(overflowCount) more edits in this file not shown")
                            .foregroundColor(.secondary)
                            .font(.caption)
                            .padding(.top, 2)
                    }
                }
                .padding(.leading, 16)
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(6)
    }

    /// Anti-pattern #5 guard for `newText`. A rename's replacement is
    /// short, but a code-action insertion can carry a multi-KB block.
    private static let newTextCap = 256

    private func editLine(edit: LSPTextEdit) -> some View {
        let raw = edit.newText
        let rendered = raw.count <= Self.newTextCap
            ? raw
            : String(raw.prefix(Self.newTextCap)) + "… [+\(raw.count - Self.newTextCap) chars]"
        return HStack(alignment: .top, spacing: 8) {
            Text("\(edit.range.start.line + 1):\(edit.range.start.character + 1)")
                .foregroundColor(.secondary)
                .font(.system(.caption, design: .monospaced))
                .frame(width: 60, alignment: .leading)
            Text("→ \"\(rendered)\"")
                .font(.system(.caption, design: .monospaced))
                .lineLimit(3)
                .truncationMode(.tail)
        }
    }

    // MARK: - Buttons

    private var buttonRow: some View {
        HStack {
            Spacer()
            Button("Reject", action: onReject)
                .keyboardShortcut(.cancelAction)
            Button("Apply", action: onAccept)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(edit.totalEdits == 0)
        }
    }

    private func toggleExpanded(uri: String) {
        if expandedURIs.contains(uri) {
            expandedURIs.remove(uri)
        } else {
            expandedURIs.insert(uri)
        }
    }
}
