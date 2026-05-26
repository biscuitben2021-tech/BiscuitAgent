import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

/// Lifecycle of the bundled Alpine Linux VM (see `LinuxVM` in
/// `LinuxVM/LinuxVMHost.swift`). Ticked by `LinuxVM.bootInBackground(state:)`
/// during app launch so the chat header can render a "Warming up agent
/// environment…" pill while the kernel boots and disappear once the shell
/// is reachable. Equatable so SwiftUI views can cleanly use `.onChange`
/// or `==` against the published value.
enum LinuxVMBootState: Equatable {
    case idle
    case booting
    case ready
    case failed(String)

    /// True when the chat-header pill (see `LinuxVMBootPill` in
    /// `Views/Chat/ChatView.swift`) should render. We surface the pill
    /// only for `.booting` and `.failed(_)` — `.idle` and `.ready` are
    /// the "everything is fine" terminal states and don't need any chrome.
    var isVisible: Bool {
        switch self {
        case .booting, .failed: return true
        case .idle, .ready: return false
        }
    }
}

/// Single source of truth for the entire VM. Both the GUI and the MCP agent layer
/// read and write to this. Changes publish to SwiftUI views automatically.
@MainActor
final class VMState: ObservableObject {
    @Published var session: VMSession
    @Published var installedApps: [VMAppDescriptor]
    @Published var fileTree: VMFileNode?

    @Published var vmBusyGuard = VMBusyGuard()

    /// The Linux bridge — single source of truth for all file/shell operations.
    /// HIGH fix (deep-bug-hunt): made @Published so views that depend on
    /// bridge state (AgentOSReadinessBanner, AgentOSHealthView) re-render
    /// when the bridge is swapped in or its properties change.
    @Published var linuxBridge: LinuxBridge?

    /// Weak reference to the Linux VM host. Wired in `WorkspaceBootstrap.build`
    /// after `LinuxVM.init()`, consumed by `AppCoordinator.shutdownLinuxVM()`
    /// (BUG-4 fix). `weak` because `LinuxVM` is owned by the bootstrap closure
    /// scope (and indirectly by the bootTask it spawns) — VMState should not
    /// keep it alive past the natural lifetime.
    weak var linuxVM: LinuxVM?

    /// Lifecycle of the bundled Alpine Linux VM. Updated by
    /// `LinuxVM.bootInBackground(state:)` at app launch and consumed by
    /// `ChatView` to render the "Warming up agent environment…" pill.
    ///
    /// The `didSet` updates the pill dwell-time timestamps (`pillFirstVisibleAt`
    /// / `pillLastStillVisibleAt`) so a sub-second boot still keeps the pill
    /// on screen for `pillMinimumDwellSeconds`. Without that, a 50–100ms
    /// transition from `.idle → .booting → .ready` would mean the user
    /// never perceives the pill at all.
    @Published var linuxVMBootState: LinuxVMBootState = .idle {
        didSet {
            updatePillDwellTimestamps(old: oldValue, new: linuxVMBootState)
        }
    }

    // MARK: - Linux VM boot-pill dwell timing
    //
    // Phase 4 polish: even on machines where Alpine boots in <1s (warm cache,
    // fast SSD, no first-launch ISO copy), the user reports the pill flashes
    // too fast to perceive — or doesn't appear visually at all because the
    // SwiftUI mount/transition pipeline coalesces the in/out invalidations.
    // We solve this by holding the pill on screen for a minimum dwell window
    // after it first becomes visible, independent of the underlying state.

    /// Minimum time the pill stays visible after it first appears. Anything
    /// shorter than this caused the "I never saw the pill" report. 2s is
    /// long enough for the eye to register the pill + read its first word
    /// ("Warming…"), short enough that a successful boot still feels snappy.
    static let pillMinimumDwellSeconds: TimeInterval = 2.0

    /// Wall-clock instant the pill first became visible during this app
    /// launch's boot. `nil` until the first `.booting` / `.failed` transition.
    /// Cleared after the dwell window fully expires AND the state is no
    /// longer visible — never reset across visible→non-visible→visible
    /// flips within a single app launch.
    @Published private(set) var pillFirstVisibleAt: Date?

    /// Most recent instant the pill was unambiguously visible (state
    /// `isVisible == true`). When state flips to non-visible, this remains
    /// frozen so `pillShouldRemainVisible` can compute the residual dwell.
    @Published private(set) var pillLastStillVisibleAt: Date?

    /// One-shot timer that fires when the dwell window expires, so SwiftUI
    /// re-evaluates `pillShouldRemainVisible` and hides the pill. Scheduled
    /// only while we are inside a dwell hold (state non-visible but window
    /// not yet expired). Invalidated and re-scheduled on every relevant
    /// state transition.
    private var pillDwellExpiryTimer: Timer?

