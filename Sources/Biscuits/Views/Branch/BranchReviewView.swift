import SwiftUI

/// Review sheet for workspace branch changes. Shows all files the agent
/// modified with diffs, and lets the user Accept or Reject per-file.
struct BranchReviewView: View {
    @ObservedObject var branchTracker: BranchTracker
    @Environment(\.dismiss) private var dismiss

    private let gold = Color(hex: "C89B3C")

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

            if let session = branchTracker.activeSession {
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
            Button("Reject All") {
                Task {
                    await branchTracker.rejectAll()
                    dismiss()
                }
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
    @State private var isExpanded = true

    private let gold = Color(hex: "C89B3C")

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header row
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
                if file.status == .pending {
                    fileActions
                }
            }

            // Diff view
            if isExpanded, let diff = computeDiff() {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(diff)
                        .font(.system(.caption, design: .monospaced))
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
                .cornerRadius(6)
                .frame(maxHeight: 300)
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(borderColor, lineWidth: 1)
        )
        .onTapGesture { withAnimation { isExpanded.toggle() } }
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
                Task { await branchTracker.rejectFile(file.id) }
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

    private func computeDiff() -> String? {
        let before = file.contentBefore ?? ""
        guard let after = file.contentAfter else { return nil }
        let beforeLines = before.components(separatedBy: "\n")
        let afterLines = (after as String).components(separatedBy: "\n")
        return EditSnapshot.computeUnifiedDiff(old: beforeLines, new: afterLines, fileName: file.fileName)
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
