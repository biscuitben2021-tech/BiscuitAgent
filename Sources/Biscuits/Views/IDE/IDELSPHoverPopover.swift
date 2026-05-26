// IDELSPHoverPopover.swift — Tooltip that renders the hover result for an
// identifier under the cursor.
// Location: Sources/Biscuits/v2/Views/IDE/
//
// This view is designed to be attached via `.popover(isPresented:...)`
// wherever the editor reports a hover request from the user. In the v1 of
// the LSP feature we don't yet have a SwiftUI-native cursor-hover hook in
// the code editor (that view is owned by the parallel agent's area of the
// tree), so the popover is exposed as a self-contained view that can be
// invoked from any IDE UI that wants it.

import SwiftUI

struct IDELSPHoverPopover: View {

    /// Optional precomputed hover content. Passing this in skips the async
    /// fetch — useful when the caller already has the content (e.g. the
    /// agent's `lsp_hover` tool returned it).
    let prefetched: LSPHover?

    /// Parameters for an on-demand fetch. Ignored if `prefetched` is set.
    let relativePath: String?
    let line: Int?
    let character: Int?
    let languageServer: IDELanguageServer?

    @State private var hover: LSPHover?
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    init(prefetched: LSPHover) {
        self.prefetched = prefetched
        self.relativePath = nil
        self.line = nil
        self.character = nil
        self.languageServer = nil
    }

    init(
        relativePath: String,
        line: Int,
        character: Int,
        languageServer: IDELanguageServer?
    ) {
        self.prefetched = nil
        self.relativePath = relativePath
        self.line = line
        self.character = character
        self.languageServer = languageServer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let hover = effectiveHover() {
                // BUG FIX (the project guardrails UI anti-pattern #5): LSP hover content
                // is normally small but nothing in the protocol guarantees
                // it — some language servers return long markdown docs.
                // Combined with `.fixedSize(vertical: true)` an unbounded
                // hover stalls the layout pipeline. Cap at 16 KB which is
                // far larger than any reasonable hover entry.
                let hoverTextCap = 16_384
                let renderedHover: String = hover.contents.count <= hoverTextCap
                    ? hover.contents
                    : String(hover.contents.prefix(hoverTextCap)) + "\n\n[Hover truncated — \(hover.contents.count) chars total.]"
                Text(renderedHover)
                    .font(.system(.body, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
            } else if isLoading {
                ProgressView()
            } else if let errorMessage {
                Text(errorMessage)
                    .foregroundColor(.red)
                    .font(.caption)
            } else {
                Text("(no hover information)")
                    .foregroundColor(.secondary)
                    .font(.caption)
            }
        }
        .padding(8)
        .frame(minWidth: 200, maxWidth: 480, alignment: .leading)
        // BUG FIX: spawn the hover fetch via `.task` rather than
        // `.onAppear { Task { ... } }`. `.task` auto-cancels when the
        // view disappears, so a slow language server doesn't leave a
        // detached Task running after the popover is dismissed (and
        // then writing into stale `@State`). The cancellation guards
        // below short-circuit the MainActor hops if the user dismissed
        // mid-flight.
        .task(id: hoverTaskKey) {
            await fetchIfNeeded()
        }
    }

    private func effectiveHover() -> LSPHover? {
        prefetched ?? hover
    }

    /// Identity key so `.task(id:)` re-runs when the caller swaps in a
    /// different position. Avoids stale results from a previous hover
    /// being shown after the cursor moves.
    private var hoverTaskKey: String {
        if prefetched != nil { return "prefetched" }
        return "\(relativePath ?? "")#\(line ?? -1):\(character ?? -1)"
    }

    private func fetchIfNeeded() async {
        guard prefetched == nil else { return }
        guard let server = languageServer,
              let path = relativePath,
              let line, let character else { return }
        isLoading = true
        errorMessage = nil
        do {
            let result = try await server.hover(relativePath: path, line: line, character: character)
            // Guard against the popover being dismissed mid-flight —
            // `.task` will have cancelled us already in that case.
            guard !Task.isCancelled else { return }
            self.hover = result
            self.isLoading = false
        } catch {
            guard !Task.isCancelled else { return }
            self.errorMessage = error.localizedDescription
            self.isLoading = false
        }
    }
}
