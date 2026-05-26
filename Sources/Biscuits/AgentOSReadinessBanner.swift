// AgentOSReadinessBanner.swift — Small banner that appears at the top of
// the chat/desktop when AgentOS isn't ready. Replaces the silent-fail mode
// the Linux VM backend used to have (where the user had no feedback that
// the backend was missing).
// Location: Sources/Biscuits/v2/
//
// Kept tiny and dismissible so it doesn't get in the way during normal
// operation. Only shown when `bridge.isReady == false` or the root
// directory is missing.

import SwiftUI

@MainActor
struct AgentOSReadinessBanner: View {
    @EnvironmentObject var vmState: VMState
    @State private var rootExists: Bool = true
    @State private var isDismissed: Bool = false
    @State private var isFixing: Bool = false
    @Binding var showHealth: Bool

    private var bridge: LinuxBridge? { vmState.linuxBridge }

    private var shouldShow: Bool {
        guard !isDismissed else { return false }
        // HIGH fix (deep-bug-hunt): also show when bridge is nil (not just
        // when bridge.isReady == false). Previously bridge == nil evaluated
        // to nil == false which is false, hiding the banner entirely when
        // the bridge wasn't wired yet.
        if bridge == nil || bridge?.isReady == false { return true }
        if !rootExists { return true }
        return false
    }

    var body: some View {
        // HIGH fix (deep-bug-hunt): unconditionally mount a zero-size view
        // with the .task so rootExists refreshes even when shouldShow is
        // false. Previously .task was inside `if shouldShow`, so the
        // "rootExists is missing" detection was dead unless the bridge was
        // also unhealthy.
        Color.clear.frame(width: 0, height: 0)
            .task { await refreshRoot() }
        if shouldShow {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AgentOS isn't ready")
                        .font(.subheadline.weight(.semibold))
                    Text("The agent can't read or write files until this is fixed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await autoFix() }
                } label: {
                    Label(isFixing ? "Fixing…" : "Auto-fix", systemImage: "wrench.fill")
                }
                .controlSize(.small)
                .disabled(isFixing)

                Button("Details") { showHealth = true }
                    .controlSize(.small)

                Button {
                    isDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.orange.opacity(0.12))
            .overlay(
                Rectangle()
                    .fill(Color.orange.opacity(0.35))
                    .frame(height: 1),
                alignment: .bottom
            )
        }
    }

    private func refreshRoot() async {
        rootExists = FileManager.default.fileExists(atPath: AgentOSPaths.root.path)
    }

    private func autoFix() async {
        isFixing = true
        defer { isFixing = false }
        try? AgentOSBootstrap.provision()
        try? await bridge?.ensureRunning()
        await refreshRoot()
    }
}