    /// True when the chat-view overlay should keep `LinuxVMBootPill` on
    /// screen. This is the union of:
    ///   1. The underlying state is *currently* visible (`.booting` /
    ///      `.failed`), OR
    ///   2. The state was visible within the last
    ///      `pillMinimumDwellSeconds` — i.e. we are inside the dwell-hold
    ///      window so a sub-second `.booting → .ready` still surfaces the
    ///      pill long enough for the user to perceive it.
    var pillShouldRemainVisible: Bool {
        if linuxVMBootState.isVisible { return true }
        guard let last = pillLastStillVisibleAt else { return false }
        return Date().timeIntervalSince(last) < Self.pillMinimumDwellSeconds
    }

    /// What `LinuxVMBootPill` should render *right now*. While the actual
    /// state is visible we pass it straight through; while we're inside the
    /// dwell-hold window (state has already flipped to `.idle` / `.ready`
    /// but we're still showing the pill so the user can perceive it) we
    /// pin to `.booting` so the pill doesn't render `EmptyView()` mid-hold.
    /// The pin to `.booting` is correct even if the actual last visible
    /// state was `.failed(_)` — failures need to stay on screen until the
    /// user actively dismisses them, so the dwell hold never applies there
    /// (the pill stays visible naturally because `.failed.isVisible == true`).
    var pillDisplayState: LinuxVMBootState {
        if linuxVMBootState.isVisible { return linuxVMBootState }
        // We're inside the dwell hold (gated above by pillShouldRemainVisible).
        // Choose .booting as the held-display value — see comment above.
        return .booting
    }

    /// `didSet`-driven bookkeeping for the dwell window. Two responsibilities:
    ///   1. Refresh `pillFirstVisibleAt` / `pillLastStillVisibleAt` whenever
    ///      the underlying state is visible.
    ///   2. When the state flips visible → non-visible, schedule a one-shot
    ///      timer at `pillLastStillVisibleAt + pillMinimumDwellSeconds` so
    ///      SwiftUI re-publishes once and the gated overlay collapses.
    /// We intentionally do NOT run a continuous 250ms ticker — the user can
    /// leave the app running for days with the VM ready, and a perpetual
    /// timer would be wasted main-loop work. A single short-lived timer
    /// inside the dwell window is enough.
    private func updatePillDwellTimestamps(old: LinuxVMBootState, new: LinuxVMBootState) {
        let now = Date()
        if new.isVisible {
            // First-ever visible flip captures both timestamps. Subsequent
            // ticks (e.g. .booting → .failed) only bump `last`; `first`
            // remains anchored to the user's earliest perception of the pill.
            if pillFirstVisibleAt == nil {
                pillFirstVisibleAt = now
            }
            pillLastStillVisibleAt = now
            // Any pending dwell-expiry timer is now moot — we're visible again.
            pillDwellExpiryTimer?.invalidate()
            pillDwellExpiryTimer = nil
        } else if old.isVisible && !new.isVisible {
            // visible → non-visible: schedule the dwell-window expiry.
            scheduleDwellExpiryTimer()
        }
        // non-visible → non-visible (e.g. .idle → .ready before any boot
        // ever started): no-op. The pill never appeared, so there's no
        // dwell window to hold.
    }

    /// Schedule a single Timer that fires when the dwell hold for the
    /// pill expires. Triggers an `objectWillChange.send()` so SwiftUI
    /// re-evaluates `pillShouldRemainVisible` and the parent overlay
    /// gate in `ChatView` collapses.
    private func scheduleDwellExpiryTimer() {
        pillDwellExpiryTimer?.invalidate()
        guard let last = pillLastStillVisibleAt else { return }
        let elapsed = Date().timeIntervalSince(last)
        let remaining = Self.pillMinimumDwellSeconds - elapsed
        if remaining <= 0 {
            // Dwell window already passed before we got here. Nothing to do —
            // `pillShouldRemainVisible` will already report false.
            return
        }
        // +20ms epsilon so the timer fires *after* the window genuinely
        // expires, not exactly on the boundary (Timer doesn't promise
        // sub-millisecond precision).
        let interval = remaining + 0.020
        pillDwellExpiryTimer = Timer.scheduledTimer(withTimeInterval: interval,
                                                    repeats: false) { [weak self] _ in
            // Timer fires on the same RunLoop it was scheduled on (the main
            // RunLoop here, since we're @MainActor when scheduling). The
            // closure body is nonetheless `@Sendable` and non-isolated, so we
            // hop to MainActor via a short-lived Task before touching
            // @MainActor-isolated state.
            guard let self else { return }
            Task { @MainActor in
                self.pillDwellExpiryTimer = nil
                // Force a SwiftUI invalidation. The published value we touch
                // doesn't actually change — the computed property reads
                // `Date()` — but we need the parent view tree to re-evaluate.
                self.objectWillChange.send()
            }
        }
    }

