// SelfLearnDraftsView.swift — Settings panel for in-flight + installed
// self-learn tool drafts.
// Location: Sources/Biscuits/v2/Views/SelfLearn/
//
// Killer Feature 1 — `self_learn` (see Killerfeature1.md §4.5).
//
// What this file is
// -----------------
// The "what's the agent built / half-built?" view. Lists every draft in
// `ToolDraftStore` grouped by lifecycle status — awaiting credentials,
// ready to install, installed — with row-level actions (Install / Discard /
// Show in Finder / Uninstall) routed through `SelfLearnTool`'s UI entry
// points so the security/audit posture (BiscuitsLog, vmState activity log,
// credentials-vault purge on discard) is identical to the agent-tool path.
//
// Why a separate Settings view
// ----------------------------
// The agent can author and install a tool inside a single chat without ever
// leaving the conversation. This view exists for the inverse case — the
// user wants to audit, troubleshoot, or roll back what the agent built.
// Common scenarios:
//   • "I gave it a bad token, let me discard the draft and start over."
//   • "I want to see the manifest JSON the agent generated for my Mastodon
//      tool — show it to me in Finder."
//   • "This tool isn't behaving as expected, let me uninstall it and ask
//      the agent to build a new one with different action shapes."
//
// SwiftUI anti-pattern compliance (per the project guardrails)
// -----------------------------------------------
//   #1 zero-width pane: `.frame(minWidth: 480, idealWidth: 720)` so the
//      view never collapses to nothing inside the Settings sheet.
//   #5 unbounded text: every agent-supplied string (manifest description,
//      endpoint, action descriptions, hints) is rendered with a 200-char
//      `String.prefix(200)` cap. Full values stay in the data; only
//      rendered text is capped.
//   #6 silent decode: this view does NO `JSONDecoder` calls. It reads the
//      `ToolDraftStore.drafts` published list and walks fields directly.
//   #9 heavy preview pane: no file-content previews. The "Show in Finder"
//      button reveals the manifest JSON in macOS Finder rather than
//      mounting an in-app preview pane.
//
// Threading
// ---------
// `@MainActor` (implicit via `@ObservedObject` requirements). All async
// actions are dispatched into a `Task { ... }` from a button handler;
// thrown errors are caught and surfaced inline via `lastError[draftID]`.

import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// Settings panel listing in-flight + installed self-learn tool drafts.
/// Renders a "workspace not adopted" placeholder when any of its required
/// stores is nil — see the optional-typed parent wiring in `SettingsView`.
struct SelfLearnDraftsView: View {
    @ObservedObject var draftStore: ToolDraftStore
    @ObservedObject var customToolManager: CustomToolManager
    @ObservedObject var selfLearnTool: SelfLearnTool
    /// Held for path computation — never weakly captured because the lock
    /// is owned by `AppCoordinator` and outlives every Settings sheet.
    let credentialsLock: CredentialsLock

    /// Per-draft inline error text shown directly under the row when an
    /// async action fails. Keyed by draft id so multiple rows can display
    /// independent failures simultaneously.
    @State private var lastError: [String: String] = [:]

    /// Per-draft "in-flight action" guard so the user can't double-tap
    /// Install / Uninstall / Discard while the previous async task is
    /// running. Keyed by draft id.
    @State private var inFlight: Set<String> = []

    private let accentGold = Color(hex: "#C89B3C")

