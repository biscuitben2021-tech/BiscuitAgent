import Foundation
import Combine
import AppKit
import IOKit.ps

// MARK: - Background Task Engine
//
// Manages execution modes that optimize resource usage based on system state:
// foreground vs. background vs. low-power vs. scheduled. The engine observes
// NSWorkspace/NSApplication notifications and IOKit power source changes to
// automatically transition between modes. Each mode adjusts how aggressively
// the autonomous runner polls, batches UI updates, and yields CPU time.
//
// Design:
// - `currentMode` is the published source of truth. `AutonomousTaskRunner`
//   reads it before each tool-loop iteration to decide inter-call delay and
//   UI update frequency.
// - Mode transitions are purely reactive — the engine never initiates work;
//   it only tells callers how to pace themselves.
// - The engine owns one `ProcessKeepAlive` instance shared with the runner
//   and scheduler, so there's exactly one set of power assertions system-wide.
// - Clamshell detection: when the lid is closed but the Mac is on power +
//   external display, we stay in `.background`. Lid closed on battery with no
//   display triggers a save-and-pause advisory (macOS will sleep regardless of
//   assertions in this config).

@MainActor
final class BackgroundTaskEngine: ObservableObject {

    // MARK: - Types

    enum ExecutionMode: String, Codable, CaseIterable {
        /// Normal operation. Full-speed tool loop, real-time UI updates.
        case foreground
        /// App not frontmost or display asleep. Reduced UI update frequency
        /// (batch every 10 seconds). Full CPU speed.
        case background
        /// On battery power. Adds inter-call delay (2s between tool iterations),
        /// batches file writes, reduces logging.
        case lowPower
        /// Running a scheduled task. Most aggressive resource saving: only wakes
        /// to execute, minimal UI updates.
        case scheduled

        /// Recommended delay (in seconds) between tool-loop iterations.
        var interCallDelay: TimeInterval {
            switch self {
            case .foreground: return 0
            case .background: return 0.5
            case .lowPower: return 2.0
            case .scheduled: return 1.0
            }
        }

        /// How frequently (in seconds) to flush batched UI updates to
        /// Published properties. Foreground updates in real-time (0 = every call);
        /// other modes batch to reduce rendering work when nobody is watching.
        var uiUpdateInterval: TimeInterval {
            switch self {
            case .foreground: return 0
            case .background: return 10.0
            case .lowPower: return 15.0
            case .scheduled: return 30.0
            }
        }

        /// Human-readable label for the mode indicator in the status bar.
        var displayLabel: String {
            switch self {
            case .foreground: return "Active"
            case .background: return "Background"
            case .lowPower: return "Low Power"
            case .scheduled: return "Scheduled"
            }
        }

        /// SF Symbol name for the mode indicator.
        var iconName: String {
            switch self {
            case .foreground: return "bolt.fill"
            case .background: return "moon.fill"
            case .lowPower: return "leaf.fill"
            case .scheduled: return "calendar.badge.clock"
            }
        }
    }

    /// Advisory emitted when the engine detects the system is about to sleep
    /// and we cannot prevent it (lid closed on battery, no external display).
    /// The runner should save state and pause.
    enum SystemAdvisory: Equatable {
        case willSleep
        case didWake
        case batteryLow(percentRemaining: Int)
    }

    // MARK: - Published State

    /// The currently active execution mode. Observed by AutonomousTaskRunner.
    @Published private(set) var currentMode: ExecutionMode = .foreground

    /// Whether the app is currently the frontmost (key) application.
    @Published private(set) var isAppActive: Bool = true

    /// Whether the system is on AC power (true) or battery (false).
    @Published private(set) var isOnACPower: Bool = true

    /// Whether an external display is connected.
    @Published private(set) var hasExternalDisplay: Bool = false

    /// Most recent system advisory, if any. Cleared after the runner reads it.
    @Published var lastAdvisory: SystemAdvisory?

    // MARK: - Dependencies

    /// Shared keep-alive instance. The engine activates/deactivates it based
    /// on whether autonomous work is running and the current power state.
    let keepAlive: ProcessKeepAlive

    /// User preference: allow display sleep during autonomous tasks.
    /// When true, only system sleep is prevented. Defaults to true.
    var allowDisplaySleep: Bool = true