    // MARK: - Fullscreen Terminal (Phase 2)

    /// When true, the entire ContentView shows the fullscreen terminal overlay
    /// instead of the normal DesktopView. Toggled via dock double-click,
    /// window chrome button, or keyboard shortcut.
    @Published var isTerminalFullscreen: Bool = false

    /// Window states saved before entering fullscreen terminal so they can be
    /// restored on exit.
    private var preFullscreenWindowStates: [(id: UUID, state: VMWindowState)]?

    /// Toggle fullscreen terminal mode. On entry, stores the current window
    /// states and minimizes all windows. On exit, restores the previous state.
    func toggleTerminalFullscreen() {
        if isTerminalFullscreen {
            exitTerminalFullscreen()
        } else {
            enterTerminalFullscreen()
        }
    }

    private func enterTerminalFullscreen() {
        // BUG FIX: the comment on `toggleTerminalFullscreen` promised that
        // entering fullscreen minimizes all windows so the terminal can take
        // over the screen, but the previous implementation only saved the
        // states — it never mutated them, so background windows kept rendering
        // and any click bubbled through to them. Capture-then-minimize matches
        // the documented behaviour.
        preFullscreenWindowStates = session.openWindows.map { ($0.id, $0.state) }
        for i in session.openWindows.indices {
            session.openWindows[i].state = .minimized
            session.openWindows[i].isActive = false
        }
        isTerminalFullscreen = true
        logActivity(.appOpened, appID: "terminal", title: "Terminal entered fullscreen")
    }

    private func exitTerminalFullscreen() {
        isTerminalFullscreen = false
        // Restore previous window states
        if let saved = preFullscreenWindowStates {
            for entry in saved {
                if let idx = session.openWindows.firstIndex(where: { $0.id == entry.id }) {
                    session.openWindows[idx].state = entry.state
                }
            }
        }
        preFullscreenWindowStates = nil
        logActivity(.appClosed, appID: "terminal", title: "Terminal exited fullscreen")
    }

    // MARK: - Shadow Mode (Feature 15)

    /// When true, the agent renders a phase-by-phase plan card BEFORE
    /// executing tools so the user sees what's about to happen. Tools then
    /// run for real — Plan Mode is a visualization layer, not a dry-run.
    /// (Pre-2026-04 this was `shadowMode` and short-circuited every write.)
    @Published var planMode: Bool = false

    /// Phase-by-phase plan generated at the start of a Plan Mode turn.
    /// Drives the `ShadowPlanCardView` in chat AND the
    /// `ShadowPlanOverlayView` on the desktop so the user sees what the
    /// agent intends to do BEFORE the executor moves through the phases.
    /// Cleared when Plan Mode toggles off, when a new turn begins, or
    /// when the user explicitly dismisses it.
    @Published var shadowPlan: ShadowPlan?

    /// Phase IDs the user has expanded in the plan card to inspect the tool
    /// list. Held on `VMState` so the chat card and the desktop overlay share a
    /// single source of truth — expanding in chat also expands in the overlay.
    @Published var shadowPlanExpandedPhaseIDs: Set<UUID> = []

    // MARK: - Draft Mode
    //
    // Mutually exclusive with `planMode`. When ON, mutating tool calls are
    // queued into a `DraftRun` instead of executing live; the chat shows a
    // review card that the user approves/rejects per phase. Read-only tool
    // calls still execute live so the agent can investigate before drafting
    // writes.

    /// User-facing toggle. Lifecycle managed by the next coder via
    /// `setDraftMode(_:)`; views bind directly to read this.
    @Published var draftMode: Bool = false

    /// Mirrors `DraftRunStore.currentDraft` for the active conversation so
    /// views can observe without injecting the store. Kept in sync by the
    /// coordinator layer.
    @Published var currentDraftRun: DraftRun?

    /// Set to `true` when a previously-persisted draft for the active
    /// conversation is found in `.awaitingReview` on launch / chat switch.
    /// Drives the "you have a pending draft" banner.
    @Published var draftResumeBannerShown: Bool = false

    // MARK: - Activity ticker
    //
    // Rolling buffer of the most recent agent actions. Fed from
    // `AssistantStatusHelpers.updateToolStatus`. Max 20 entries; the
    // ticker view shows the last 6. Cleared when a turn ends and
    // `trimStaleActivity()` runs on a timer.

    @Published var activityTicker: [AgentActivityEntry] = []

