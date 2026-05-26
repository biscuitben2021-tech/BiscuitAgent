// IDELSPDoctorView.swift — Surface which language servers are installed,
// which are missing, and the canonical install command for each.
// Location: Sources/Biscuits/v2/Views/IDE/
//
// The user has no way today to discover which language servers are present
// on their machine. This panel iterates `IDELSPServerRegistry.allRegistered`
// (plus the swift special case), probes each binary via `binaryPath(for:)`,
// and renders a green/red status row per language with a one-tap copy of
// the install command for missing entries.
//
// Design notes (per the project guardrails SwiftUI anti-pattern catalogue):
//   * Primitive views only — no `Canvas`, no `TimelineView`, no per-row
//     animation modifier. Status icons are SF Symbols.
//   * Diagnosis runs once on appear. The probe spawns `xcrun -f` and `env
//     which` per language (very tiny processes), but it's still I/O so we
//     do it inside a `Task` and update `@State` — never on the body path.
//   * Refresh button re-runs the probe. Useful after a fresh `npm install`
//     in a terminal — the user clicks Refresh and the row flips green.
//   * Empty bounds guard: explicit `.frame(maxWidth: .infinity)` on the
//     scroll content so the view never collapses to zero width when its
//     parent over-allocates.

import SwiftUI

struct IDELSPDoctorView: View {

    @State private var statuses: [IDELSPInstallStatus] = []
    @State private var isProbing: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(statuses) { status in
                        DoctorRow(status: status)
                    }
                    if statuses.isEmpty && !isProbing {
                        Text("No registered language servers — that's a bug. Check IDELSPServerRegistry.allRegistered.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.vertical, 8)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            if statuses.isEmpty { runProbe() }
        }
    }

    // MARK: - Subviews

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Language Server Doctor")
                    .font(.headline)
                Text(summaryLine)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button(action: runProbe) {
                if isProbing {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .disabled(isProbing)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    private var summaryLine: String {
        // BUG FIX: previously rendered "Probing…" whenever statuses was
        // empty, even after the probe finished with zero results — leaving
        // the header stuck on "Probing…" indefinitely. Drive the summary
        // off `isProbing` so a finished-but-empty probe surfaces honestly.
        if isProbing && statuses.isEmpty { return "Probing…" }
        if statuses.isEmpty { return "No language servers found." }
        let installed = statuses.filter(\.installed).count
        let total = statuses.count
        return "\(installed) of \(total) language servers installed."
    }

    // MARK: - Actions

    private func runProbe() {
        guard !isProbing else { return }
        isProbing = true
        Task.detached(priority: .userInitiated) {
            // diagnoseInstalledServers dispatches subprocess work off-main
            // internally if called from the main thread.
            let result = IDELSPServerRegistry.diagnoseInstalledServers()
            await MainActor.run {
                self.statuses = result
                self.isProbing = false
            }
        }
    }
}

// MARK: - Row

private struct DoctorRow: View {
    let status: IDELSPInstallStatus

    @State private var copiedJustNow: Bool = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: status.installed ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundColor(status.installed ? .green : .red)
                .frame(width: 18, alignment: .leading)
                .accessibilityLabel(status.installed ? "installed" : "not installed")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(status.language)
                        .font(.body.monospaced())
                        .foregroundColor(.primary)
                    Text("·")
                        .foregroundColor(.secondary)
                    Text(status.binary)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                }
                if status.installed, let path = status.resolvedPath {
                    Text(path)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else if !status.installed && !status.installCommand.isEmpty {
                    HStack(spacing: 6) {
                        Text(status.installCommand)
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                        Button(action: copyInstallCommand) {
                            Image(systemName: copiedJustNow ? "checkmark" : "doc.on.doc")
                                .imageScale(.small)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Copy install command")
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(rowBackground)
        .cornerRadius(6)
    }

    private var rowBackground: Color {
        status.installed
            ? Color.green.opacity(0.06)
            : Color.red.opacity(0.06)
    }

    private func copyInstallCommand() {
        guard !status.installCommand.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(status.installCommand, forType: .string)
        copiedJustNow = true
        // Brief visual feedback then revert. Single Task, no per-frame
        // re-render — fits the SwiftUI anti-pattern rules in the project guardrails.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copiedJustNow = false
        }
    }
}

#if DEBUG
struct IDELSPDoctorView_Previews: PreviewProvider {
    static var previews: some View {
        IDELSPDoctorView()
            .frame(width: 520, height: 600)
    }
}
#endif
