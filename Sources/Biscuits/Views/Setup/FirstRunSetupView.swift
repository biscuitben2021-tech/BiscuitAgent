// FirstRunSetupView.swift — 3-step wizard shown on first launch (or any
// launch with an empty `settings.workspaceRootPath`).
// Location: Sources/Biscuits/v2/Views/Setup/
//
// Flow (OS files plan §7.2):
//
//   Step 1 — Welcome:        pick "Create a new workspace" or "Use an existing folder"
//   Step 2 — Choose location: NSSavePanel / NSOpenPanel + validation
//   Step 3 — Confirm:        review, optional migration, Continue
//
// The caller (BiscuitsApp) shows this view as the ONLY root-level content
// while `coordinator.workspace` is nil. Once the user clicks Continue, we
// provision the workspace, optionally run DataMigrator, then hand the
// freshly-built `WorkspaceHandle` back through the `onComplete` closure.
// The app takes over from there.
//
// Why a new file instead of extending AgentOSSetupView?
//   AgentOSSetupView wires against the legacy `AgentOSPaths` UserDefaults
//   key and calls `AgentOSBridge.configureRoot`. The plan asks for a
//   settings-backed wizard that builds a `WorkspaceHandle` directly — the
//   two contracts differ enough that keeping them separate is cleaner than
//   a feature-flagged fork.

import SwiftUI
import AppKit

@MainActor
struct FirstRunSetupView: View {
    /// Called exactly once when the user has finished the wizard and the
    /// workspace has been provisioned + migrated. `AppCoordinator` takes
    /// the handle and calls `adoptWorkspace(_:)`.
    let onComplete: (WorkspaceHandle) -> Void

    /// Optional VM-state pointer for the Phase 5 setup banner + failure
    /// sheet. When the caller passes a live `VMState` (the coordinator's
    /// `vmState`), the wizard surfaces a non-blocking toast announcing
    /// the bundled agent-environment boot, and presents an error sheet
    /// if the boot resolves to `.failed(_)`. When `nil`, the banner +
    /// sheet remain inert so the wizard renders identically to its
    /// pre-Phase-5 form. Defaulted to `nil` so existing call sites
    /// don't break.
    var vmStateForBootBanner: VMState?

    /// Coordinator pointer for the "Continue without" branch in the
    /// failure sheet, which flips `linuxBridge.vmMode = false` so the
    /// app falls back to the in-process AgentOSFilesystem mode after a
    /// failed VM boot. Defaulted to `nil` so existing call sites stay
    /// source-compatible; the wizard renders identically when nil.
    var coordinatorForFallback: AppCoordinator?

    // MARK: - Wizard state

    private enum Step: Int, CaseIterable {
        case welcome, choose, restorePrevious, cleanup, confirm
    }

    @State private var step: Step = .welcome
    @State private var mode: CreationMode = .create
    @State private var chosenURL: URL?
    // BUG FIX (bug #1): Cache `DataMigrator.hasLegacyData()` once. Previously
    // the toggle's `if DataMigrator.hasLegacyData()` re-stat-ed legacy paths
    // on every body redraw — a per-frame `FileManager.fileExists` call inside
    // a SwiftUI view. Cached at init via `@State` initial value.
    @State private var hasLegacyData: Bool = DataMigrator.hasLegacyData()
    @State private var importLegacyData: Bool = DataMigrator.hasLegacyData()
    @State private var acknowledged: Bool = false
    @State private var errorMessage: String?
    @State private var isProvisioning: Bool = false

    /// Foreign items found inside the picked workspace folder. Populated by
    /// `goForward()` when the picked folder is not a previously-used Biscuits
    /// workspace and contains entries that aren't part of the standard
    /// layout. Drives the `.cleanup` step.
    @State private var foreignItems: [URL] = []

    /// Tracks whether the user is mid-confirmation on the destructive
    /// "Start Fresh" branch of the `.restorePrevious` step. When set, the
    /// view renders a confirm-or-cancel alert before deleting the existing
    /// `.biscuits/` directory.
    @State private var showStartFreshConfirm: Bool = false

    /// BUG FIX (bug #5): records conditional middle steps the user has
    /// actually entered, so the step indicator can render a sticky path
    /// instead of growing/shrinking under their feet. Without this, going
    /// `.choose` → `.cleanup` → `.confirm` would show "Step 4 of 4" on
    /// `.confirm` after showing "Step 3 of 4" on `.cleanup` — fine — but
    /// going back via `goBack` (which lands on `.choose`) would re-show
    /// the 3-capsule short path. With sticky tracking, once the user has
    /// visited `.cleanup` it stays in the rendered path for the rest of
    /// the wizard.
    @State private var visitedMiddleSteps: Set<Step> = []

    // MARK: - Phase 5 failure-sheet plumbing

    /// Drives `.sheet(isPresented:)` for `LinuxVMSetupErrorView`. Set
    /// `true` by the `.onChange` boot-state observer when the bundled
    /// agent environment fails; flipped back to `false` by any of the
    /// three sheet actions (Retry / Continue without / Dismiss).
    @State private var isSetupErrorSheetVisible: Bool = false