    /// Append a new "running" entry, or upgrade the most recent running
    /// entry with the same label to final state.
    func pushActivity(icon: String, label: String) {
        // If the last entry is still running with the same label, don't dup.
        if let last = activityTicker.last, last.outcome == .running, last.label == label {
            return
        }
        activityTicker.append(AgentActivityEntry(icon: icon, label: label))
        if activityTicker.count > 20 {
            activityTicker.removeFirst(activityTicker.count - 20)
        }
    }

    /// Mark the most recent running entry as completed.
    func completeLatestActivity(success: Bool = true) {
        guard let idx = activityTicker.lastIndex(where: { $0.outcome == .running }) else { return }
        activityTicker[idx].outcome = success ? .done : .failed
        activityTicker[idx].endedAt = Date()
    }

    /// Clear activity entries older than 30s. Call on a timer or on turn end.
    func trimStaleActivity() {
        let cutoff = Date().addingTimeInterval(-30)
        activityTicker.removeAll(where: {
            if let end = $0.endedAt { return end < cutoff }
            return false
        })
    }

    /// The conversation currently being processed by `AssistantService.send(...)`.
    /// Set at the top of every turn and cleared in the `defer`. Lets tools that
    /// don't otherwise see conversation context (e.g. `CodeActTool`) key their
    /// per-conversation state without threading IDs through the tool router.
    /// Mirrors the existing `weak var vmState` access pattern used by
    /// `LinuxBridge` and `PermissionMatrix`.
    @Published var currentConversationID: UUID?

    /// Legacy filesystem for internal storage (settings, sessions — NOT user content).
    let fileSystem: VMFileSystem

    private let sessionStore: VMSessionStore
    private var autoSaveTimer: Timer?

    init(fileSystem: VMFileSystem = VMFileSystem(),
         sessionStore: VMSessionStore = .shared) {
        self.fileSystem = fileSystem
        self.sessionStore = sessionStore
        self.session = VMSession()
        self.installedApps = VMAppRegistry.builtInApps
        startAutoSave()
    }

    deinit {
        autoSaveTimer?.invalidate()
        // The pill dwell-expiry timer is scoped to a single boot's dwell
        // window so it's almost always nil by the time `deinit` fires, but
        // explicit invalidation here is cheap insurance against leaks if
        // the app tears down VMState mid-boot.
        pillDwellExpiryTimer?.invalidate()
    }

    // MARK: - Window Management

    func openWindow(appID: String, title: String? = nil) {
        guard let app = installedApps.first(where: { $0.id == appID }) else { return }
        let maxZ = session.openWindows.map(\.zIndex).max() ?? 0
        let window = VMWindow(appID: appID, title: title ?? app.name,
                              frame: app.defaultWindowSize, zIndex: maxZ + 1)
        deactivateAllWindows()
        session.openWindows.append(window)
        logActivity(.appOpened, appID: appID, title: "Opened \(app.name)")
    }

    func closeWindow(id: UUID) {
        guard let window = session.openWindows.first(where: { $0.id == id }) else { return }
        session.openWindows.removeAll { $0.id == id }
        logActivity(.appClosed, appID: window.appID, title: "Closed \(window.title)")
    }

    func focusWindow(id: UUID) {
        guard let idx = session.openWindows.firstIndex(where: { $0.id == id }) else { return }
        let maxZ = session.openWindows.map(\.zIndex).max() ?? 0
        let needsRestore = session.openWindows[idx].state == .minimized
        let alreadyFocused = session.openWindows[idx].isActive
            && session.openWindows[idx].zIndex == maxZ
        // Skip the @Published cascade entirely when the window is
        // already active and on top — the chrome's `onTapGesture` fires
        // on every click in the body, and incrementing zIndex / running
        // `deactivateAllWindows` for a no-op would re-render the
        // ForEach<VMWindow> in DesktopView, which can interrupt the
        // in-flight title-bar drag gesture and make the window appear
        // to lag the cursor.
        if alreadyFocused && !needsRestore { return }
        deactivateAllWindows()
        session.openWindows[idx].isActive = true
        session.openWindows[idx].zIndex = maxZ + 1
        // Only restore from .minimized — clicking anywhere on a
        // maximized window used to flip it back to .normal because
        // `WindowChromeView.body.onTapGesture` calls focusWindow on
        // every click. That made tab clicks (or any click on the
        // window's content) shrink the window. Maximized stays
        // maximized; only the dock's "raise" path needs the
        // minimized-to-normal restore.
        if needsRestore {
            session.openWindows[idx].state = .normal
        }
    }

    func minimizeWindow(id: UUID) {
        if let idx = session.openWindows.firstIndex(where: { $0.id == id }) {
            session.openWindows[idx].state = .minimized
            session.openWindows[idx].isActive = false
        }
    }

    func maximizeWindow(id: UUID) {
        if let idx = session.openWindows.firstIndex(where: { $0.id == id }) {
            session.openWindows[idx].state = .maximized
            session.openWindows[idx].isActive = true
        }
    }

