// LSPSettingsView.swift — Settings panel for the LSP (Language Server
// Protocol) subsystem. Master toggle + status readout of which servers
// are installed on the host.
// Location: Sources/Biscuits/v2/Views/Settings/

import SwiftUI

struct LSPSettingsView: View {
    @ObservedObject var settingsStore: BiscuitsSettingsStore

    var body: some View {
        Form {
            Section {
                Toggle("Enable Language Server Protocol",
                       isOn: $settingsStore.settings.enableLSP)
                    .help("When enabled, opening a source file in the IDE spawns the appropriate language server for diagnostics, hover, and go-to-definition. The agent can also call lsp_* tools to navigate code by symbol rather than grep.")

                if settingsStore.settings.enableLSP {
                    Text("The IDE surfaces type errors and hover tooltips; the agent gains access to 8 LSP-backed MCP tools.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("LSP is disabled. The code editor still works, but without diagnostics, hover, or symbol navigation.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } header: {
                Label("Language Intelligence", systemImage: "text.book.closed")
            }

            if settingsStore.settings.enableLSP {
                Section {
                    InstalledServersRow()
                } header: {
                    Label("Installed Servers", systemImage: "shippingbox")
                } footer: {
                    Text("Biscuits uses these binaries on the host Mac when available. To install missing servers, use Homebrew, npm -g, or the language's standard toolchain.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .frame(maxWidth: 540)
    }
}

private struct InstalledServersRow: View {
    private let languages: [(language: String, displayName: String)] = [
        ("python",     "Python (pyright)"),
        ("typescript", "TypeScript / JavaScript (vtsls)"),
        ("rust",       "Rust (rust-analyzer)"),
        ("go",         "Go (gopls)"),
        ("cpp",        "C / C++ (clangd)"),
        ("swift",      "Swift (sourcekit-lsp)")
    ]

    // BUG FIX (HIGH): cache the binary-path lookups in `@State`. The
    // previous body called `IDELSPServerRegistry.binaryPath(for:)` inline
    // for each row, and that lookup spawns subprocesses (`xcrun -f` /
    // `which`). Every Settings panel rebody (every store publish, every
    // tab switch) re-spawned 6 subprocesses synchronously on the main
    // actor. Populate the map once in `.task` (off-main) instead.
    @State private var binaryPaths: [String: String?] = [:]
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(languages, id: \.language) { entry in
                HStack(spacing: 8) {
                    let path = binaryPaths[entry.language] ?? nil
                    Image(systemName: path != nil ? "checkmark.circle.fill" : "minus.circle")
                        .foregroundColor(path != nil ? .green : (loaded ? .secondary : .secondary.opacity(0.4)))
                    Text(entry.displayName)
                    Spacer()
                    if let path {
                        Text(path)
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text(loaded ? "not installed" : "checking…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .task { await populateBinaryPaths() }
    }

    private func populateBinaryPaths() async {
        // Run the subprocess-spawning lookup off-main so the Settings
        // panel doesn't stall while `xcrun -f`/`which` resolve. The
        // captured copy lets the closure-side work proceed without
        // touching `self` until we hop back to MainActor for the write.
        let languagesCopy = languages
        let resolved: [String: String?] = await Task.detached(priority: .userInitiated) {
            var out: [String: String?] = [:]
            for entry in languagesCopy {
                out[entry.language] = IDELSPServerRegistry.binaryPath(for: entry.language)
            }
            return out
        }.value
        await MainActor.run {
            binaryPaths = resolved
            loaded = true
        }
    }
}
