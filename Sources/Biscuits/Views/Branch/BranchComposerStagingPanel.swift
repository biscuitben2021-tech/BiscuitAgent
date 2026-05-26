import SwiftUI

/// Inline review surface shown above the chat composer while the agent has
/// pending branch edits. It keeps the "review before commit" loop in the same
/// place the user typed the request, with the full sheet still one click away.
struct BranchComposerStagingPanel: View {
    @ObservedObject var branchTracker: BranchTracker

    @State private var showFullReview = false
    @State private var showRejectAllConfirm = false
    @State private var actionError: String?

    private let gold = Color(hex: "C89B3C")

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header

            if let actionError {
                Text(actionError)
                    .font(.caption)
                    .foregroundColor(.red)
                    .lineLimit(2)
            }

            LazyVStack(spacing: 8) {
                ForEach(inlineFiles) { file in
                    BranchFileCard(file: file, branchTracker: branchTracker)
                }
            }

            if pendingFiles.count > inlineLimit {
                Button {
                    showFullReview = true
                } label: {
                    Label("Review all \(pendingFiles.count)", systemImage: "rectangle.stack")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundColor(gold)
            }
        }
        .padding(10)
        .background(DesignSystem.ivory.opacity(0.72))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(gold.opacity(0.32), lineWidth: 0.8)
        )
        .cornerRadius(8)
        .sheet(isPresented: $showFullReview) {
            BranchReviewView(branchTracker: branchTracker)
        }
        .alert("Discard all pending changes?", isPresented: $showRejectAllConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Discard All", role: .destructive) {
                Task { await branchTracker.rejectAll() }
            }
        } message: {
            Text("This will reject \(branchTracker.pendingCount) pending file change\(branchTracker.pendingCount == 1 ? "" : "s").")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.and.pencil")
                .foregroundColor(gold)
            Text("Staged Changes")
                .font(.caption.weight(.semibold))
                .foregroundColor(DesignSystem.ink)
            Text("\(branchTracker.pendingCount)")
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundColor(gold)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(gold.opacity(0.14))
                .cornerRadius(5)
            Spacer()

            Button {
                showFullReview = true
            } label: {
                Image(systemName: "doc.text.magnifyingglass")
            }
            .buttonStyle(.plain)
            .help("Open full review")

            Button {
                showRejectAllConfirm = true
            } label: {
                Image(systemName: "xmark.circle")
                    .foregroundColor(.red)
            }
            .buttonStyle(.plain)
            .help("Reject all")

            Button {
                Task {
                    do {
                        try await branchTracker.acceptAll()
                        actionError = nil
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            } label: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
            }
            .buttonStyle(.plain)
            .help("Accept all")
        }
    }

    private let inlineLimit = 3

    private var pendingFiles: [BranchFile] {
        branchTracker.branchedFiles.values
            .filter { $0.status == .pending }
            .sorted { $0.timestamp < $1.timestamp }
    }

    private var inlineFiles: [BranchFile] {
        Array(pendingFiles.prefix(inlineLimit))
    }
}