    func moveWindow(id: UUID, to frame: VMWindowFrame) {
        if let idx = session.openWindows.firstIndex(where: { $0.id == id }) {
            session.openWindows[idx].frame = frame
        }
    }

    func updateWindowTitle(id: UUID, title: String) {
        if let idx = session.openWindows.firstIndex(where: { $0.id == id }) {
            session.openWindows[idx].title = title
        }
    }

    var activeWindow: VMWindow? { session.openWindows.first(where: \.isActive) }

    func windowsForApp(_ appID: String) -> [VMWindow] {
        session.openWindows.filter { $0.appID == appID }
    }

    // MARK: - Agent State

    func updateAgentStatus(_ status: VMAgentStatus, task: String = "",
                           appID: String? = nil, file: String? = nil, progress: Double = 0) {
        session.agentState.update(status: status, task: task, appID: appID, file: file, progress: progress)
    }

    // MARK: - Plan Mode controls

    /// Turn Plan Mode ON. Tools still execute for real — Plan Mode is a
    /// visualization layer that produces a phase-by-phase plan card BEFORE
    /// the executor runs through the phases. (Pre-2026-04 this was a
    /// "shadow mode" that short-circuited every write; no more.)
    func enablePlanMode() {
        planMode = true
        logActivity(.appOpened, title: "Plan Mode enabled",
                    detail: "Tool calls will preview a phase-by-phase plan before running for real.")
    }

    /// Turn Plan Mode OFF. The agent reverts to direct execution with no
    /// pre-flight plan card.
    func disablePlanMode() {
        planMode = false
        // Drop the in-progress plan so the chat doesn't show a stale phase
        // list against a now-direct-execution turn.
        clearShadowPlan()
        logActivity(.appClosed, title: "Plan Mode disabled", detail: "")
    }

    /// Toggle entry point for the dock button.
    func togglePlanMode() {
        if planMode { disablePlanMode() } else { enablePlanMode() }
    }

    /// Mutual-exclusion-aware Plan Mode setter. Routing the toggle through
    /// here turns Draft Mode OFF when Plan Mode comes ON, so the two
    /// visualization layers never overlap. Existing direct writes to
    /// `planMode` still compile — this method is an ADDITIVE entry point
    /// for the new Draft Mode toggle path.
    ///
    /// BUG FIX (foundation audit): the previous implementation set
    /// `draftMode = false` directly, skipping `setDraftMode(false)` and
    /// dropping the logActivity entry for "Draft Mode disabled". Route
    /// through the helper so the activity feed stays accurate when the
    /// user flips Plan Mode on while Draft Mode is active.
    func setPlanMode(_ enabled: Bool) {
        if enabled {
            if draftMode { setDraftMode(false) }
            if !planMode { enablePlanMode() }
        } else {
            if planMode { disablePlanMode() }
        }
    }

    // MARK: - Draft Mode controls

    /// Mutual-exclusion-aware Draft Mode setter. Turning Draft Mode ON
    /// turns Plan Mode OFF — only one of the two visualization layers can
    /// be active at a time. Turning Draft Mode OFF does NOT clear
    /// `currentDraftRun`: an already-queued draft can outlive its toggle
    /// because the toggle controls whether the NEXT send drafts, not
    /// whether an in-flight draft is reviewable.
    func setDraftMode(_ enabled: Bool) {
        if enabled {
            if planMode { disablePlanMode() }
            draftMode = true
            logActivity(.appOpened, title: "Draft Mode enabled",
                        detail: "Mutating tool calls will be queued for your review before running.")
        } else {
            draftMode = false
            logActivity(.appClosed, title: "Draft Mode disabled", detail: "")
        }
    }

    /// Toggle entry point for the dock button — symmetric with
    /// `togglePlanMode`. Does NOT persist into `BiscuitsSettings` (the
    /// dock button is an in-session toggle, matching the Plan Mode
    /// behaviour). The chat `+` menu's `ChatViewModel.setDraftMode(_:)`
    /// is the persistence-aware entry point.
    func toggleDraftMode() {
        setDraftMode(!draftMode)
    }

    // MARK: - Shadow plan controls
    //
    // Source of truth for Plan Mode's chat card + desktop overlay. Plan Mode
    // is a VISUALIZATION layer — execution is unconditionally real, the plan
    // here is just the UI scaffold the planner drew up front and the
    // executor advances as REAL tool calls fire. The type names still carry
    // the "shadow" prefix from the pre-2026-04 dry-run feature; the data
    // shape is identical, only the semantics moved.

    /// Install a freshly generated phase plan for the in-progress Plan Mode
    /// turn. Resets the expanded-phase set so the new plan starts collapsed.
    func setShadowPlan(_ plan: ShadowPlan) {
        shadowPlan = plan
        shadowPlanExpandedPhaseIDs = []
    }

