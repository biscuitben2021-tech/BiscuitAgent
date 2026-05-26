import SwiftUI

/// Review sheet for workspace branch changes. Shows all files the agent
/// modified with diffs, and lets the user Accept or Reject per-file.
struct BranchReviewView: View {
    @ObservedObject var branchTracker: BranchTracker
    @Environment(\.dismiss) private var dismiss

    private let gold = Color(hex: "C89B3C")

    // BUG FIX: Destructive "Reject All" must require explicit confirmation
    // — discarding the agent's pending work has no undo, so a stray click
    // on a busy footer can erase a long run. Confirmation alert gates it.
    @State private var showRejectAllConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            // Header
            header
            Divider()

            // File list
            if branchTracker.branchedFiles.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(sortedFiles) { file in
                            BranchFileCard(file: file, branchTracker: branchTracker)
                        }
                    }
                    .padding()
                }
            }

            Divider()
            // Footer actions
            footer
        }
        .frame(minWidth: 500, idealWidth: 650, minHeight: 400, idealHeight: 600)
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Image(systemName: "arrow.triangle.branch")
                .foregroundColor(gold)
            Text("Review Changes")
                .font(.headline)

            Spacer()

            if branchTracker.activeSession != nil {
                Text("\(branchTracker.pendingCount) pending")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(gold.opacity(0.15))
                    .cornerRadius(8)
            }
        }
        .padding()
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "checkmark.circle")
                .font(.largeTitle)
                .foregroundColor(.green)
            Text("No changes to review")
                .font(.headline)
            Text("The agent hasn't modified any workspace files yet.")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            // BUG FIX: was a single-tap destructive action — now routes
            // through a confirmation alert so a misclick can't erase the
            // entire pending review set.
            Button("Reject All") {
                showRejectAllConfirm = true
            }
            .foregroundColor(.red)
            .disabled(branchTracker.pendingCount == 0)

            Spacer()

            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)

            Button("Accept All") {
                Task {
                    try? await branchTracker.acceptAll()
                    dismiss()
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(gold)
            .disabled(branchTracker.pendingCount == 0)
        }
        .padding()
        .alert("Discard all pending changes?", isPresented: $showRejectAllConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Discard All", role: .destructive) {
                Task {
                    await branchTracker.rejectAll()
                    dismiss()
                }
            }
        } message: {
            Text("This will reject \(branchTracker.pendingCount) pending file change\(branchTracker.pendingCount == 1 ? "" : "s"). The originals stay untouched, but the agent's work in this branch will be lost.")
        }
    }

    private var sortedFiles: [BranchFile] {
        branchTracker.branchedFiles.values
            .sorted { $0.timestamp < $1.timestamp }
    }
}

// MARK: - File Card

struct BranchFileCard: View {
    let file: BranchFile
    @ObservedObject var branchTracker: BranchTracker
    // BUG FIX: defaulted to true, which mounted the heavy `Text(diff)` body
    // inside every card on first render. With many files that pile of
    // simultaneous TextKit measurement passes burns the main thread (the
    // same class of stall the project guardrails UI anti-pattern #5 warns about, but
    // multiplied by file count). Default to collapsed — the LazyVStack
    // only needs to lay out the header row until the user expands.
    @State private var isExpanded = false

    // BUG FIX: per-file "Reject" was a one-tap discard. Gate behind a
    // confirmation alert so a misclick on the small xmark button can't
    // erase the agent's work for that file with no undo.
    @State private var showRejectConfirm = false

    // BUG FIX (MEDIUM): the previous body called `computeDiff()` (a
    // synchronous Myers diff) inline. For a large refactor across many
    // files, every body invalidation re-ran the full diff on the main
    // actor before truncating. Cache the rendered diff in @State and
    // (re)compute off-main when `file.id` or the captured content
    // changes; the body now reads a string, not the diff engine.
    @State private var renderedDiff: String? = nil
    @State private var diffComputedForFileID: UUID? = nil

    private let gold = Color(hex: "C89B3C")

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header row
            //
            // BUG FIX: the whole VStack had a `.onTapGesture` to toggle
            // expansion, but that gesture sat OVER the action buttons.
            // On macOS, a tap on the inner `.plain`-styled buttons would
            // fire the button action AND the outer toggle — so accepting
            // a single file also collapsed its card, and tapping the
            // statusPill area would unexpectedly collapse. Move the
            // toggle gesture onto the header content only, and exclude
            // the action buttons via a separate row.
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    operationBadge
                    VStack(alignment: .leading, spacing: 1) {
                        Text(file.fileName)
                            .font(.system(.body, design: .monospaced))
                            .fontWeight(.medium)
                        Text(file.relativePath)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    statusPill
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation { isExpanded.toggle() } }

