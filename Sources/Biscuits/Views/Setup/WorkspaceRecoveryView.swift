// WorkspaceRecoveryView.swift — Surfaced at app launch when the persisted
// `BiscuitsSettings.workspaceRootPath` is non-empty but the folder no longer
// exists (or no longer contains `.biscuits/` — the user repurposed the
// directory externally).
// Location: Sources/Biscuits/Views/Setup/
//
// Why a separate screen rather than dumping back into FirstRunSetupView?
// Returning users who quit the app and find their workspace is missing
// shouldn't see a fresh wizard pretending nothing happened. The recovery
// screen names the missing path explicitly so the user can recognise what
// they expected to find, and offers the two real choices: pick an entirely
// different workspace location (back to first-run flow) or browse to the
// renamed/moved workspace folder via a one-click NSOpenPanel.
//
// Nothing on this screen mutates persistent state on its own — the
// "onPick…" closures are owned by `BiscuitsApp` so the view stays a pure
// presentational layer.

import SwiftUI

@MainActor
struct WorkspaceRecoveryView: View {
    /// Absolute path the user previously chose. Surfaced so the user
    /// recognises which workspace went missing.
    let missingPath: String
    /// "Pick another workspace" — clears the stored path and lets the
    /// regular first-run wizard take over.
    let onPickAnother: () -> Void
    /// "Choose existing workspace" — opens NSOpenPanel directly so the
    /// user can browse to a moved/renamed prior workspace without
    /// touching the wizard. Returns nil on success, an error message
    /// on failure (e.g. the user picked an invalid path). Surfacing the
    /// error inline keeps the user from being silently stuck.
    let onChooseExisting: () -> String?

    /// Inline error message shown when the user's picked folder fails
    /// validation (e.g. home directory, system path). Cleared whenever
    /// the user dismisses or picks again.
    @State private var errorMessage: String?

    var body: some View {
        ZStack {
            // Full-window dimming so the recovery card reads as the only
            // interaction surface. Mirrors `FirstRunSetupView` styling.
            Color.black.opacity(0.35).ignoresSafeArea()

            VStack(alignment: .leading, spacing: 22) {
                header
                missingPathStrip
                Text("Your workspace folder is no longer where Biscuits left it. The folder may have been moved, renamed, or deleted while the app was closed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(spacing: 10) {
                    actionCard(
                        icon: "folder.fill.badge.questionmark",
                        title: "Choose existing workspace",
                        subtitle: "Browse to where the workspace folder is now. We'll detect a prior Biscuits setup and offer to restore it.",
                        isPrimary: true,
                        action: {
                            errorMessage = nil
                            if let err = onChooseExisting() {
                                errorMessage = err
                            }
                        }
                    )
                    actionCard(
                        icon: "folder.badge.plus",
                        title: "Pick another workspace",
                        subtitle: "Start fresh — pick a different folder or create a new one. Your prior chats stay where they are.",
                        isPrimary: false,
                        action: {
                            errorMessage = nil
                            onPickAnother()
                        }
                    )
                }

                if let err = errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                    }
                    .padding(10)
                    .background(Color.red.opacity(0.08))
                    .cornerRadius(8)
                }
            }
            .padding(28)
            .frame(width: 560)
            .fixedSize(horizontal: false, vertical: true)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(.windowBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.3), radius: 24, y: 6)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 28))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Workspace not found")
                    .font(.title.bold())
                Text("Let's get you back online.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var missingPathStrip: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Last known location")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Text(missingPath)
                .font(.system(.callout, design: .monospaced))
                .truncationMode(.middle)
                .lineLimit(1)
                .textSelection(.enabled)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(.textBackgroundColor).opacity(0.5))
        )
    }

    private func actionCard(
        icon: String,
        title: String,
        subtitle: String,
        isPrimary: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 22))
                    .foregroundStyle(isPrimary ? Color.accentColor : Color.secondary)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isPrimary
                          ? Color.accentColor.opacity(0.08)
                          : Color(.textBackgroundColor).opacity(0.4))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isPrimary ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}
