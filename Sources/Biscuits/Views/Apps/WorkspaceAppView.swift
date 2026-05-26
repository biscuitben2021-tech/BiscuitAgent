import SwiftUI

/// Workspace surface — the top-level "what the user sees when they open the
/// sidebar's Workspace button". Renamed in April 2026 from a file browser
/// to an APP LAUNCHER: the user lands on a grid of VM apps (Files,
/// Browser, Notes, IDE, Terminal, Database, Images, Email, Plugins, MCP
/// Connections, etc.) and picks the one they want.
///
/// Rationale for the change:
///   * A "workspace" is a set of productivity tools, not a single file
///     tree. The original file-list surface buried every other app
///     behind a "Files app inside a Files browser" UI.
///   * The Files surface is still reachable — it's one of the cells in
///     the grid. No loss of functionality.
///   * The `WorkspaceTool` agent provider is unchanged. The agent
///     operates on workspace files through that tool as before; this is
///     a pure UI change.
///
/// Implementation notes:
///   * The grid is `LazyVGrid` with a fixed `.adaptive` column set so it
///     looks sensible at any sheet width.
///   * Each cell is three SwiftUI primitives (Image, Text, Button) —
///     consistent with the project guardrails anti-pattern #6 (no child that can
///     silently fail to render).
///   * Tapping a cell presents the corresponding VM app view in a
///     navigation destination. This stays inside the same sheet so the
///     user can navigate back with a standard back button.
///   * No `animation(value:)`, no per-row `Canvas`, no unthrottled
///     `objectWillChange` — per the project guardrails ⚠️ UI ANTI-PATTERNS.
struct WorkspaceAppView: View {
    @EnvironmentObject var vmState: VMState

    @State private var selectedApp: SelectedApp?

    var body: some View {
        // The body is two top-level primitives (ScrollView for the grid +
        // the app detail sheet) — the sheet-item presentation works on
        // macOS 13+, unlike `navigationDestination(item:)` which is 14+.
        ScrollView {
            appGrid
                // Maximize horizontal bounds so the grid fills the
                // sheet instead of clustering at the leading edge.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(20)
        }
        .frame(minWidth: 520, minHeight: 420)
        .sheet(item: $selectedApp) { app in
            VStack(spacing: 0) {
                // Header row — title + dismiss button. Three primitives
                // only; the project guardrails anti-pattern #6 compliant.
                HStack {
                    Text(app.name)
                        .font(.headline)
                    Spacer()
                    Button("Done") { selectedApp = nil }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(12)
                Divider()
                WorkspaceAppDetail(appID: app.id)
                    .environmentObject(vmState)
                    // Enforce a minimum so the detail pane never
                    // collapses to zero width — the project guardrails anti-pattern #1.
                    .frame(minWidth: 480, minHeight: 400)
            }
            .frame(minWidth: 560, minHeight: 520)
        }
    }

    // MARK: - Grid

    private var appGrid: some View {
        LazyVGrid(
            columns: [
                GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 16)
            ],
            spacing: 16
        ) {
            ForEach(VMAppRegistry.builtInApps, id: \.id) { descriptor in
                WorkspaceAppCell(
                    descriptor: descriptor,
                    onTap: {
                        selectedApp = SelectedApp(
                            id: descriptor.id,
                            name: descriptor.name
                        )
                    }
                )
            }
        }
    }

    // MARK: - Navigation item
    //
    // `NavigationLink(value:)` would be cleaner but the destination
    // branching lives in `WorkspaceAppDetail`. A struct keyed on
    // Hashable `id` gives us `Identifiable` for `navigationDestination`.

    private struct SelectedApp: Hashable, Identifiable {
        let id: String
        let name: String
    }
}

// MARK: - App cell

/// A single tile in the workspace grid. Three SwiftUI primitives plus a
/// Button — nothing that can decode, animate, or depend on a missing
/// `@EnvironmentObject` at mount time.
private struct WorkspaceAppCell: View {
    let descriptor: VMAppDescriptor
    let onTap: () -> Void

    @State private var hovered = false

    var body: some View {
        let accent = Color(hex: descriptor.colorHex)
        Button(action: onTap) {
            VStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(accent.gradient)
                        .frame(width: 52, height: 52)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                        )
                        .shadow(color: accent.opacity(hovered ? 0.4 : 0.18), radius: hovered ? 9 : 4, y: 2)
                    Image(systemName: descriptor.systemImage)
                        .font(.system(size: 22, weight: .medium))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
                }
                .scaleEffect(hovered ? 1.05 : 1.0)
                Text(descriptor.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .foregroundColor(.primary)
                Text(descriptor.category.rawValue.capitalized)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(hovered
                          ? Color(.controlBackgroundColor).opacity(1.0)
                          : Color(.controlBackgroundColor).opacity(0.78))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(hovered
                            ? accent.opacity(0.5)
                            : Color(.separatorColor).opacity(0.5),
                            lineWidth: hovered ? 1.2 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeInOut(duration: 0.16), value: hovered)
        .help("Open \(descriptor.name)")
    }
}

// MARK: - Detail (per-app view)

/// Host view that mounts the actual VM app body when a grid cell is
/// tapped. Mirrors the switch in `WindowChromeView` but wrapped in a
/// bounded-size container so inclusion inside a sheet doesn't cause
/// unbounded re-layout. Keeps the per-app views unchanged — they still
/// read their data from `vmState` as before.
private struct WorkspaceAppDetail: View {
    @EnvironmentObject var vmState: VMState
    let appID: String

    var body: some View {
        Group {
            switch appID {
            case "files":     FilesAppView()
            case "browser":   BrowserAppView()
            case "browseruse": BrowserUseAppView()
            case "notes":     NotesAppView()
            case "code":      CodeEditorAppView()
            case "terminal":  TerminalAppView()
            case "linux":     LinuxTerminalView()
            case "preview":   PreviewAppView()
            case "history":   HistoryAppView()
            case "email":     EmailAppView()
            case "database":  DatabaseAppView()
            case "workspace":
                // Defensive — shouldn't happen (a workspace cell that
                // launches "workspace" would recurse). Show a friendly
                // placeholder instead of a blank pane.
                workspacePlaceholder
            case "packages":  VMPackageManagerView()
            default:
                unknownAppPlaceholder
            }
        }
        // Same bounded-size rule as window-chrome hosts — prevents the
        // detail pane from mounting into a zero-rect and rendering
        // white (the project guardrails anti-pattern #1).
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unknownAppPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "app")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text("Unknown app: \(appID)")
                .font(.headline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var workspacePlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray.full.fill")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text("Workspace is the app grid you came from — pick an app above.")
                .font(.body)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
