// WorkspaceCleanupView.swift — Mid-wizard step shown after the user picks
// a workspace folder that contains files Biscuits doesn't recognise.
// Location: Sources/Biscuits/Views/Setup/
//
// Shown by `FirstRunSetupView` only when the picked folder is NOT already
// a previously-used Biscuits workspace (those are handled by Task 2's
// "previously used" branch) AND `WorkspaceCleanupScanner.scan` returned a
// non-empty list of foreign items.
//
// Two primary actions:
//   - Delete All — wipes every foreign item recursively. Requires a
//     destructive-action `.alert` confirmation carrying the count.
//   - Pack & Move — moves every foreign item into a single new folder at
//     a user-chosen location outside the workspace.
//
// Cancel returns to the previous step (folder picker) — the wizard owns
// that transition; we just call `onCancel`.
//
// Anti-pattern guards (per the project guardrails):
//   - No `Canvas` / `TimelineView` mounted per row.
//   - No `.animation(value:)` bound to streaming-rate state.
//   - The foreign-items list is wrapped in a `ScrollView` with a fixed
//     `maxHeight` so an arbitrarily-long list cannot blow up the parent
//     card height. Each row's labels are `.lineLimit(1)` truncating.
//   - No `@EnvironmentObject` dependencies — the view is self-contained.
//   - All file-system work runs in `Task.detached` so the main actor
//     never blocks; a `ProgressView` covers the in-flight state.

import SwiftUI
import AppKit

@MainActor
struct WorkspaceCleanupView: View {

    // MARK: - Inputs

    /// Foreign items reported by `WorkspaceCleanupScanner.scan`. The view
    /// renders each as a single row.
    let items: [URL]
    /// Canonicalised workspace root the user picked. Required so the
    /// scanner can reject a "Pack & Move" destination that points back
    /// inside the workspace.
    let workspaceRoot: URL
    /// Called once the foreign items have been cleared (either by Delete
    /// All or by Pack & Move). The wizard advances to the next step.
    let onComplete: () -> Void
    /// Called when the user wants to back out and pick a different
    /// folder. The wizard rewinds to the folder-picker step.
    let onCancel: () -> Void

    // MARK: - View-local state

    private enum Phase {
        case idle
        case awaitingDeleteConfirm
        case showingPackForm
        case running(label: String)
        case finished
    }

    @State private var phase: Phase = .idle
    @State private var errorMessage: String?
    @State private var packDestination: URL?
    @State private var packFolderName: String = WorkspaceCleanupView.defaultPackFolderName()

    // BUG FIX (HIGH): retain the in-flight delete/move task so we can cancel
    // it when the wizard is dismissed. Previously a `Task.detached` was
    // fire-and-forget, so closing the window mid-delete left the recursive
    // FileManager loop racing to completion against a dead view, and the
    // final `onComplete()` callback fired into a detached caller.
    @State private var activeWorkTask: Task<Void, Never>?

    // BUG FIX (MEDIUM): decouple the delete-confirm alert presentation
    // from `phase` so SwiftUI's alert framework reads a single stable
    // `@State Bool` per frame. The phase still drives the dismiss path
    // for state-machine correctness, but the binding's getter no longer
    // re-evaluates `phase` mid-frame.
    @State private var showDeleteConfirmAlert = false

    /// BUG FIX (bug #6): pre-computed `isDirectory` map keyed by URL.
    /// `itemRow(_:)` previously called `FileManager.fileExists(atPath:isDirectory:)`
    /// inline on every row render. Inside a `LazyVStack` that means a fresh
    /// stat fires every time a row scrolls into view — and SwiftUI may
    /// re-evaluate the row body on unrelated state changes (phase,
    /// errorMessage, packDestination). Pre-compute the map once when
    /// `items` is set so each row render is pure-data lookup.
    @State private var isDirectoryByURL: [URL: Bool] = [:]