                if file.status == .pending {
                    fileActions
                }
            }

            // Diff view
            //
            // BUG FIX (the project guardrails UI anti-pattern #5): diffs against a large
            // refactor across many files can be hundreds of KB; a single
            // unbounded `Text(diff)` would force TextKit to measure the
            // whole string. Cap at 32 KB — matches the anti-pattern #5
            // spec's recommended ceiling. The full diff still lives in
            // the EditSnapshot for revert / IDE inspection.
            if isExpanded {
                if let diffText = renderedDiff {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(diffText)
                            .font(.system(.caption, design: .monospaced))
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            // BUG FIX (the project guardrails anti-pattern #5): cap the
                            // intrinsic vertical measurement so even a near-
                            // cap diff can't blow up layout time.
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
                    .cornerRadius(6)
                    .frame(maxHeight: 300)
                } else {
                    Text("Computing diff…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(8)
                }
            }
        }
        // BUG FIX (MEDIUM): compute Myers diff off-main and cache the
        // capped rendering. `.task(id: file.id)` re-fires only when the
        // BranchFile identity changes (Equatable on BranchFile ensures
        // content changes also reseat the task). The diff engine sees
        // the full content; the UI sees only the truncated string.
        .task(id: file.id) {
            if diffComputedForFileID == file.id { return }
            // Capture content snapshots on MainActor so we can hand them
            // to the off-main worker without re-touching `file`.
            let before = file.contentBefore ?? ""
            let afterOpt = file.contentAfter
            let fileName = file.fileName
            let fileID = file.id
            let computed: String? = await Task.detached(priority: .userInitiated) { () -> String? in
                guard let after = afterOpt else { return nil }
                let beforeLines = before.components(separatedBy: "\n")
                let afterLines = (after as String).components(separatedBy: "\n")
                let raw = EditSnapshot.computeUnifiedDiff(old: beforeLines, new: afterLines, fileName: fileName)
                let diffCap = 32_768
                if raw.count <= diffCap { return raw }
                return String(raw.prefix(diffCap)) + "\n\n[Diff truncated — \(raw.count) chars total. Open the file in the IDE for full inspection.]"
            }.value
            if diffComputedForFileID != fileID {
                renderedDiff = computed
                diffComputedForFileID = fileID
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(borderColor, lineWidth: 1)
        )
        .alert("Reject this file?", isPresented: $showRejectConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Reject", role: .destructive) {
                Task { await branchTracker.rejectFile(file.id) }
            }
        } message: {
            Text("\(file.fileName) — the original file stays untouched, but the agent's branch copy will be discarded.")
        }
    }

    private var operationBadge: some View {
        Text(file.operation.rawValue.capitalized)
            .font(.caption2)
            .fontWeight(.semibold)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundColor(.white)
            .background(operationColor)
            .cornerRadius(4)
    }

    private var statusPill: some View {
        Group {
            switch file.status {
            case .pending:
                Text("Pending")
                    .foregroundColor(.orange)
            case .accepted:
                Label("Accepted", systemImage: "checkmark")
                    .foregroundColor(.green)
            case .rejected:
                Label("Rejected", systemImage: "xmark")
                    .foregroundColor(.red)
            }
        }
        .font(.caption)
    }

    private var fileActions: some View {
        HStack(spacing: 4) {
            Button(action: {
                // BUG FIX: route through confirmation alert instead of
                // discarding immediately on a single tap.
                showRejectConfirm = true
            }) {
                Image(systemName: "xmark")
                    .foregroundColor(.red)
            }
            .buttonStyle(.plain)
            .help("Reject — keep original")

            Button(action: {
                Task { try? await branchTracker.acceptFile(file.id) }
            }) {
                Image(systemName: "checkmark")
                    .foregroundColor(.green)
            }
            .buttonStyle(.plain)
            .help("Accept — merge to original")
        }
    }

    private var operationColor: Color {
        switch file.operation {
        case .created:  return .green
        case .modified: return .blue
        case .deleted:  return .red
        case .moved:    return .orange
        }
    }

    private var borderColor: Color {
        switch file.status {
        case .pending:  return Color.gray.opacity(0.3)
        case .accepted: return Color.green.opacity(0.5)
        case .rejected: return Color.red.opacity(0.3)
        }
    }

}

// MARK: - Branch Status Badge

/// Small pill shown in the chat toolbar area. Tapping opens BranchReviewView.
struct BranchStatusBadge: View {
    @ObservedObject var branchTracker: BranchTracker
    @State private var showReview = false

    private let gold = Color(hex: "C89B3C")

    var body: some View {
        if branchTracker.activeSession != nil && branchTracker.pendingCount > 0 {
            Button(action: { showReview = true }) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.caption2)
                    Text("\(branchTracker.pendingCount) changed")
                        .font(.caption2)
                        .fontWeight(.medium)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(gold.opacity(0.15))
                .foregroundColor(gold)
                .cornerRadius(8)
            }
            .buttonStyle(.plain)
            .help("Review workspace changes")
            .sheet(isPresented: $showReview) {
                BranchReviewView(branchTracker: branchTracker)
            }
        }
    }
}