    /// Drop the current plan + expanded-phase tracking. Called when Plan Mode
    /// toggles off, when the user dismisses the chat card, and at the top of
    /// each new turn (so a stale plan from the previous prompt doesn't sit
    /// across the next one).
    func clearShadowPlan() {
        shadowPlan = nil
        shadowPlanExpandedPhaseIDs = []
    }

    /// Toggle the expanded state of a single phase. The card reads from
    /// `shadowPlanExpandedPhaseIDs.contains(...)` so this drives both the chat
    /// card and the desktop overlay simultaneously.
    func toggleShadowPlanPhaseExpansion(_ phaseID: UUID) {
        if shadowPlanExpandedPhaseIDs.contains(phaseID) {
            shadowPlanExpandedPhaseIDs.remove(phaseID)
        } else {
            shadowPlanExpandedPhaseIDs.insert(phaseID)
        }
    }

    /// Hard cap on observed-tool entries kept per phase. Without this, an
    /// agent that hammers the same tool 50× in a turn would balloon the
    /// `observedTools` array, every append republishing `shadowPlan` and
    /// rebuilding the chat card + desktop overlay tree. Six is enough for
    /// the user to see the actual tool flow without unbounded growth.
    private static let shadowPlanObservedToolsCap = 6

    /// Advance the active-phase pointer based on a tool call that just fired.
    /// Strategy: find the earliest non-completed phase that lists this tool;
    /// promote it to `.active` and mark every earlier phase `.done`. If no
    /// phase explicitly lists the tool, leave the pointer where it is — the
    /// arrow stays on the last phase the agent was working on instead of
    /// jumping to a wrong phase. Records the tool name on the active phase so
    /// the expanded view can show what actually fired vs. what was planned.
    ///
    /// Re-publishes `shadowPlan` ONLY when something actually changed —
    /// otherwise rapid-fire tool calls trigger `objectWillChange` floods that
    /// rebuild the entire chat tree on every iteration of the agent loop.
    func advanceShadowPlan(forToolCall toolName: String) {
        guard var plan = shadowPlan else { return }
        guard !plan.phases.isEmpty else { return }

        let normalizedTool = toolName.lowercased()
        let startIndex = plan.currentPhaseIndex ?? 0
        let bound = plan.phases.count
        var changed = false

        // Search from the current pointer forward for a matching phase.
        var matchIndex: Int?
        for i in startIndex..<bound where plan.phases[i].status != .done {
            let listed = plan.phases[i].tools.map { $0.lowercased() }
            if listed.contains(normalizedTool) || listed.contains(where: { normalizedTool.hasPrefix($0) }) {
                matchIndex = i
                break
            }
        }

        if let target = matchIndex {
            // Mark every phase BEFORE the target as done if they were active or
            // pending. Keep "skipped" untouched — that's a user-visible signal
            // they actually skipped intentionally.
            for j in 0..<target {
                if plan.phases[j].status == .active || plan.phases[j].status == .pending {
                    plan.phases[j].status = .done
                    changed = true
                }
            }
            if plan.phases[target].status != .active {
                plan.phases[target].status = .active
                changed = true
            }
            if appendObservedTool(toolName, on: &plan.phases[target]) {
                changed = true
            }
            if plan.currentPhaseIndex != target {
                plan.currentPhaseIndex = target
                changed = true
            }
        } else if let idx = plan.currentPhaseIndex, plan.phases.indices.contains(idx) {
            // No phase claimed this tool. Still record the observed tool on
            // the currently active phase so the expanded list is accurate.
            if appendObservedTool(toolName, on: &plan.phases[idx]) {
                changed = true
            }
        }

        if changed {
            shadowPlan = plan
        }
    }

    /// Append `toolName` to `phase.observedTools`, but only if it isn't
    /// already the most recent entry (dedupes back-to-back identical fires)
    /// AND only up to `shadowPlanObservedToolsCap` total entries (drops the
    /// oldest to make room). Returns true iff the array was mutated.
    private func appendObservedTool(_ toolName: String, on phase: inout ShadowPlanPhase) -> Bool {
        if phase.observedTools.last == toolName { return false }
        phase.observedTools.append(toolName)
        let cap = Self.shadowPlanObservedToolsCap
        if phase.observedTools.count > cap {
            phase.observedTools.removeFirst(phase.observedTools.count - cap)
        }
        return true
    }

    /// Mark every remaining phase as done. Called when the agent's tool loop
    /// finishes so the arrow lands on the final phase + every phase shows a
    /// "completed" check rather than dangling on `.pending`.
    func finalizeShadowPlan() {
        guard var plan = shadowPlan else { return }
        for i in plan.phases.indices where plan.phases[i].status != .skipped {
            plan.phases[i].status = .done
        }
        plan.currentPhaseIndex = plan.phases.indices.last
        shadowPlan = plan
    }