    /// User preference: keep alive during scheduled tasks.
    /// When false, scheduled tasks don't hold power assertions. Defaults to true.
    var keepAliveDuringScheduledTasks: Bool = true

    // MARK: - Private

    private var cancellables = Set<AnyCancellable>()
    /// Timer for periodic power-source polling (IOKit notifications are
    /// complex; a 30-second poll is simpler and sufficient for this use case).
    private var powerPollTimer: Timer?
    /// Whether an autonomous or scheduled task is currently running. Drives
    /// the keep-alive activation/deactivation.
    private(set) var isTaskRunning: Bool = false
    /// Override mode set by the caller. When non-nil, overrides the automatic
    /// mode computation. Used by TaskScheduler to force `.scheduled` mode.
    private var modeOverride: ExecutionMode?

    // MARK: - Init

    init(keepAlive: ProcessKeepAlive = ProcessKeepAlive(), observeSystemState: Bool = true) {
        self.keepAlive = keepAlive
        if observeSystemState {
            setupNotificationObservers()
            pollPowerSource()
            // Snapshot the initial app-active and external-display state so
            // we don't rely on notifications to prime these values. Without
            // this, `isAppActive` stays `true` and `hasExternalDisplay` stays
            // `false` until the first notification arrives.
            isAppActive = NSApplication.shared.isActive
            detectExternalDisplay()
            startPowerPollTimer()
        }
    }

    deinit {
        powerPollTimer?.invalidate()
    }

    // MARK: - Task Lifecycle

    /// Called when an autonomous task starts. Activates keep-alive and sets
    /// the initial execution mode.
    func taskDidStart(reason: String, isScheduled: Bool = false) {
        isTaskRunning = true

        if isScheduled {
            modeOverride = .scheduled
        }

        let preventDisplay = !allowDisplaySleep
        let shouldKeepAlive = isScheduled ? keepAliveDuringScheduledTasks : true

        if shouldKeepAlive {
            keepAlive.activate(reason: reason, preventDisplaySleep: preventDisplay)
        }

        recomputeMode()
        BiscuitsLog.autonomous.info("BackgroundTaskEngine: task started — mode=\(self.currentMode.rawValue)")
    }

    /// Called when an autonomous task completes, fails, or is cancelled.
    func taskDidEnd() {
        isTaskRunning = false
        modeOverride = nil
        keepAlive.deactivate()
        recomputeMode()
        BiscuitsLog.autonomous.info("BackgroundTaskEngine: task ended")
    }

    /// Force a specific mode override. Used by callers that need explicit
    /// control (e.g., scheduled tasks always run in `.scheduled` mode).
    func setModeOverride(_ mode: ExecutionMode?) {
        modeOverride = mode
        recomputeMode()
    }

    // MARK: - Mode Computation

    /// Recompute the execution mode from current system state. Called on every
    /// relevant notification and periodically by the power poll timer.
    private func recomputeMode() {
        let newMode: ExecutionMode

        if let override = modeOverride {
            newMode = override
        } else if !isTaskRunning {
            newMode = .foreground
        } else if !isOnACPower {
            newMode = .lowPower
        } else if !isAppActive {
            newMode = .background
        } else {
            newMode = .foreground
        }

        if newMode != currentMode {
            let oldMode = currentMode
            currentMode = newMode
            BiscuitsLog.autonomous.info(
                "BackgroundTaskEngine: mode transition \(oldMode.rawValue) -> \(newMode.rawValue)"
            )
        }
    }

    // MARK: - Notification Observers

    private func setupNotificationObservers() {
        let workspace = NSWorkspace.shared
        let appCenter = NotificationCenter.default

        // App activation state
        appCenter.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.isAppActive = true
                self?.recomputeMode()
            }
            .store(in: &cancellables)

        appCenter.publisher(for: NSApplication.didResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.isAppActive = false
                self?.recomputeMode()
            }
            .store(in: &cancellables)

