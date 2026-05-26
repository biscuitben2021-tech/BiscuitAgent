// ProjectBrainView.swift — Brain tab inside the Projects hub. Markdown
// editor for the project's persistent biscuit.md/BISCUITS.md context document. Save
// commits to disk; Revert drops local edits back to the on-disk content;
// Reveal opens Finder at the file so the user can edit it externally.
// Location: Sources/Biscuits/Views/Projects/

import SwiftUI
import AppKit

struct ProjectBrainView: View {
    let project: Project
    @ObservedObject var brainStore: ProjectBrainStore

    /// Local working copy of the brain content. Loaded on appear, mutated
    /// by the editor, written back to disk on Save. We don't bind directly
    /// to `brainStore.brains[id]` because SwiftUI's TextEditor needs a
    /// settable `Binding<String>` and we want explicit Save/Revert affordances
    /// rather than write-on-every-keystroke (which would burn disk and
    /// invalidate the brain prompt-block cache mid-edit).
    @State private var draft: String = ""
    /// Original on-disk content. Used to compute `isDirty` so the Save
    /// button can disable when there's nothing to save.
    @State private var original: String = ""
    /// Surfaces the most recent save / load error so the user knows when
    /// disk I/O failed.
    @State private var lastError: String?
    /// Tracks the project ID we last loaded for so a project switch
    /// re-syncs the editor.
    @State private var loadedProjectID: UUID?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            TextEditor(text: $draft)
                .font(.system(size: 13, design: .monospaced))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(nsColor: .textBackgroundColor))

            if let lastError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(lastError)
                        .font(.caption)
                        .foregroundColor(.red)
                    Spacer()
                    Button("Dismiss") { self.lastError = nil }
                        .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
            }
        }
        .onAppear { sync(to: project.id) }
        .onChange(of: project.id) { newID in sync(to: newID) }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "brain")
                .foregroundColor(Color(hex: "#C89B3C"))
                .font(.system(size: 14, weight: .semibold))
            VStack(alignment: .leading, spacing: 1) {
                Text("biscuit.md")
                    .font(.subheadline.weight(.semibold))
                Text(brainSubtitle)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            if isDirty {
                Text("Unsaved")
                    .font(.caption2.weight(.medium))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.15)))
            }
            Spacer()
            Button("Reveal", action: revealInFinder)
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled((brainStore.brainMirrorURL(for: project.id) ?? brainStore.brainURL(for: project.id)) == nil)
            Button("Revert", action: revert)
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled(!isDirty)
            Button("Save", action: save)
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s", modifiers: [.command])
                .disabled(!isDirty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var brainSubtitle: String {
        if draft.isEmpty {
            return "Empty — the agent will run without project context until you fill this in."
        }
        // BUG FIX (the project guardrails anti-pattern #5 family): with a multi-KB brain
        // and a TextEditor that publishes on every keystroke, the header
        // body re-renders per character — re-running `split(...)` over the
        // full draft each time is an O(N) scan on the keystroke path.
        // Skip the exact line count when the draft exceeds a soft threshold
        // and surface only the character count (which is O(1) on String);
        // saves us from walking the whole string on every keystroke for
        // large brain docs.
        let charCount = draft.count
        if charCount > 4096 {
            return "\(charCount) chars · injected into project chats and routines for \(project.name)"
        }
        let lineCount = draft.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }).count
        return "\(lineCount) lines · \(charCount) chars · injected into project chats and routines for \(project.name)"
    }

    private var isDirty: Bool {
        draft != original
    }

    // MARK: - Actions

    private func sync(to projectID: UUID) {
        // BUG FIX: a project switch silently discarded unsaved edits to the
        // outgoing project's brain. Auto-save dirty edits against the
        // PREVIOUSLY-loaded project ID before swapping in the new project,
        // so the user never loses in-flight work on a project switch.
        if let previousID = loadedProjectID, previousID != projectID, isDirty {
            do {
                try brainStore.saveBrain(draft, for: previousID)
            } catch {
                BiscuitsLog.storage.error(
                    "ProjectBrainView: auto-save on project switch failed for \(previousID): \(error.localizedDescription)"
                )
                // Don't block the switch — but surface the failure so the
                // user knows their previous edits were lost. The new project's
                // content still loads.
                lastError = "Couldn't save changes to the previous project's brain: \(error.localizedDescription)"
            }
        }
        let content = brainStore.loadBrain(for: projectID)
        draft = content
        original = content
        loadedProjectID = projectID
        // Preserve `lastError` set above so the user sees the auto-save
        // failure if it occurred; otherwise clear stale error state.
        if loadedProjectID == projectID, lastError?.hasPrefix("Couldn't save changes") != true {
            lastError = nil
        }
    }

    private func save() {
        do {
            try brainStore.saveBrain(draft, for: project.id)
            original = draft
            lastError = nil
        } catch {
            lastError = "Save failed: \(error.localizedDescription)"
        }
    }

    private func revert() {
        draft = original
    }

    private func revealInFinder() {
        guard let url = brainStore.brainMirrorURL(for: project.id) ?? brainStore.brainURL(for: project.id) else { return }
        let fm = FileManager.default
        // If the file doesn't exist on disk yet (empty cache hit), write
        // the current draft first so Finder has something to reveal.
        if !fm.fileExists(atPath: url.path) {
            save()
        }
        if fm.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            // Final fallback: just open the parent directory.
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }
}