    // MARK: - Clipboard
    //
    // In-memory ring of the last N agent-driven clipboard writes. This is
    // NOT a system-clipboard scraper — it only tracks what the agent itself
    // writes through `copyToClipboard(_:from:)`. Surfaced via
    // `vm_clipboard_history_read` (Tier 3) so the agent can recall past
    // clips without re-running the producer tool.
    private var clipboardHistoryRing: [(text: String, source: String, at: Date)] = []
    static let clipboardHistoryCap = 20

    func copyToClipboard(_ text: String, from source: String = "user") {
        session.clipboard.copy(text, from: source)
        clipboardHistoryRing.append((text: text, source: source, at: Date()))
        if clipboardHistoryRing.count > Self.clipboardHistoryCap {
            clipboardHistoryRing.removeFirst(clipboardHistoryRing.count - Self.clipboardHistoryCap)
        }
    }

    /// Read the in-process clipboard-history ring, newest first. Returns an
    /// array of tuples for callers that want structured access.
    func clipboardHistory() -> [(text: String, source: String, at: Date)] {
        clipboardHistoryRing.reversed()
    }

    var clipboardText: String { session.clipboard.text }

    // MARK: - Notifications

    func postNotification(appID: String, title: String, body: String) {
        session.notifications.insert(
            VMNotification(appID: appID, title: title, body: body), at: 0)
        if session.notifications.count > 50 { session.notifications = Array(session.notifications.prefix(50)) }
    }

    func markNotificationRead(id: UUID) {
        if let idx = session.notifications.firstIndex(where: { $0.id == id }) {
            session.notifications[idx].isRead = true
        }
    }

    var unreadNotificationCount: Int { session.notifications.filter { !$0.isRead }.count }

    // MARK: - Activity Log

    func logActivity(_ kind: VMActivityKind, appID: String? = nil, title: String, detail: String = "") {
        session.activityLog.append(VMActivityEntry(kind: kind, appID: appID, title: title, detail: detail))
        if session.activityLog.count > 500 { session.activityLog = Array(session.activityLog.suffix(500)) }
        session.updatedAt = Date()
    }

    var recentActivity: [VMActivityEntry] { Array(session.activityLog.suffix(50)) }

    // MARK: - File Tree

    func refreshFileTree() {
        Task {
            if let bridge = linuxBridge, bridge.isReady {
                await bridge.refreshFileTree()
                fileTree = bridge.fileTree
            } else {
                // Fallback to legacy VMFileSystem
                fileTree = try? await fileSystem.fileTree()
            }
        }
    }

    // MARK: - Dock Apps

    var dockApps: [VMAppDescriptor] {
        installedApps.filter(\.isInstalled).sorted { $0.name < $1.name }
    }

    // MARK: - Context for Agent

    /// Cached context string and its generation time. The context is rebuilt
    /// at most once every 2 seconds to avoid redundant string work when
    /// `contextForAgent()` is called on every model iteration.
    private var cachedContext: String?
    private var cachedContextTime: Date?

    /// Text snapshot of the VM state for the agent's system prompt.
    func contextForAgent() -> String {
        // Serve cached version if it's fresh (< 2 seconds old).
        if let cached = cachedContext, let time = cachedContextTime,
           Date().timeIntervalSince(time) < 2.0 {
            return cached
        }
        let result = buildContextForAgent()
        cachedContext = result
        cachedContextTime = Date()
        return result
    }

    private func buildContextForAgent() -> String {
        var parts: [String] = ["=== VIRTUAL COMPUTER STATE ==="]

        let openApps = session.openWindows.map { "\($0.title) [\($0.appID)]" }.joined(separator: ", ")
        parts.append("Open windows: \(openApps.isEmpty ? "none" : openApps)")

        if let active = activeWindow {
            parts.append("Active window: \(active.title) [\(active.appID)]")
        }

        if !session.clipboard.text.isEmpty {
            parts.append("Clipboard: \(String(session.clipboard.text.prefix(200)))")
        }

        if let tree: LinuxFileNode = fileTree ?? linuxBridge?.fileTree,
           let children = tree.children, !children.isEmpty {
            parts.append("\nFiles (\(tree.path)):")
            parts.append(formatTree(children, indent: 0, maxDepth: 3))
        }

        let tools = installedApps.filter(\.isInstalled).map(\.name).joined(separator: ", ")
        parts.append("\nInstalled apps: \(tools)")
        parts.append("Environment: Alpine Linux (all file operations use the Linux filesystem)")
        parts.append("Shell: available via terminal_run or linux_exec (any command)")
        parts.append("Home: /root (use absolute Linux paths)")
        parts.append("=== END STATE ===")
        return parts.joined(separator: "\n")
    }