    /// 200-char rendering cap for any agent-supplied string. The agent
    /// usually writes one-paragraph descriptions, but a malformed manifest
    /// could pass through a runaway string and stall TextKit (the project guardrails
    /// anti-pattern #5).
    private static let renderCap = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            sections
        }
        .frame(minWidth: 480, idealWidth: 720)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Self-Learn Drafts")
                .font(.title3.bold())
            Text("Tools the agent has built or is in the middle of building. The agent uses `self_learn` to author HTTP tool manifests on demand. Captured credentials live encrypted in `Credentials/AgentTools/` and are never read back into chat.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Sections

    private var sections: some View {
        VStack(alignment: .leading, spacing: 16) {
            section(
                title: "Awaiting credentials",
                drafts: draftStore.drafts.filter {
                    $0.status == .awaitingCredentials || $0.status == .proposed
                }
            )
            section(
                title: "Ready to install",
                drafts: draftStore.drafts.filter { $0.status == .ready }
            )
            section(
                title: "Installed",
                drafts: draftStore.drafts.filter { $0.status == .installed }
            )
        }
    }

    @ViewBuilder
    private func section(title: String, drafts: [ToolDraft]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            if drafts.isEmpty {
                Text("No drafts in this state.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.05)))
            } else {
                VStack(spacing: 6) {
                    ForEach(drafts) { draft in
                        draftRow(draft)
                    }
                }
            }
        }
    }

    // MARK: - Draft row

    @ViewBuilder
    private func draftRow(_ draft: ToolDraft) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            DisclosureGroup {
                draftRowBody(draft)
                    .padding(.top, 8)
            } label: {
                draftRowLabel(draft)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))
            if let err = lastError[draft.id] {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red.opacity(0.8))
                    // BUG FIX: cap error message rendering. Caught errors
                    // come from network responses / system frameworks and
                    // can carry multi-KB payloads in their description.
                    Text(String(err.prefix(1024)))
                        .font(.system(size: 11))
                        .foregroundColor(.red.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        lastError.removeValue(forKey: draft.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.08)))
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private func draftRowLabel(_ draft: ToolDraft) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: rowIcon(draft))
                .font(.system(size: 13))
                .foregroundColor(rowIconColor(draft))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(String(draft.manifest.name.prefix(Self.renderCap)))
                        .font(.system(size: 13, weight: .semibold))
                    if draft.status == .installed,
                       !customToolManager.isInstalled(draft.id) {
                        Text("Uninstalled")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.2)))
                            .foregroundColor(.secondary)
                    }
                }
                Text(rowSubtitle(draft))
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
        }
    }

    /// The expanded body of a row. Shows created-at, endpoint, action
    /// count, secret-requirements list with captured/missing indicators,
    /// and the action buttons.
    @ViewBuilder
    private func draftRowBody(_ draft: ToolDraft) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Metadata
            VStack(alignment: .leading, spacing: 4) {
                metaLine("Created", value: shortDate(draft.createdAt))
                metaLine("Endpoint", value: String(draft.manifest.endpoint.prefix(Self.renderCap)))
                metaLine("Tool ID", value: draft.id, mono: true)
                metaLine(
                    "Actions",
                    value: actionsLine(draft)
                )
            }

            // Secret requirements
            if !draft.requiredSecrets.isEmpty {
                Divider()
                Text("Secrets")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(draft.requiredSecrets) { req in
                        secretRow(req)
                    }
                }
            }

            Divider()
            actionButtons(draft)
        }
    }

    @ViewBuilder
    private func metaLine(_ label: String, value: String, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(width: 70, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: mono ? .monospaced : .default))
                .foregroundColor(.primary)
                .lineLimit(2)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func secretRow(_ req: SecretRequirement) -> some View {
        HStack(spacing: 8) {
            Image(systemName: req.captured ? "checkmark.circle.fill" : "circle")
                .foregroundColor(req.captured ? .green : .secondary.opacity(0.6))
                .font(.system(size: 11))
            Text(req.name)
                .font(.system(size: 11, design: .monospaced))
            Text(req.captured ? "captured" : "missing")
                .font(.system(size: 10))
                .foregroundColor(req.captured ? .green : .orange)
            Spacer()
            if !req.hint.isEmpty {
                Text(String(req.hint.prefix(Self.renderCap)))
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private func actionButtons(_ draft: ToolDraft) -> some View {
        HStack(spacing: 8) {
            switch draft.status {
            case .proposed, .awaitingCredentials:
                discardButton(draft)
            case .ready:
                installButton(draft)
                discardButton(draft)
            case .installed:
                if customToolManager.isInstalled(draft.id) {
                    showInFinderButton(draft)
                    Spacer()
                    uninstallButton(draft)
                } else {
                    // Manifest was uninstalled externally (or via the
                    // Custom Tools panel) since the draft was recorded.
                    // Show in Finder is meaningless because the file is
                    // gone; offer Discard so the user can clean up the
                    // historical record.
                    Spacer()
                    discardButton(draft)
                }
            case .discarded:
                // Should not appear in this view (Phase C `discard()`
                // hard-deletes the record), but render gracefully if it
                // ever does.
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func installButton(_ draft: ToolDraft) -> some View {
        Button {
            runInstall(draft.id)
        } label: {
            if inFlight.contains(draft.id) {
                ProgressView().scaleEffect(0.55).frame(width: 16)
            } else {
                Label("Install Now", systemImage: "checkmark.seal")
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .tint(accentGold)
        .disabled(inFlight.contains(draft.id))
    }

    @ViewBuilder
    private func discardButton(_ draft: ToolDraft) -> some View {
        Button(role: .destructive) {
            runDiscard(draft.id)
        } label: {
            Label("Discard", systemImage: "trash")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(inFlight.contains(draft.id))
    }

    @ViewBuilder
    private func showInFinderButton(_ draft: ToolDraft) -> some View {
        Button {
            revealManifestInFinder(draft.id)
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    @ViewBuilder
    private func uninstallButton(_ draft: ToolDraft) -> some View {
        Button(role: .destructive) {
            runUninstall(draft.id)
        } label: {
            Label("Uninstall", systemImage: "minus.circle")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(inFlight.contains(draft.id))
    }

    // MARK: - Async wrappers

    private func runInstall(_ draftID: String) {
        inFlight.insert(draftID)
        lastError.removeValue(forKey: draftID)
        Task {
            defer { inFlight.remove(draftID) }
            do {
                try await selfLearnTool.installDraft(draftID: draftID)
            } catch {
                lastError[draftID] = error.localizedDescription
            }
        }
    }

    private func runDiscard(_ draftID: String) {
        inFlight.insert(draftID)
        lastError.removeValue(forKey: draftID)
        Task {
            defer { inFlight.remove(draftID) }
            do {
                try await selfLearnTool.discardDraft(draftID: draftID)
            } catch {
                lastError[draftID] = error.localizedDescription
            }
        }
    }

    private func runUninstall(_ draftID: String) {
        inFlight.insert(draftID)
        lastError.removeValue(forKey: draftID)
        Task {
            defer { inFlight.remove(draftID) }
            do {
                try await selfLearnTool.uninstallDraft(draftID: draftID)
            } catch {
                lastError[draftID] = error.localizedDescription
            }
        }
    }

    /// Reveal the manifest JSON file (or, if it's missing, its parent
    /// directory) in macOS Finder. The manifest lives in
    /// `<workspace>/.biscuits/v2/CustomTools/<id>.json` (resolved through
    /// `BiscuitsStorage.directory(named:)` — same lookup
    /// `CustomToolManager` uses).
    private func revealManifestInFinder(_ draftID: String) {
        #if canImport(AppKit)
        let dir = BiscuitsStorage.directory(named: "v2/CustomTools")
        let url = dir.appendingPathComponent("\(draftID).json")
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            // Fall back to the parent dir so the user at least sees the
            // CustomTools folder, even if the specific file is gone.
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        }
        #endif
    }

    // MARK: - Display helpers

    private func rowIcon(_ draft: ToolDraft) -> String {
        switch draft.status {
        case .proposed:             return "questionmark.circle"
        case .awaitingCredentials:  return "key"
        case .ready:                return "checkmark.seal"
        case .installed:            return "wrench.adjustable.fill"
        case .discarded:            return "trash"
        }
    }

    private func rowIconColor(_ draft: ToolDraft) -> Color {
        switch draft.status {
        case .proposed:             return .secondary
        case .awaitingCredentials:  return .orange
        case .ready:                return accentGold
        case .installed:
            return customToolManager.isInstalled(draft.id) ? .green : .secondary
        case .discarded:            return .secondary
        }
    }

    private func rowSubtitle(_ draft: ToolDraft) -> String {
        switch draft.status {
        case .proposed:
            return "Drafted — \(actionsLine(draft))"
        case .awaitingCredentials:
            // BUG FIX: cap the missing-secrets list. A malformed manifest
            // with many requirements (or long secret names) could push
            // the joined string into the multi-KB range. The line is
            // lineLimit(1)-truncated visually but TextKit still measures
            // the full value. Render only the first 4 names and cap each.
            let missing = draft.requiredSecrets
                .filter { !$0.captured }
                .prefix(4)
                .map { String($0.name.prefix(Self.renderCap)) }
            let total = draft.requiredSecrets.filter { !$0.captured }.count
            if total == 0 {
                return "Awaiting credentials"
            }
            let suffix = total > missing.count ? " (+\(total - missing.count) more)" : ""
            return "Missing: \(missing.joined(separator: ", "))\(suffix)"
        case .ready:
            return "Ready to install — \(actionsLine(draft))"
        case .installed:
            return "Installed — \(actionsLine(draft))"
        case .discarded:
            return "Discarded"
        }
    }

    private func actionsLine(_ draft: ToolDraft) -> String {
        let count = draft.manifest.tools.count
        let plural = count == 1 ? "action" : "actions"
        if count <= 3 {
            // BUG FIX: cap each tool name to renderCap so a malformed
            // manifest with a multi-KB name cannot make this line stall
            // TextKit. Method.rawValue is small enum-bound; the name is
            // the only unbounded field.
            let names = draft.manifest.tools
                .map { "\($0.method.rawValue) \(String($0.name.prefix(Self.renderCap)))" }
                .joined(separator: ", ")
            return "\(count) \(plural) (\(names))"
        }
        return "\(count) \(plural)"
    }

    private func shortDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: date)
    }
}

// MARK: - Workspace-not-adopted placeholder

/// Lightweight placeholder used when any of `SelfLearnDraftsView`'s
/// required collaborators is nil (i.e. the user hasn't adopted a workspace
/// yet). Renders a single SF Symbol + line of explanatory text — pure
/// SwiftUI primitives, no children that can silently fail to render
/// (the project guardrails anti-pattern #6).
struct SelfLearnDraftsPlaceholder: View {
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 22))
                .foregroundColor(.secondary.opacity(0.5))
            Text("Adopt a workspace to use Self-Learn drafts.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Text("The agent's tool builder needs a workspace folder so captured credentials can land in `<workspace>/Credentials/AgentTools/` rather than your macOS Keychain.")
                .font(.system(size: 10))
                .foregroundColor(.secondary.opacity(0.7))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .padding(.horizontal, 12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.05)))
    }
}
