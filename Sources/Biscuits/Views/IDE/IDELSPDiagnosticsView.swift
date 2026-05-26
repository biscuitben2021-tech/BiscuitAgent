// IDELSPDiagnosticsView.swift — Panel that renders LSP diagnostics for an
// open file: error/warning list + severity badges.
// Location: Sources/Biscuits/v2/Views/IDE/
//
// Kept minimal in the v1 landing of the LSP feature — squiggles overlaid on
// the code editor view are tracked in a follow-up because `CodeEditorAppView`
// is owned by the parallel agent's area of the tree (Views/Apps/) and this
// view ships next to it rather than reaching in.
//
// The view subscribes to `IDEDiagnosticsCache.stream(for:)` via a Task that
// runs for the lifetime of the view, updating a local `@State` snapshot.
// AsyncStream-based observation keeps us out of the `.onReceive(.publisher)`
// trap where the cache would have to expose a Combine publisher.

import SwiftUI

struct IDELSPDiagnosticsView: View {

    /// File this panel watches. Changing this restarts the subscription.
    let relativePath: String

    /// The LSP subsystem. When nil, the view renders an explanatory empty
    /// state — useful when the LSP is disabled or the first boot hasn't
    /// finished yet.
    let languageServer: IDELanguageServer?

    /// Workspace handle — needed to resolve the path to a URI when the
    /// caller already has one on hand. Optional: when nil, the view asks
    /// the language server actor to map the path internally via
    /// `diagnosticsStream(for:)`.
    let workspace: WorkspaceHandle?

    init(
        relativePath: String,
        languageServer: IDELanguageServer?,
        workspace: WorkspaceHandle? = nil
    ) {
        self.relativePath = relativePath
        self.languageServer = languageServer
        self.workspace = workspace
    }

    @State private var diagnostics: [LSPDiagnostic] = []
    @State private var watcher: Task<Void, Never>?

    var body: some View {
        Group {
            if languageServer == nil {
                emptyStateUnavailable
            } else if diagnostics.isEmpty {
                emptyStateClean
            } else {
                diagnosticsList
            }
        }
        .onAppear { startWatching() }
        .onDisappear { stopWatching() }
        .onChange(of: relativePath) { _ in restartWatching() }
    }

    // MARK: - Subviews

    /// Hard cap on how many diagnostic rows the panel will lay out. A
    /// TypeScript file with hundreds of errors used to mount that many
    /// unbounded `Text` views — the panel would stall or blank out per the
    /// SwiftUI anti-patterns documented in the project guardrails (#5: unbounded `Text`,
    /// no upper bound on `ForEach`). The agent-facing tool path already
    /// truncates to 100 in `VMLSPApp`; keep the UI symmetric.
    private static let diagnosticRowCap = 100

    private var diagnosticsList: some View {
        VStack(alignment: .leading, spacing: 4) {
            // BUG FIX: ForEach over LSPDiagnostic relied on Identifiable
            // conformance; two diagnostics from the same server at the same
            // position (e.g. parallel rule firings) can collide and trigger
            // SwiftUI's "ID is not unique" warn-log + dropped row. Index
            // alongside the diagnostic to guarantee row uniqueness.
            ForEach(Array(diagnostics.prefix(Self.diagnosticRowCap).enumerated()), id: \.offset) { _, diagnostic in
                DiagnosticRow(diagnostic: diagnostic)
            }
            if diagnostics.count > Self.diagnosticRowCap {
                Text("+ \(diagnostics.count - Self.diagnosticRowCap) more not shown")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.top, 2)
            }
        }
    }

    private var emptyStateClean: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle")
                .foregroundColor(.green)
            Text("No problems in this file.")
                .foregroundColor(.secondary)
                .font(.caption)
        }
    }

    private var emptyStateUnavailable: some View {
        HStack(spacing: 6) {
            Image(systemName: "slash.circle")
                .foregroundColor(.secondary)
            Text("Language server unavailable.")
                .foregroundColor(.secondary)
                .font(.caption)
        }
    }

    // MARK: - Watcher

    private func startWatching() {
        guard watcher == nil, let server = languageServer else { return }
        let path = relativePath
        let workspace = self.workspace

        // When the caller passed a handle, map the URI here so we can run the
        // subscription without round-tripping through the actor for the URI.
        // When no handle was passed, ask the actor itself — it has its own
        // workspace reference.
        if workspace != nil {
            let uri: String
            do {
                uri = try IDELSPURIMapper.toURI(path, workspace: workspace)
            } catch {
                return
            }
            watcher = Task { [uri] in
                guard let cache = await cacheFromServer(server) else { return }
                for await update in await cache.stream(for: uri) {
                    guard !Task.isCancelled else { return }
                    await MainActor.run { self.diagnostics = update }
                }
            }
            return
        }

        watcher = Task {
            guard let stream = await server.diagnosticsStream(for: path) else { return }
            for await update in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { self.diagnostics = update }
            }
        }
    }

    private func stopWatching() {
        watcher?.cancel()
        watcher = nil
        diagnostics = []
    }

    private func restartWatching() {
        stopWatching()
        startWatching()
    }

    // MARK: - Async helpers (kept out of view body for readability)

    private func cacheFromServer(_ server: IDELanguageServer) async -> IDEDiagnosticsCache? {
        await server.diagnosticsCache
    }
}

// MARK: - Row

private struct DiagnosticRow: View {
    let diagnostic: LSPDiagnostic

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: iconName)
                .foregroundColor(iconColor)
            VStack(alignment: .leading, spacing: 2) {
                // BUG FIX (the project guardrails UI anti-pattern #5): clippy / rust-
                // analyzer diagnostics can be many KB on a single line —
                // `.lineLimit(3)` only controls VISIBLE line count;
                // TextKit still measures the full intrinsic size of the
                // string, which stalls layout on huge inputs. Cap the
                // string BEFORE handing it to Text so the measurement
                // step is bounded.
                let messageCap = 2_048
                let renderedMessage: String = diagnostic.message.count <= messageCap
                    ? diagnostic.message
                    : String(diagnostic.message.prefix(messageCap)) + "…"
                Text(renderedMessage)
                    .font(.body)
                    .lineLimit(3)
                    .truncationMode(.tail)
                HStack(spacing: 8) {
                    Text("\(diagnostic.range.start.line + 1):\(diagnostic.range.start.character + 1)")
                        .foregroundColor(.secondary)
                        .font(.caption)
                    if let source = diagnostic.source {
                        Text(source)
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                    if let code = diagnostic.code {
                        Text(code)
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var iconName: String {
        switch diagnostic.severity {
        case .error: return "xmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .information: return "info.circle.fill"
        case .hint: return "lightbulb"
        }
    }

    private var iconColor: Color {
        switch diagnostic.severity {
        case .error: return .red
        case .warning: return .orange
        case .information: return .blue
        case .hint: return .secondary
        }
    }
}