    // MARK: - Persistence

    func saveSession() {
        Task { try? await sessionStore.save(session) }
    }

    func loadSession(id: UUID) async {
        if let loaded = await sessionStore.load(id: id) {
            session = loaded
        }
    }

    private func startAutoSave() {
        // Ensure the timer is created and invalidated on the main thread
        // to prevent run-loop mismatches that could cause the timer to fire
        // on a different thread or fail to invalidate properly.
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.saveSession() }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoSaveTimer = timer
    }

    private func deactivateAllWindows() {
        for i in session.openWindows.indices { session.openWindows[i].isActive = false }
    }

    private func formatTree(_ nodes: [LinuxFileNode], indent: Int, maxDepth: Int) -> String {
        guard indent < maxDepth else { return "" }
        return nodes.prefix(30).map { n in
            let pre = String(repeating: "  ", count: indent)
            let icon = n.isDirectory ? "dir" : "file"
            var line = "\(pre)[\(icon)] \(n.name)"
            if let children = n.children, indent < maxDepth - 1 {
                line += "\n" + formatTree(children, indent: indent + 1, maxDepth: maxDepth)
            }
            return line
        }.joined(separator: "\n")
    }
}

// MARK: - Shadow Plan (phase-by-phase preview)

/// Lifecycle status of a single shadow plan phase. Drives the icon / arrow
/// shown next to each phase in the chat card and desktop overlay.
enum ShadowPlanPhaseStatus: String, Codable, Equatable {
    case pending
    case active
    case done
    case skipped
}

/// One phase in a shadow plan — e.g. "Grab API key from www.example.com",
/// "Build the backend", "Build the front end". The phase itself is the
/// human-readable line; `tools` is the list of tool names the agent expects to
/// call inside this phase, surfaced when the user expands the row.
struct ShadowPlanPhase: Identifiable, Equatable {
    let id: UUID
    var title: String
    var detail: String
    var tools: [String]
    /// Tool names that actually fired inside this phase as the loop ran. Lets
    /// the expanded view show "planned vs. observed" so the user can see when
    /// the agent deviated from the plan.
    var observedTools: [String]
    var status: ShadowPlanPhaseStatus

    init(id: UUID = UUID(),
         title: String,
         detail: String = "",
         tools: [String] = [],
         observedTools: [String] = [],
         status: ShadowPlanPhaseStatus = .pending) {
        self.id = id
        self.title = title
        self.detail = detail
        self.tools = tools
        self.observedTools = observedTools
        self.status = status
    }
}

/// Phase-by-phase preview generated at the start of a shadow turn. Shown in
/// the chat above the model's response and pinned as a desktop overlay so the
/// user can see what the agent intends to do before any tool fires.
struct ShadowPlan: Identifiable, Equatable {
    let id: UUID
    /// One-line summary of what the user asked for. Used as the card title.
    var goal: String
    var phases: [ShadowPlanPhase]
    /// Index of the phase the arrow points at. `nil` before the first tool
    /// fires; advances as `advanceShadowPlan(forToolCall:)` matches phases.
    var currentPhaseIndex: Int?
    let createdAt: Date
    let conversationID: UUID?

    init(id: UUID = UUID(),
         goal: String,
         phases: [ShadowPlanPhase],
         currentPhaseIndex: Int? = nil,
         createdAt: Date = Date(),
         conversationID: UUID? = nil) {
        self.id = id
        self.goal = goal
        self.phases = phases
        self.currentPhaseIndex = currentPhaseIndex
        self.createdAt = createdAt
        self.conversationID = conversationID
    }
}


// MARK: - Session Store

actor VMSessionStore {
    static let shared = VMSessionStore()
    private let dir: URL
    init(base: URL = BiscuitsStorage.directory(named: "v2/VMSessions")) {
        self.dir = base; try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    func save(_ s: VMSession) throws {
        // TOCTOU guard (matches fixes #91/#103/#104/#110/#111/#112/#113/#114):
        // VMSession persists the clipboard (any copy/paste including passwords),
        // the activity log (every tool call with arguments — often includes
        // file paths, URLs, credentials pasted into `type_text`), and the
        // notifications stream. Without a umask wrap the atomic-write temp file
        // is 0644 during the rename window; narrow the birth mode to 0600.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        let data = try BiscuitsStorage.makeEncoder().encode(s)
        let url = dir.appendingPathComponent("\(s.id.uuidString).json")
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    func load(id: UUID) -> VMSession? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("\(id.uuidString).json")) else { return nil }
        return try? BiscuitsStorage.makeDecoder().decode(VMSession.self, from: d)
    }
}