    /// Snapshot of the failure reason at sheet-present time. Captured
    /// from `LinuxVMBootState.failed(_)` and rendered inside the sheet
    /// so a subsequent boot-state flip doesn't mutate the displayed
    /// detail mid-read.
    @State private var capturedFailureReason: String = ""

    enum CreationMode: Equatable {
        case create   // NSSavePanel → new folder at chosen location
        case existing // NSOpenPanel → existing folder
    }

    // MARK: - View

    var body: some View {
        ZStack {
            // Full-window dimming so the wizard reads as the only
            // interaction surface available.
            Color.black.opacity(0.35).ignoresSafeArea()

            VStack(alignment: .leading, spacing: 22) {
                stepIndicator
                currentStepContent
                if let err = errorMessage {
                    errorStrip(err)
                }
                actions
            }
            .padding(28)
            .frame(width: 560)
            // `fixedSize(vertical: true)` makes the card hug its intrinsic
            // content height. Without this, the VStack stretched to match
            // the ZStack (which fills the window), which pulled the white
            // `windowBackgroundColor` fill full-height and looked like a
            // white wall down the middle of the screen — the "white page"
            // bug. The trailing `Spacer(minLength: 0)` that previously
            // pushed `actions` to the bottom has been removed for the same
            // reason; actions now sit naturally below the error strip.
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
        // Phase 5 first-run UX (LINUX_VM_GAPS.md 2026-05-19): a thin
        // toast at the top of the window announces the bundled
        // agent-environment boot. Anchored via `.overlay(alignment: .top)`
        // so the wizard card stays centered (receiver's pre-Phase-5 look)
        // while the banner floats at the top. `allowsHitTesting(false)`
        // keeps the wizard click-through. Hides itself when boot is
        // idle/ready/failed (failures route through the sheet below).
        .overlay(alignment: .top) {
            LinuxVMSetupBanner(vmState: vmStateForBootBanner)
                .padding(.top, 18)
                .allowsHitTesting(false)
                .accessibilityHidden(false)
        }
        // Trigger the bundled agent-environment runtime expand on first
        // mount. `LinuxVMRuntime.expandIfNeeded()` (Sources/Biscuits/
        // LinuxVM/LinuxVMRuntime.swift) pre-allocates the Phase 7 overlay
        // disk so the first agent-side rootfs write doesn't pay the
        // `dd`-allocation cost mid-conversation. Idempotent — re-calls
        // after success are cheap (state check + fileExists). The VM
        // itself is still booted downstream by `WorkspaceBootstrap.build()`
        // once the workspace is adopted; this hook does NOT boot the VM.
        // Wrapped in `Task.detached` so the wizard never blocks on it —
        // `expandIfNeeded()` is a synchronous fire-and-forget trigger
        // that internally spawns the async `dd` work.
        .onAppear {
            Task.detached(priority: .utility) {
                await MainActor.run {
                    LinuxVMRuntime.shared.expandIfNeeded()
                }
            }
        }
        // Failure sheet — appears when the bundled agent-environment boot
        // resolves to `.failed(_)`. The banner above does NOT render
        // failures inline; the sheet has full focus so the user can read
        // the details and act. We gate presentation off a tightly-scoped
        // helper rather than directly off `linuxVMBootState` so the sheet
        // is dismissible (`isPresented` flips back to `false` on dismiss).
        .sheet(isPresented: $isSetupErrorSheetVisible) {
            // Snapshot the failure detail at presentation time so a
            // post-flip retry doesn't blank the dialog mid-render.
            LinuxVMSetupErrorView(
                reason: capturedFailureReason,
                onRetry: {
                    isSetupErrorSheetVisible = false
                    Task.detached(priority: .userInitiated) {
                        await MainActor.run {
                            LinuxVMRuntime.shared.retry()
                        }
                    }
                },
                onContinueWithout: {
                    isSetupErrorSheetVisible = false
                    // Flip the bridge into in-process mode so file + shell
                    // ops route through `AgentOSFilesystem` / `AgentOSShell`
                    // instead of the (failed) VM. The bridge lives on
                    // `VMState.linuxBridge` — a `LinuxBridge?` that may
                    // be nil on first-run before workspace adoption, in
                    // which case the flip is unnecessary (no VM was
                    // attached anyway).
                    coordinatorForFallback?.vmState.linuxBridge?.vmMode = false
                },
                onDismiss: {
                    isSetupErrorSheetVisible = false
                }
            )
        }
        // Observe boot state so the sheet appears the moment the VM
        // resolves to `.failed(_)`. We capture the reason payload here
        // (rather than recomputing it inside the sheet body) so the
        // failure message can't shift under the user if the boot state
        // flips a second time while the sheet is on screen. When the
        // wizard is mounted without a `VMState` (the only call site as
        // of 2026-05-19), the observer compares two `.idle` values and
        // never fires — Phase 5 UX stays inert until the wiring lands.
        .onChange(of: vmStateForBootBanner?.linuxVMBootState ?? .idle) { newValue in
            if case .failed(let reason) = newValue {
                capturedFailureReason = reason
                isSetupErrorSheetVisible = true
            }
        }
    }

    // MARK: - Step indicator
    //
    // BUG FIX (bug #5): the indicator previously rendered all 5 enum
    // cases even though a typical run only hits 3 (welcome → choose →
    // confirm). Showing "Step 5 of 5" on `.confirm` after a 3-step
    // flow mislabeled the user's position. Recompute the visible-steps
    // list based on the current path: the conditional middle steps
    // (`.cleanup`, `.restorePrevious`) appear only once they're
    // actually reached.

    /// Steps shown in the indicator for the *current* flow. Conditional
    /// middle steps are surfaced only after the wizard has actually
    /// routed into them, so the indicator reflects what the user has
    /// experienced rather than a hypothetical maximum. Tracking is
    /// *sticky* — once visited, a middle step stays in the path so the
    /// count doesn't shrink after the user advances past it (which
    /// would otherwise look like progress being undone).
    private var visibleSteps: [Step] {
        var path: [Step] = [.welcome, .choose]
        if visitedMiddleSteps.contains(.restorePrevious) || step == .restorePrevious {
            path.append(.restorePrevious)
        }
        if visitedMiddleSteps.contains(.cleanup) || step == .cleanup {
            path.append(.cleanup)
        }
        path.append(.confirm)
        return path
    }

    private var stepIndicator: some View {
        let path = visibleSteps
        let currentIndex = path.firstIndex(of: step) ?? 0
        return HStack(spacing: 8) {
            ForEach(Array(path.enumerated()), id: \.offset) { idx, _ in
                Capsule()
                    .fill(idx <= currentIndex ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: 42, height: 4)
            }
            Spacer()
            Text("Step \(currentIndex + 1) of \(path.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var currentStepContent: some View {
        switch step {
        case .welcome:          welcomeStep
        case .choose:           chooseStep
        case .restorePrevious:  restorePreviousStep
        case .cleanup:          cleanupStep
        case .confirm:          confirmStep
        }
    }

    // MARK: - Step 2.4 — Restore previous workspace
    //
    // Shown when the user has picked a folder that ALREADY contains a
    // `.biscuits/` directory and at least one of the standard layout
    // subdirectories (ChatHistory, Skills, Files, Credentials). This is
    // the "use an existing Biscuits workspace from a prior install"
    // branch — restoring brings back the prior chat history + API
    // settings without forcing the user back through the API key setup
    // step. Choosing "Start Fresh" wipes `.biscuits/` and falls through
    // to the regular cleanup branch (owned by Task 1).

    @ViewBuilder
    private var restorePreviousStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Existing Biscuits workspace found")
                        .font(.title2.bold())
                    Text("Restore your previous chat history and settings?")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if let url = chosenURL {
                Text(url.path)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
                    .lineLimit(1)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(.textBackgroundColor).opacity(0.5))
                    )
            }

            Text("This folder already has Biscuits data (`.biscuits/` is present). Choose how to proceed:")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 10) {
                restoreActionCard(
                    icon: "arrow.down.doc.fill",
                    title: "Restore",
                    subtitle: "Adopt this workspace and reload prior settings (model, API key, instructions). Recommended.",
                    isPrimary: true,
                    action: {
                        Task { await performRestore() }
                    }
                )
                restoreActionCard(
                    icon: "trash.circle",
                    title: "Start Fresh",
                    subtitle: "Wipe the existing Biscuits data inside this folder and treat it as a brand-new workspace.",
                    isPrimary: false,
                    action: { showStartFreshConfirm = true }
                )
            }
        }
        // Confirm-and-destroy alert before we wipe `.biscuits/` and the
        // agent-managed subdirectories, resetting the workspace to a
        // freshly-picked state. Without this gate a mistaken click would
        // silently throw away every prior chat / skill / setting / file.
        .alert("Start fresh in this folder?", isPresented: $showStartFreshConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Start Fresh", role: .destructive) {
                Task { await performStartFresh() }
            }
        } message: {
            // BUG FIX (bug #4): enumerate the FULL list that
            // `performStartFresh` actually deletes. Previous message
            // only named `.biscuits/`, Downloads/, Documents/ — but the
            // actual wipe also removes ChatHistory/, Skills/, Files/,
            // and Credentials/. The user could agree thinking those four
            // were safe and then lose them.
            Text("This deletes `.biscuits/`, ChatHistory/, Skills/, Downloads/, Documents/, Files/, and Credentials/ inside the picked folder. Your existing chats, skills, files, credentials, and API config will be removed. This cannot be undone.")
        }
    }

    private func restoreActionCard(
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
        .disabled(isProvisioning)
    }

    // MARK: - Step 2.5 — Cleanup
    //
    // Shown only when the picked workspace folder is NOT already a Biscuits
    // workspace (heuristic: no `.biscuits/` present) AND a scan turned up
    // entries that don't belong to the recognised layout. The view owns its
    // own action buttons (Delete All / Pack & Move / Back), so the wizard's
    // standard footer is suppressed for this step — see `actions` below.

    @ViewBuilder
    private var cleanupStep: some View {
        if let url = chosenURL {
            WorkspaceCleanupView(
                items: foreignItems,
                workspaceRoot: url.resolvingSymlinksInPath().standardizedFileURL,
                onComplete: {
                    foreignItems = []
                    step = .confirm
                },
                onCancel: {
                    errorMessage = nil
                    foreignItems = []
                    // BUG FIX (bug #5 follow-up): clear visited-middle-steps
                    // tracking when bouncing back to the picker — see
                    // `goBack()` for the rationale.
                    visitedMiddleSteps.removeAll()
                    step = .choose
                }
            )
        } else {
            // Defensive — this case should never trigger because the wizard
            // only advances to `.cleanup` when `chosenURL` is non-nil.
            Text("No workspace folder selected.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Step 1 — Welcome

    private var welcomeStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Biscuits")
                        .font(.title.bold())
                    Text("Let's set up your workspace.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Text("Biscuits needs a folder to live in. This becomes your agent's entire filesystem — the agent can only read and write inside it.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 10) {
                modeCard(
                    mode: .create,
                    icon: "folder.badge.plus",
                    title: "Create a new workspace",
                    subtitle: "Pick a parent directory and we'll create a fresh folder inside it."
                )
                modeCard(
                    mode: .existing,
                    icon: "folder",
                    title: "Use an existing folder",
                    subtitle: "Point to a folder you've already set up (or a prior Biscuits workspace)."
                )
            }
        }
    }

    private func modeCard(
        mode cardMode: CreationMode,
        icon: String,
        title: String,
        subtitle: String
    ) -> some View {
        let isSelected = mode == cardMode
        return Button {
            mode = cardMode
        } label: {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 22))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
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
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected
                          ? Color.accentColor.opacity(0.08)
                          : Color(.textBackgroundColor).opacity(0.4))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Step 2 — Choose location

    private var chooseStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(mode == .create ? "Choose where to create your workspace" : "Select your existing workspace folder")
                .font(.title2.bold())

            Text(mode == .create
                 ? "We'll create a folder named \"Biscuits Workspace\" in the location you pick. You can rename it after."
                 : "Pick the root folder of a workspace. Biscuits-managed subdirectories will be added inside.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chosenURL?.lastPathComponent ?? "No folder chosen")
                        .font(.system(size: 14, weight: .medium))
                    Text(chosenURL?.path ?? "Click Choose to open the picker")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .truncationMode(.middle)
                        .lineLimit(1)
                }
                Spacer()
                Button("Choose…") { runFolderPicker() }
                    .controlSize(.small)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(.textBackgroundColor).opacity(0.5))
            )

            layoutPreview
        }
    }

    private var layoutPreview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What we'll create")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(alignment: .leading, spacing: 3) {
                previewLine("Biscuits Workspace/", "")
                previewLine("├── Downloads/", "Content the agent fetched")
                previewLine("├── Documents/", "Content the agent authored")
                previewLine("└── .biscuits/", "Hidden — chat history, skills, settings, vault")
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(.textBackgroundColor).opacity(0.4))
            )
        }
    }

    private func previewLine(_ path: String, _ note: String) -> some View {
        HStack {
            Text(path)
                .font(.system(.caption, design: .monospaced))
            if !note.isEmpty {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    // MARK: - Step 3 — Confirm

    private var confirmStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Ready to set up")
                .font(.title2.bold())

            if let url = chosenURL {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Workspace location")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    Text(url.path)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(.textBackgroundColor).opacity(0.5))
                )
            }

            Toggle(isOn: $acknowledged) {
                Text("I understand the agent can only access files inside this folder.")
                    .font(.callout)
            }
            .toggleStyle(.checkbox)

            // BUG FIX (bug #1): use cached `hasLegacyData` instead of
            // re-calling `DataMigrator.hasLegacyData()` on every redraw.
            if hasLegacyData {
                Toggle(isOn: $importLegacyData) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Also import my existing Biscuits data")
                            .font(.callout)
                        Text("Conversations, memory, skills, replays, and backups from prior installs.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
            }
        }
    }

    // MARK: - Error strip

    private func errorStrip(_ msg: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(msg)
                .font(.caption)
                .foregroundStyle(.red)
            Spacer()
        }
        .padding(10)
        .background(Color.red.opacity(0.08))
        .cornerRadius(8)
    }

    // MARK: - Actions (footer)
    //
    // Suppressed entirely on `.cleanup` because `WorkspaceCleanupView` owns
    // its own action buttons (Delete All / Pack & Move / Back). Showing the
    // wizard footer there would double up on Back and present a meaningless
    // "Continue" button — there's nothing to advance to until the inner
    // view's actions complete and call `onComplete`.

    @ViewBuilder
    private var actions: some View {
        // Both `.cleanup` and `.restorePrevious` own their own action
        // buttons (Delete/Move/Back for cleanup, Restore/Start Fresh for
        // restore). Suppress the standard wizard footer on both so we
        // don't double-up on Back and present a meaningless Continue.
        if step != .cleanup && step != .restorePrevious {
            HStack {
                if step != .welcome {
                    Button("Back") { goBack() }
                        .controlSize(.large)
                        .disabled(isProvisioning)
                }
                Spacer()
                Button {
                    Task { await goForward() }
                } label: {
                    HStack(spacing: 6) {
                        if isProvisioning { ProgressView().controlSize(.small) }
                        Text(forwardLabel)
                            .fontWeight(.semibold)
                    }
                    .padding(.horizontal, 6)
                }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(!canAdvance || isProvisioning)
            }
        } else if step == .restorePrevious {
            // Compact Back button only — the inner action cards drive the
            // forward transition. Without this the user gets stuck on
            // the restore step if they want to pick a different folder.
            HStack {
                Button("Back") { goBack() }
                    .controlSize(.large)
                    .disabled(isProvisioning)
                Spacer()
                if isProvisioning {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Navigation

    private var forwardLabel: String {
        switch step {
        case .welcome:          return "Continue"
        case .choose:           return "Continue"
        case .restorePrevious:  return "Continue"
        case .cleanup:          return "Continue"
        case .confirm:          return isProvisioning ? "Setting up…" : "Continue"
        }
    }

    private var canAdvance: Bool {
        switch step {
        case .welcome:          return true
        case .choose:           return chosenURL != nil
        case .restorePrevious:  return true
        case .cleanup:          return true
        case .confirm:          return acknowledged && chosenURL != nil
        }
    }

    private func goBack() {
        errorMessage = nil
        if step == .confirm {
            // From `.confirm`, skip back over the conditional middle steps
            // (`.cleanup`, `.restorePrevious`) — both are gated on folder
            // contents that may have changed since the user advanced.
            // Land directly on `.choose` so the picker can re-decide.
            //
            // BUG FIX (bug #5 follow-up): clear the visited-middle-steps
            // tracking. The re-picked folder may not trigger the same
            // conditional middle steps, and leaving stale entries here
            // would inflate the indicator's path count with steps the
            // new flow won't actually visit.
            visitedMiddleSteps.removeAll()
            step = .choose
            return
        }
        if step == .restorePrevious {
            // Same idea — back from restore goes to choose, not to a
            // half-evaluated state.
            visitedMiddleSteps.removeAll()
            step = .choose
            return
        }
        if let prev = Step(rawValue: step.rawValue - 1) {
            step = prev
        }
    }

    private func goForward() async {
        errorMessage = nil
        switch step {
        case .welcome:
            step = .choose
        case .choose:
            // Validate the chosen URL before deciding the next step.
            guard let url = chosenURL else { return }
            if let err = validate(url) {
                errorMessage = err
                return
            }
            // Decide which branch to run:
            //   1. If the folder already has `.biscuits/` AND any standard
            //      subdir → previously-used Biscuits workspace → route to
            //      `.restorePrevious` (this branch).
            //   2. Else if the folder exists and has foreign items → route
            //      to `.cleanup` (parallel agent's branch).
            //   3. Else → straight to `.confirm`.
            let canonical = url.resolvingSymlinksInPath().standardizedFileURL
            let fm = FileManager.default
            var isDir: ObjCBool = false
            let folderExists = fm.fileExists(atPath: canonical.path, isDirectory: &isDir) && isDir.boolValue

            if folderExists, isPreviouslyUsedWorkspace(at: canonical) {
                visitedMiddleSteps.insert(.restorePrevious)
                step = .restorePrevious
                return
            }

            // Cleanup branch (Task 1) — only reached when there is NO
            // `.biscuits/` AND foreign content was found. Mirror the
            // parallel agent's existing detection logic verbatim so the
            // two branches are mutually exclusive at the same decision
            // point.
            let alreadyBiscuits = fm.fileExists(
                atPath: canonical.appendingPathComponent(".biscuits", isDirectory: true).path
            )
            if folderExists && !alreadyBiscuits {
                do {
                    let foreign = try WorkspaceCleanupScanner.scan(workspaceRoot: canonical)
                    if !foreign.isEmpty {
                        foreignItems = foreign
                        visitedMiddleSteps.insert(.cleanup)
                        step = .cleanup
                        return
                    }
                } catch {
                    // Surface the error inline. Cleanup is preventative;
                    // if we can't even list the folder, asking the user
                    // to pick somewhere else is the safe move.
                    errorMessage = error.localizedDescription
                    return
                }
            }
            step = .confirm
        case .restorePrevious:
            // Footer is hidden on `.restorePrevious` so this case is
            // unreachable via the standard "Continue" button — the inner
            // restore action cards drive the transition via
            // `performRestore()` / `performStartFresh()`. Defensive
            // fallthrough.
            step = .confirm
        case .cleanup:
            // Footer is hidden on `.cleanup` so this case is unreachable
            // via UI; the inner view drives the transition. Defensive
            // fallthrough so a future refactor doesn't strand the user.
            step = .confirm
        case .confirm:
            await provision()
        }
    }

    // MARK: - Restore-previous-workspace detection
    //
    // True when the picked folder looks like an existing Biscuits workspace
    // from a prior install — it has a `.biscuits/` directory AND at least
    // one of the standard top-level subdirectories. We deliberately accept
    // The current layout (post-April 2026) has all internal data inside
    // `.biscuits/`, so the presence of `.biscuits/manifest.json` OR
    // `.biscuits/api.json` is the strongest single signal. The legacy
    // top-level dirs (`ChatHistory`, `Skills`, `Files`, `Credentials`) are
    // still checked so a folder from a pre-migration build is detected
    // before `WorkspaceProvisioner.migrateLegacyTopLevelDirs` folds them
    // away.
    private func isPreviouslyUsedWorkspace(at canonical: URL) -> Bool {
        let fm = FileManager.default
        let metadataDir = canonical.appendingPathComponent(".biscuits", isDirectory: true)
        var metaIsDir: ObjCBool = false
        guard fm.fileExists(atPath: metadataDir.path, isDirectory: &metaIsDir),
              metaIsDir.boolValue else {
            return false
        }

        // Strong signals from the new layout — either is enough.
        let manifestPath = metadataDir.appendingPathComponent("manifest.json").path
        if fm.fileExists(atPath: manifestPath) { return true }
        let apiConfigPath = metadataDir.appendingPathComponent("api.json").path
        if fm.fileExists(atPath: apiConfigPath) { return true }
        let newInternalChildren = ["chat-history", "skills", "files", "credentials"]
        for name in newInternalChildren {
            let child = metadataDir.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue {
                return true
            }
        }

        // Legacy signals — pre-migration top-level layout.
        let legacyChildren = ["ChatHistory", "Skills", "Files", "Credentials"]
        for name in legacyChildren {
            let child = canonical.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue {
                return true
            }
        }
        return false
    }

    // MARK: - Restore action — adopt + load persisted settings

    /// "Restore" branch: provision the workspace (idempotent on an existing
    /// one), then call `onComplete` so `AppCoordinator.adoptWorkspace`
    /// flips `AgentOSPaths.setRoot` AND triggers the settings-backup
    /// restore via `BiscuitsSettingsStore.restoreFromWorkspaceBackup` (the
    /// coordinator wires the call). We bypass the `.confirm` step entirely
    /// because the user has already explicitly opted in by clicking
    /// "Restore".
    private func performRestore() async {
        guard let url = chosenURL else { return }
        isProvisioning = true
        defer { isProvisioning = false }
        errorMessage = nil

        let handle: WorkspaceHandle
        do {
            handle = try WorkspaceProvisioner.provision(at: url)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        // Hand the workspace back to AppCoordinator. `adoptWorkspace`
        // ALSO calls `settingsStore.restoreFromWorkspaceBackup(workspace:)`
        // which reads `<workspace>/.biscuits/v2/settings.json`, decrypts
        // the at-rest fields, and merges identity-defining settings into
        // the live store. Failure inside the restore is non-fatal — the
        // user keeps the freshly-provisioned workspace and the regular
        // API-setup flow takes over.
        onComplete(handle)
    }

    // MARK: - Start Fresh action — wipe `.biscuits/` AND the agent dirs

    /// "Start Fresh" branch: delete the existing `.biscuits/` folder AND
    /// the standard agent-managed subfolders (ChatHistory, Skills, Downloads,
    /// Documents, Files, Credentials) inside the picked workspace, then
    /// re-run the choose-step decision logic. After the wipe the folder
    /// no longer trips the `isPreviouslyUsedWorkspace` check, so the
    /// wizard either lands in `.cleanup` (foreign items present) or
    /// `.confirm` (clean).
    ///
    /// BUG FIX: previously this only removed `.biscuits/`, leaving the
    /// agent's standard dirs intact. Because `WorkspaceCleanupScanner`
    /// treats those names as "recognised" (not foreign), they survived
    /// both the start-fresh wipe AND the cleanup scan. The user's mental
    /// model ("wipe everything, start clean") was violated — the new
    /// workspace inherited stale chat history, stale skills, stale files,
    /// and a Credentials vault encrypted under the old master key (now
    /// unreadable because the new `.biscuits/master.key` is fresh).
    private func performStartFresh() async {
        guard let url = chosenURL else { return }
        isProvisioning = true
        defer { isProvisioning = false }
        errorMessage = nil

        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        let fm = FileManager.default

        // Names removed in addition to `.biscuits/`. These are the standard
        // agent-managed top-level subfolders: anything that prior runs of
        // the agent would have populated. We deliberately do NOT touch
        // anything else — foreign items are handled by the cleanup branch
        // we route to immediately below.
        let toRemove = [
            ".biscuits",
            "ChatHistory",
            "Skills",
            "Downloads",
            "Documents",
            "Files",
            "Credentials"
        ]
        // Re-validate against the system-path blocklist at delete time, not
        // just at validate-time. Without this, a symlink swap between the
        // user confirming and the destructive walk could redirect the wipe at
        // (e.g.) `~/Documents` or `~/Library`. Belt-and-braces alongside the
        // per-target lstat below.
        do {
            try WorkspaceProvisioner.validateRootPath(canonical)
        } catch {
            errorMessage = "Workspace folder is no longer in a safe location — refusing to delete (\(error.localizedDescription))."
            return
        }

        var removalErrors: [String] = []
        for name in toRemove {
            let target = canonical.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: target.path) else { continue }
            // Defend against symlink swap between scan and delete: if the
            // child is a symlink, refuse to delete (would otherwise follow
            // the symlink and rm-rf wherever it points). Also re-verify the
            // canonical resolved target is still inside `canonical` so a
            // mid-flow `mv` cannot redirect us.
            let attrs = try? fm.attributesOfItem(atPath: target.path)
            if (attrs?[.type] as? FileAttributeType) == .typeSymbolicLink {
                removalErrors.append("\(name): refused (symbolic link)")
                continue
            }
            let resolvedTarget = target.resolvingSymlinksInPath().standardizedFileURL
            guard resolvedTarget.pathComponents.starts(with: canonical.pathComponents) else {
                removalErrors.append("\(name): refused (escapes workspace root)")
                continue
            }
            // Use NSWorkspace.recycle when available so a mis-classified
            // user item is recoverable from Trash. Fall back to removeItem
            // on iOS / non-AppKit builds.
            #if canImport(AppKit)
            let moveError: Error? = await withCheckedContinuation { cont in
                NSWorkspace.shared.recycle([resolvedTarget]) { _, err in
                    cont.resume(returning: err)
                }
            }
            if let moveError {
                removalErrors.append("\(name): \(moveError.localizedDescription)")
            } else {
                BiscuitsLog.storage.info("FirstRunSetupView.performStartFresh: trashed \(target.path, privacy: .public)")
            }
            #else
            do {
                try fm.removeItem(at: resolvedTarget)
                BiscuitsLog.storage.info("FirstRunSetupView.performStartFresh: removed \(target.path, privacy: .public)")
            } catch {
                removalErrors.append("\(name): \(error.localizedDescription)")
            }
            #endif
        }
        if !removalErrors.isEmpty {
            errorMessage = "Could not fully clear the workspace: \(removalErrors.prefix(3).joined(separator: "; "))" + (removalErrors.count > 3 ? "…" : "")
            return
        }

        // Re-evaluate. With the agent dirs and `.biscuits/` gone the folder
        // either has foreign items (→ cleanup) or is clean (→ confirm).
        do {
            let foreign = try WorkspaceCleanupScanner.scan(workspaceRoot: canonical)
            if !foreign.isEmpty {
                foreignItems = foreign
                visitedMiddleSteps.insert(.cleanup)
                step = .cleanup
            } else {
                step = .confirm
            }
        } catch {
            // Scan failed — surface the error and let the user back up.
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Folder picker

    private func runFolderPicker() {
        errorMessage = nil
        let fm = FileManager.default
        let panel = NSOpenPanel()
        panel.title = mode == .create ? "Choose parent folder" : "Choose existing workspace"
        panel.message = mode == .create
            ? "Pick a location for your new Biscuits Workspace folder."
            : "Pick the root folder of your existing Biscuits Workspace."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = mode == .create ? "Use this location" : "Use this folder"
        panel.directoryURL = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents", isDirectory: true)
        guard panel.runModal() == .OK, let picked = panel.url else { return }

        if mode == .create {
            // Append "Biscuits Workspace" so the user gets a tidy container
            // even when they picked ~/Documents/ directly. If they picked
            // a folder whose name is already "Biscuits Workspace", honor
            // it as-is to avoid double nesting.
            let final = picked.lastPathComponent == "Biscuits Workspace"
                ? picked
                : picked.appendingPathComponent("Biscuits Workspace", isDirectory: true)
            chosenURL = final
        } else {
            chosenURL = picked
        }
    }

    // MARK: - Validation

    /// Returns a user-facing error string if the chosen location is
    /// unacceptable. Nil if validation passes.
    private func validate(_ url: URL) -> String? {
        let fm = FileManager.default
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let path = resolved.path

        // BUG FIX (bug #3): explicitly reject the filesystem root. The
        // provisioner's `systemPathPrefixes` list does NOT contain "/",
        // so a user who symlinked or otherwise selected `/` would slip
        // past every system-prefix check (none of "/System", "/Library",
        // etc. are equal-to or a prefix-of "/"). Adopting "/" as the
        // workspace would then wipe the whole disk on cleanup or
        // start-fresh.
        if path == "/" {
            return "Don't use the filesystem root as a workspace. Pick a folder inside your home directory."
        }

        // Blocklist system paths. The provisioner will also check this,
        // but the wizard can give a more helpful inline message.
        let blockedPrefixes = WorkspaceProvisioner.systemPathPrefixes
        for prefix in blockedPrefixes {
            if path == prefix || path.hasPrefix(prefix + "/") {
                return "This folder is inside a system directory (\(prefix)). Pick somewhere inside your home folder."
            }
        }

        // BUG FIX: refuse the user's bare home directory and common
        // personal-data folders as the workspace root. Without this guard,
        // `.existing` mode would route the user into the cleanup wizard
        // with their entire home as foreign content — `~/Library` is not
        // in the recognised-names whitelist and "Delete All" would wipe
        // it. Personal subfolders like `~/Pictures` are still pickable
        // because legitimate users may dedicate them as workspaces, but
        // the home root itself is never a valid choice.
        let homePath = fm.homeDirectoryForCurrentUser
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        if path == homePath {
            return "Don't use your home folder directly as a workspace. Pick a subfolder (or create a new \"Biscuits Workspace\" inside it)."
        }

        // BUG FIX (CRITICAL): refuse OS-managed user folders (~/Library,
        // ~/Pictures, ~/Movies, ~/Music). The provisioner's validateRootPath
        // rejects these, but the wizard routes the user into the cleanup
        // scanner BEFORE the provisioner runs. Picking ~/Library would
        // let WorkspaceCleanupScanner.deleteForeignItems trash every app's
        // preference/cache data before the provisioner ever gets a chance
        // to refuse. Use case-insensitive comparison to match APFS/HFS+
        // semantics (same approach as WorkspaceProvisioner.pathMatchesPrefix).
        for managed in WorkspaceProvisioner.managedUserFolderRelatives {
            let managedPath = (homePath as NSString).appendingPathComponent(managed)
            if path.compare(managedPath, options: .caseInsensitive) == .orderedSame
                || path.range(of: managedPath + "/", options: [.caseInsensitive, .anchored]) != nil {
                return "This folder (\(managed)) is managed by macOS. Pick a different location for your workspace."
            }
        }

        // Refuse anything inside a .app bundle. Symlink resolution above
        // means a symlink into a bundle would still be caught here.
        // BUG FIX (bug #2): `contains(".app/")` only catches paths INSIDE
        // an app bundle. A user picking the bundle root itself (e.g.
        // `/Applications/Foo.app`) ends in `.app` with no trailing slash
        // and bypassed the check. Add a `hasSuffix(".app")` guard so the
        // bundle root is also rejected.
        if path.contains(".app/") || path.hasSuffix(".app") {
            return "This folder is inside an application bundle. Pick a regular folder."
        }

        // BUG FIX (MEDIUM): refuse iCloud-Drive paths. Adopting an
        // iCloud-synced folder as the workspace breaks several core
        // invariants:
        //   1. The Credentials vault `master.key` would sync across all
        //      the user's Macs, defeating the per-device master-key model.
        //   2. The agent event SQLite database is single-writer; two
        //      Macs both running Biscuits against the same iCloud folder
        //      will corrupt it under concurrent access.
        //   3. iCloud's FileProvider can present placeholder files that
        //      stat-fail on partial download; `WorkspaceCleanupScanner`
        //      would see those as foreign content.
        // The user can still opt into a non-iCloud subfolder under their
        // home directory, which is the intended setup.
        let mobileDocsPrefix = (fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents"))
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        if path == mobileDocsPrefix || path.hasPrefix(mobileDocsPrefix + "/") {
            return "iCloud Drive folders aren't supported as workspaces. Pick a local folder — iCloud sync corrupts the agent's database under concurrent access and exposes the encrypted credentials vault to your other Macs."
        }

        // Parent dir must be writable for "create" mode (since the
        // target folder may not yet exist). Existing-folder mode checks
        // the folder itself.
        let checkURL = mode == .create ? resolved.deletingLastPathComponent() : resolved
        let checkPath = checkURL.path
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: checkPath, isDirectory: &isDir), isDir.boolValue else {
            return "That folder doesn't exist yet. Choose an existing parent folder."
        }
        if !fm.isWritableFile(atPath: checkPath) {
            return "You don't have write permission for this folder."
        }

        // Free-space probe. 100 MB is the plan's minimum.
        if let attrs = try? fm.attributesOfFileSystem(forPath: checkPath),
           let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value,
           free < 100 * 1024 * 1024 {
            let fmt = ByteCountFormatter()
            fmt.countStyle = .file
            return "Not enough free space (\(fmt.string(fromByteCount: free))). Need at least 100 MB."
        }
        return nil
    }

    // MARK: - Provision + migrate + handoff

    /// Final step: run `WorkspaceProvisioner.provision`, optionally
    /// `DataMigrator.migrate`, then hand the handle back.
    private func provision() async {
        guard let url = chosenURL else { return }
        isProvisioning = true
        defer { isProvisioning = false }
        errorMessage = nil
        do {
            let handle = try WorkspaceProvisioner.provision(at: url)
            // BUG FIX (bug #1): use cached `hasLegacyData` rather than re-statting
            // legacy paths at provision time.
            if importLegacyData && hasLegacyData {
                try DataMigrator.migrate(into: handle)
            }
            onComplete(handle)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
