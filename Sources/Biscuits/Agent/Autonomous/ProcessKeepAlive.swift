import Foundation
import IOKit
import IOKit.pwr_mgt

// MARK: - Process Keep-Alive
//
// Prevents macOS from sleeping during long-running autonomous tasks by
// holding power assertions via IOKit. Two complementary mechanisms:
//
//   1. IOPMAssertionCreateWithName — the definitive power management API.
//      Prevents idle-system-sleep (always) and optionally idle-display-sleep
//      (user-configurable; defaults to allowing display sleep to save power).
//
//   2. NSProcessInfo.beginActivity — backup mechanism that marks the process
//      as performing user-initiated work. Belt-and-suspenders against edge
//      cases where IOKit assertions are ignored (rare, but documented for
//      certain macOS power profiles like Low Power Mode).
//
// Lifecycle: `activate()` when an autonomous task or scheduled task starts;
// `deactivate()` when it completes, fails, or is cancelled. The class is
// designed for balanced activate/deactivate pairs — activating while already
// active is a no-op, as is deactivating while already inactive. This lets
// callers defensively `deactivate()` in defer blocks without worrying about
// double-release.
//
// Thread safety: this class is designed to be called from `@MainActor`
// callers (AutonomousTaskRunner, TaskScheduler). The IOKit calls themselves
// are thread-safe, but we don't add internal locking — the main-actor
// serialization of the callers is sufficient.

@MainActor
final class ProcessKeepAlive: Sendable {

    nonisolated init() {}

    // MARK: - State

    /// The IOKit assertion ID, valid only while an assertion is held. Set to
    /// `kIOPMNullAssertionID` when no assertion is active.
    private var systemSleepAssertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)

    /// Separate display-sleep assertion. Only held when `preventDisplaySleep`
    /// is true. Kept separate so the caller can toggle display sleep
    /// independently without releasing the system-sleep assertion.
    private var displaySleepAssertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)

    /// The NSProcessInfo activity token. Nil when no activity is in progress.
    private var activityToken: NSObjectProtocol?

    /// Whether the keep-alive is currently active. Published-friendly for UI
    /// observation via the BackgroundTaskEngine.
    private(set) var isActive: Bool = false

    /// Whether display sleep is currently being prevented (in addition to
    /// system sleep).
    private(set) var isPreventingDisplaySleep: Bool = false

    /// The human-readable reason string passed to IOKit. Visible in
    /// `pmset -g assertions` output for debugging.
    private(set) var activeReason: String?

    // MARK: - Activation

    /// Prevent system sleep. Optionally also prevents display sleep.
    ///
    /// - Parameters:
    ///   - reason: Human-readable reason string (e.g., "Autonomous task: build website").
    ///     Visible in `pmset -g assertions`.
    ///   - preventDisplaySleep: If true, also prevents the display from sleeping.
    ///     Defaults to false (screen off is fine, CPU keeps running).
    func activate(reason: String, preventDisplaySleep: Bool = false) {
        guard !isActive else {
            // Already active — update display-sleep preference if it changed.
            if preventDisplaySleep && !isPreventingDisplaySleep {
                acquireDisplaySleepAssertion(reason: reason)
            } else if !preventDisplaySleep && isPreventingDisplaySleep {
                releaseDisplaySleepAssertion()
            }
            return
        }

        // 1. IOKit system sleep assertion
        let systemResult = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &systemSleepAssertionID
        )

        if systemResult != kIOReturnSuccess {
            // Reset to null — IOKit leaves the out-parameter in an undefined
            // state on failure, which would poison subsequent guard checks
            // and cause IOPMAssertionRelease to be called on a garbage ID.
            systemSleepAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
            BiscuitsLog.autonomous.error(
                "ProcessKeepAlive: failed to create system sleep assertion (IOReturn: \(systemResult))"
            )
        }

        // 2. Optional display sleep assertion
        if preventDisplaySleep {
            acquireDisplaySleepAssertion(reason: reason)
        }

        // 3. NSProcessInfo activity (backup mechanism)
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
            reason: reason
        )

        isActive = true
        activeReason = reason
        BiscuitsLog.autonomous.info("ProcessKeepAlive: activated — \(reason)")
    }

    /// Release all power assertions. Safe to call when already inactive.
    func deactivate() {
        guard isActive else { return }

        // Release system sleep assertion
        if systemSleepAssertionID != IOPMAssertionID(kIOPMNullAssertionID) {
            IOPMAssertionRelease(systemSleepAssertionID)
            systemSleepAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
        }

        // Release display sleep assertion
        releaseDisplaySleepAssertion()

        // End NSProcessInfo activity
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }

        isActive = false
        activeReason = nil
        BiscuitsLog.autonomous.info("ProcessKeepAlive: deactivated")
    }

    // MARK: - Display Sleep Helpers

    private func acquireDisplaySleepAssertion(reason: String) {
        guard displaySleepAssertionID == IOPMAssertionID(kIOPMNullAssertionID) else { return }

        let displayResult = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &displaySleepAssertionID
        )

        if displayResult != kIOReturnSuccess {
            // Reset to null — IOKit leaves the out-parameter undefined on
            // failure. Without this, releaseDisplaySleepAssertion and deinit
            // would call IOPMAssertionRelease on a garbage ID.
            displaySleepAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
            BiscuitsLog.autonomous.error(
                "ProcessKeepAlive: failed to create display sleep assertion (IOReturn: \(displayResult))"
            )
        } else {
            isPreventingDisplaySleep = true
        }
    }

    private func releaseDisplaySleepAssertion() {
        guard displaySleepAssertionID != IOPMAssertionID(kIOPMNullAssertionID) else { return }
        IOPMAssertionRelease(displaySleepAssertionID)
        displaySleepAssertionID = IOPMAssertionID(kIOPMNullAssertionID)
        isPreventingDisplaySleep = false
    }

    // MARK: - Diagnostics

    /// Whether we currently hold at least one power assertion.
    var isHoldingAssertion: Bool {
        systemSleepAssertionID != IOPMAssertionID(kIOPMNullAssertionID)
    }

    deinit {
        // Safety net: release assertions if the object is deallocated while active.
        if systemSleepAssertionID != IOPMAssertionID(kIOPMNullAssertionID) {
            IOPMAssertionRelease(systemSleepAssertionID)
        }
        if displaySleepAssertionID != IOPMAssertionID(kIOPMNullAssertionID) {
            IOPMAssertionRelease(displaySleepAssertionID)
        }
        // activityToken is released automatically when the process ends, but
        // explicit cleanup is good practice.
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
        }
    }
}