        // System sleep/wake
        workspace.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                BiscuitsLog.autonomous.info("BackgroundTaskEngine: system will sleep")
                self?.lastAdvisory = .willSleep
            }
            .store(in: &cancellables)

        workspace.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                BiscuitsLog.autonomous.info("BackgroundTaskEngine: system did wake")
                self?.lastAdvisory = .didWake
                self?.pollPowerSource()
                self?.recomputeMode()
            }
            .store(in: &cancellables)

        // Screen parameter changes (external display connect/disconnect).
        appCenter.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.detectExternalDisplay()
                self?.recomputeMode()
            }
            .store(in: &cancellables)
    }

    // MARK: - Power Source Polling

    /// Poll the IOKit power source info. Called periodically and on wake.
    /// Uses IOPSCopyPowerSourcesInfo (IOKit.ps) to determine AC vs battery.
    private func pollPowerSource() {
        // Use ProcessInfo's low-power mode as a lightweight proxy.
        // For more precise info we'd use IOPSCopyPowerSourcesInfo, but that
        // requires bridging CFTypeRef which is cumbersome and the process-info
        // approach covers the primary use case.
        let wasOnAC = isOnACPower

        // Check if the device has a battery at all. Desktops are always on AC.
        if !hasBattery() {
            isOnACPower = true
        } else {
            // ProcessInfo.isLowPowerModeEnabled is the simplest indicator.
            // For precise AC/battery detection, we check the power source.
            isOnACPower = checkACPower()
        }

        if wasOnAC != isOnACPower {
            BiscuitsLog.autonomous.info(
                "BackgroundTaskEngine: power source changed — AC=\(self.isOnACPower)"
            )
            recomputeMode()

            // If we just switched to battery while a task is running, emit advisory
            if !isOnACPower && isTaskRunning {
                let batteryLevel = estimateBatteryLevel()
                if batteryLevel < 20 {
                    lastAdvisory = .batteryLow(percentRemaining: batteryLevel)
                }
            }
        }
    }

    private func startPowerPollTimer() {
        powerPollTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollPowerSource()
            }
        }
    }

    /// Check if the Mac has a battery (laptops) vs. desktop (always AC).
    private func hasBattery() -> Bool {
        // A simple heuristic: check if IOPSCopyPowerSourcesList returns any
        // battery sources. On desktops this returns an empty array.
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return false
        }
        guard let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [Any] else {
            return false
        }
        return !sources.isEmpty
    }

    /// Determine if currently on AC power by checking IOKit power sources.
    private func checkACPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return true // Assume AC if we can't determine
        }
        guard let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return true
        }

        for source in sources {
            guard let info = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let powerSource = info[kIOPSPowerSourceStateKey] as? String {
                return powerSource == kIOPSACPowerValue
            }
        }

        return true // Default to AC
    }

    /// Best-effort battery level estimate (0-100). Returns 100 when on AC or
    /// when the level cannot be determined.
    private func estimateBatteryLevel() -> Int {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return 100
        }
        guard let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return 100
        }

        for source in sources {
            guard let info = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let capacity = info[kIOPSCurrentCapacityKey] as? Int {
                return capacity
            }
        }

        return 100
    }

    /// Detect whether an external display is connected by checking whether
    /// any active screen maps to a non-built-in display. NSScreen.screens.count > 1
    /// is wrong in clamshell mode because the built-in panel drops out of the
    /// list, leaving count == 1 even with an external monitor attached.
    private func detectExternalDisplay() {
        let screens = NSScreen.screens
        hasExternalDisplay = screens.contains { screen in
            guard let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
                return false
            }
            return CGDisplayIsBuiltin(screenNumber) == 0
        }
    }

    // MARK: - Query Helpers

    /// Whether the system is in clamshell mode (lid closed) with an external
    /// display and AC power. In this configuration macOS stays awake and the
    /// agent should run in `.background` mode.
    var isClamshellWithExternalDisplay: Bool {
        hasExternalDisplay && isOnACPower && !isAppActive
    }

    /// Whether the system will imminently sleep and we cannot prevent it
    /// (lid closed on battery without external display). The runner should
    /// save state immediately. Consuming: clears the advisory after returning
    /// true so a cancelled sleep doesn't permanently trigger pauses.
    func consumeShouldSaveAndPause() -> Bool {
        guard !isOnACPower && !hasExternalDisplay && lastAdvisory == .willSleep else {
            return false
        }
        lastAdvisory = nil  // Consume the advisory
        return true
    }

    /// Formatted status string for the UI indicator.
    var statusDescription: String {
        var parts: [String] = [currentMode.displayLabel]
        if keepAlive.isActive {
            parts.append("Keep-alive on")
        }
        if !isOnACPower {
            let level = estimateBatteryLevel()
            parts.append("Battery \(level)%")
        }
        return parts.joined(separator: " | ")
    }
}