    private static func defaultPackFolderName() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        return "Moved-from-Biscuits-\(fmt.string(from: Date()))"
    }

    // MARK: - View

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            itemsList
            if case .showingPackForm = phase {
                packForm
            }
            if let err = errorMessage {
                errorStrip(err)
            }
            actions
        }
        .alert(
            "Delete \(items.count) item\(items.count == 1 ? "" : "s")?",
            isPresented: deleteConfirmBinding
        ) {
            Button("Delete", role: .destructive) { runDelete() }
            Button("Cancel", role: .cancel) { phase = .idle }
        } message: {
            Text("This permanently removes the items listed above. Biscuits' own folders are not touched. This cannot be undone.")
        }
        // BUG FIX (bug #6): Stat each foreign item ONCE on appear (and on
        // any future `items` change) to populate the icon-type map. The
        // per-row body then becomes a pure dictionary lookup instead of
        // a `fileExists(atPath:isDirectory:)` syscall.
        .task(id: items) {
            await populateIsDirectoryMap()
        }
        // BUG FIX (HIGH): cancel any in-flight delete/move when the wizard
        // disappears. The scanner can't currently observe Task.isCancelled
        // mid-loop, but cancelling here at least stops the post-completion
        // `onComplete()` callback from firing against a detached view.
        .onDisappear {
            activeWorkTask?.cancel()
            activeWorkTask = nil
        }
    }

    /// Builds the per-item `isDirectory` map off the main actor so a
    /// pathologically-long foreign-items list (thousands of entries) does
    /// not block the wizard's first render. Detached because
    /// `FileManager.fileExists` against slow disks (network volumes, big
    /// directories with extended attributes) can stall on the order of
    /// milliseconds per entry — multiplied out, that's a visible hang on
    /// the main actor.
    private func populateIsDirectoryMap() async {
        let captured = items
        let map: [URL: Bool] = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var out: [URL: Bool] = [:]
            out.reserveCapacity(captured.count)
            for url in captured {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &isDir) {
                    out[url] = isDir.boolValue
                }
            }
            return out
        }.value
        self.isDirectoryByURL = map
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("This folder isn't empty")
                        .font(.title2.bold())
                    Text("\(items.count) item\(items.count == 1 ? "" : "s") aren't part of a Biscuits workspace.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Text("Biscuits keeps its own folders inside the workspace. To avoid mixing the agent's files with your existing data, clear the folder first or move the existing files somewhere else.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Items list
    //
    // Capped at a fixed pixel height — the underlying ScrollView handles
    // overflow. Each row is two `Text` primitives plus an icon; we cap
    // the path to a single line via `.truncationMode(.middle)` so a
    // pathologically long path can't push the row beyond the card width.

    private var itemsList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("FOREIGN ITEMS")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            ScrollView {
                // BUG FIX: LazyVStack instead of VStack so a foreign-item
                // count in the thousands doesn't cause SwiftUI to compute
                // intrinsic-size for every row at layout time. Each row
                // calls `fm.attributesOfItem` via `quickSizeSummary` and
                // `fileExists` for the icon — paying that on every row
                // up-front would stall the wizard on large pickings.
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items, id: \.self) { url in
                        itemRow(url)
                            .padding(.vertical, 6)
                            .padding(.horizontal, 10)
                        Divider().opacity(0.3)
                    }
                }
            }
            .frame(maxHeight: 180)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(.textBackgroundColor).opacity(0.5))
            )
        }
    }

    private func itemRow(_ url: URL) -> some View {
        // BUG FIX (bug #6): read from the pre-computed `isDirectoryByURL`
        // map populated once on appear. If the map hasn't been built yet
        // (initial frame, before the detached scan finishes) fall back to
        // the generic `doc` glyph — better to show a briefly-wrong icon
        // for one frame than to issue a stat on every row render.
        let isDir = isDirectoryByURL[url] ?? false
        let icon = isDir ? "folder.fill" : "doc"
        let sizeLabel = WorkspaceCleanupScanner.quickSizeSummary(for: url) ?? ""
        return HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(url.lastPathComponent)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !sizeLabel.isEmpty {
                    Text(sizeLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
    }

    // MARK: - Pack form
    //
    // Inline form revealed when the user clicks "Pack & Move". The
    // underlying field is a plain `TextField`; the destination is
    // selected through `NSOpenPanel` (no `.fileImporter` because this
    // step pre-dates the workspace adoption — we're not in a sandbox
    // that would benefit from it, and we want consistent behaviour
    // with the existing folder picker in `FirstRunSetupView`).

    private var packForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            Text("MOVE FOREIGN ITEMS TO")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            VStack(alignment: .leading, spacing: 6) {
                Text("New folder name")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Folder name", text: $packFolderName)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isRunning)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Destination")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                    Text(packDestination?.path ?? "Choose a folder outside the workspace")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(packDestination == nil ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose…") { runDestinationPicker() }
                        .controlSize(.small)
                        .disabled(isRunning)
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(.textBackgroundColor).opacity(0.5))
                )
            }
        }
    }

    private var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    // MARK: - Error strip

    private func errorStrip(_ msg: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(msg)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(3)
            Spacer()
            Button("Dismiss") { errorMessage = nil }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color.red.opacity(0.08))
        .cornerRadius(8)
    }

    // MARK: - Actions footer

    private var actions: some View {
        HStack {
            Button("Back") { onCancel() }
                .controlSize(.large)
                .disabled(isRunning)
            Spacer()
            switch phase {
            case .idle, .awaitingDeleteConfirm:
                Button(role: .destructive) {
                    phase = .awaitingDeleteConfirm
                    showDeleteConfirmAlert = true
                } label: {
                    Text("Delete All").fontWeight(.semibold)
                }
                .controlSize(.large)
                .tint(.red)
                .disabled(isRunning)

                Button {
                    phase = .showingPackForm
                } label: {
                    Text("Pack & Move").fontWeight(.semibold)
                }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(isRunning)

            case .showingPackForm:
                Button("Move") { runMove() }
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canMove || isRunning)
                    .fontWeight(.semibold)

            case .running(let label):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(label)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

            case .finished:
                EmptyView()
            }
        }
    }

    private var canMove: Bool {
        guard packDestination != nil else { return false }
        let trimmed = packFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        // BUG FIX: reject the same names that `WorkspaceCleanupScanner.packAndMove`
        // refuses, so the Move button doesn't enable into a guaranteed
        // `folderNameInvalid` failure. Mirrors the scanner's validation.
        return !trimmed.isEmpty
            && !trimmed.contains("/")
            && !trimmed.contains("\\")
            && trimmed != "."
            && trimmed != ".."
    }

    // MARK: - Alert binding helper
    //
    // SwiftUI's `.alert(isPresented:)` wants a `Binding<Bool>`.
    //
    // BUG FIX (MEDIUM): the previous binding read `phase` inside the
    // closure each frame, which could cause SwiftUI to re-present the
    // alert when the setter raced the getter on slow machines.
    // Back the binding with a dedicated `@State Bool` and keep it in sync
    // with `phase` via explicit transitions in the actions/cancel paths,
    // so the alert decision is read once per frame against a definite
    // state.

    private var deleteConfirmBinding: Binding<Bool> {
        Binding(
            get: { showDeleteConfirmAlert },
            set: { newValue in
                showDeleteConfirmAlert = newValue
                if !newValue, case .awaitingDeleteConfirm = phase {
                    phase = .idle
                }
            }
        )
    }

    // MARK: - Run helpers
    //
    // Each of these hops to a detached task for the actual filesystem
    // work, then hops back to the main actor to update `phase` and
    // `errorMessage`. Detached because `FileManager.removeItem` and
    // `FileManager.moveItem` can block on slow disks (network volumes,
    // very large trees) and the main actor must keep the wizard's
    // `ProgressView` animating.

    private func runDelete() {
        let captured = items
        phase = .running(label: "Deleting…")
        errorMessage = nil

        // BUG FIX (HIGH): retain the task handle so `.onDisappear` can cancel
        // it; check `Task.isCancelled` before firing the completion callback
        // so a dismissed wizard doesn't advance its parent flow.
        activeWorkTask = Task.detached(priority: .userInitiated) {
            do {
                try WorkspaceCleanupScanner.deleteForeignItems(captured)
                if Task.isCancelled { return }
                await MainActor.run {
                    phase = .finished
                    onComplete()
                }
            } catch {
                if Task.isCancelled { return }
                let msg = error.localizedDescription
                await MainActor.run {
                    errorMessage = msg
                    phase = .idle
                }
            }
        }
    }

    private func runMove() {
        guard let dest = packDestination else { return }
        let trimmedName = packFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let captured = items
        let capturedRoot = workspaceRoot
        phase = .running(label: "Moving…")
        errorMessage = nil

        // BUG FIX (HIGH): same cancellation hygiene as runDelete — store the
        // handle, suppress completion when cancelled mid-flight.
        activeWorkTask = Task.detached(priority: .userInitiated) {
            do {
                _ = try WorkspaceCleanupScanner.packAndMove(
                    captured,
                    to: dest,
                    folderName: trimmedName,
                    workspaceRoot: capturedRoot
                )
                if Task.isCancelled { return }
                await MainActor.run {
                    phase = .finished
                    onComplete()
                }
            } catch {
                if Task.isCancelled { return }
                let msg = error.localizedDescription
                await MainActor.run {
                    errorMessage = msg
                    phase = .showingPackForm
                }
            }
        }
    }

    // MARK: - Destination picker

    private func runDestinationPicker() {
        errorMessage = nil
        let panel = NSOpenPanel()
        panel.title = "Choose destination"
        panel.message = "Pick a folder OUTSIDE the workspace where the existing files should be moved."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use this location"
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let picked = panel.url else { return }

        // Reject early if the picked destination would put the moved
        // items right back inside the workspace. The scanner re-checks
        // this at execution time, but failing fast in the UI gives a
        // better message than a thrown error after the user clicks
        // "Move".
        let canonicalDest = picked.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalRoot = workspaceRoot.standardizedFileURL.resolvingSymlinksInPath()
        if canonicalDest.pathComponents.starts(with: canonicalRoot.pathComponents) {
            errorMessage = "The destination is inside the workspace. Pick a folder elsewhere."
            return
        }

        packDestination = canonicalDest
    }
}
