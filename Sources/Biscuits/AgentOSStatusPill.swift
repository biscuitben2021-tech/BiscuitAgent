// AgentOSStatusPill.swift — Live system status pill rendered in the
// main window toolbar. One glance tells the user:
//
//   - Is AgentOS ready? (green/orange dot)
//   - Is Plan Mode on? (eye icon, orange when active)
//   - How many files have pending branch edits? (number chip if > 0)
//
// Clickable — opens a popover with shortcuts for the three things
// users typically want to do from this surface: toggle Plan Mode, review
// branches, open health view.
//
// Location: Sources/Biscuits/v2/

import SwiftUI

@MainActor
struct AgentOSStatusPill: View {
    @EnvironmentObject var vmState: VMState
    var branchTracker: BranchTracker?
    @Binding var showHealth: Bool
    @State private var showPopover: Bool = false
    @State private var showBranchReview: Bool = false

    private var bridge: LinuxBridge? { vmState.linuxBridge }

    private var isReady: Bool {
        bridge?.isReady == true && FileManager.default.fileExists(atPath: AgentOSPaths.root.path)
    }

    private var planOn: Bool { vmState.planMode }
    private var draftOn: Bool { vmState.draftMode }
    /// True iff the current draft has at least one pending phase awaiting
    /// review. Drives the count badge on the Draft chip.
    private var pendingDraftPhases: Int {
        guard let run = vmState.currentDraftRun,
              run.status == .awaitingReview else { return 0 }
        return run.phases.filter { $0.status == .pending }.count
    }

    private var pendingBranchFiles: Int {
        branchTracker?.branchedFiles.count ?? 0
    }

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(isReady ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)

                Text("Agent")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.primary)

                if planOn {
                    HStack(spacing: 3) {
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.system(size: 10))
                        Text("Plan")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(Color.orange)
                }

                // Draft Mode chip. Shows when Draft Mode is on, OR when a
                // draft is awaiting review even after the toggle is off
                // (a queued draft outlives its toggle). The count badge
                // surfaces the number of pending phases so the user sees
                // a clear "you have N to review" signal without having
                // to scroll the chat.
                if draftOn || pendingDraftPhases > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 10))
                        Text("Draft")
                            .font(.system(size: 11, weight: .medium))
                        if pendingDraftPhases > 0 {
                            Text("\(pendingDraftPhases)")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule().fill(Color.blue)
                                )
                        }
                    }
                    .foregroundStyle(Color.blue)
                }

                if pendingBranchFiles > 0 {
                    // Tappable branch count: short-circuits the popover
                    // so the user can jump straight to the diff review
                    // with a single click from the toolbar.
                    Button {
                        showBranchReview = true
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 10))
                            Text("\(pendingBranchFiles)")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(Color.blue)
                    }
                    .buttonStyle(.plain)
                    .help("Review \(pendingBranchFiles) pending branch edit\(pendingBranchFiles == 1 ? "" : "s")")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color(.textBackgroundColor).opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Color.secondary.opacity(0.25), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .help(tooltipText)
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            popoverContent
                .frame(width: 280)
                .padding(14)
        }
        .sheet(isPresented: $showBranchReview) {
            if let tracker = branchTracker {
                BranchReviewView(branchTracker: tracker)
                    .frame(minWidth: 780, minHeight: 520)
            }
        }
    }

    private var tooltipText: String {
        var parts: [String] = ["Agent " + (isReady ? "ready" : "not ready")]
        if planOn { parts.append("Plan Mode ON — pre-flight phase plan") }
        if draftOn {
            parts.append("Draft Mode ON — mutating tool calls queued for review")
        }
        if pendingDraftPhases > 0 {
            parts.append("\(pendingDraftPhases) draft phase\(pendingDraftPhases == 1 ? "" : "s") awaiting review")
        }
        if pendingBranchFiles > 0 { parts.append("\(pendingBranchFiles) pending branch edits") }
        return parts.joined(separator: " · ")
    }

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Status header
            HStack(spacing: 8) {
                Circle()
                    .fill(isReady ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(isReady ? "Agent is ready" : "Agent not ready")
                    .font(.headline)
            }

            // Plan Mode row
            Toggle(isOn: Binding(
                get: { planOn },
                set: { on in
                    if on { vmState.enablePlanMode() }
                    else { vmState.disablePlanMode() }
                }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Plan Mode")
                        .font(.subheadline.weight(.medium))
                    Text("Show a phase-by-phase plan card before tools run for real")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Divider()

            // Branches row
            Button {
                showPopover = false
                showBranchReview = true
            } label: {
                HStack {
                    Image(systemName: "arrow.triangle.branch")
                        .foregroundStyle(pendingBranchFiles > 0 ? Color.blue : Color.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(pendingBranchFiles == 0
                             ? "No pending branch edits"
                             : "\(pendingBranchFiles) pending branch edit\(pendingBranchFiles == 1 ? "" : "s")")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(pendingBranchFiles == 0
                             ? "Edits to user-mounted folders are staged until merge"
                             : "Tap to review diffs and accept or reject each one")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    if pendingBranchFiles > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(pendingBranchFiles == 0)

            Divider()

            // Actions
            Button {
                showPopover = false
                showHealth = true
            } label: {
                HStack {
                    Image(systemName: "heart.text.square")
                    Text("Agent health & reset…")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                showPopover = false
                if !FileManager.default.fileExists(atPath: AgentOSPaths.root.path) {
                    try? AgentOSBootstrap.provision()
                }
                NSWorkspace.shared.activateFileViewerSelecting([AgentOSPaths.root])
            } label: {
                HStack {
                    Image(systemName: "folder")
                    Text("Reveal in Finder")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}
