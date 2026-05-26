import Foundation
import IOKit
import IOKit.pwr_mgt

// IOKit message constants are defined in <IOKit/IOMessage.h>, which the Swift
// IOKit module overlay does NOT re-export. They're stable values in the IOKit
// ABI, so re-declare them here verbatim from IOMessage.h. This was previously a
// hard build break the moment any of the daemon code referenced them.
private let kIOMessageCanSystemSleep: Int = 0xE0000270
private let kIOMessageSystemWillSleep: Int = 0xE0000280
private let kIOMessageSystemHasPoweredOn: Int = 0xE0000300

// MARK: - Sleep/Wake Monitor
//
// Subscribes to macOS power-management events so the daemon can:
// - Pause every running task when the system goes to sleep
// - Resume them on wake without losing state
// - Optionally hold a "system sleep" assertion while a task is running so
//   the user's machine doesn't drop into deep sleep mid-turn
//
// Built on `IORegisterForSystemPower` from IOKit. The callback fires from a
// CFRunLoop on a background thread, so we hop back to MainActor before
// touching `DaemonTaskHost` state.

final class SleepWakeMonitor {
    /// Closures invoked on the MainActor when sleep/wake transitions happen.
    var onWillSleep: (() -> Void)?
    var onDidWake: (() -> Void)?

    private var rootPort: io_connect_t = 0
    private var notifyPortRef: IONotificationPortRef?
    private var notifierObject: io_object_t = 0
    /// Retained reference passed as the IOKit `refCon`. Released when the
    /// monitor is torn down.
    private var refConBox: SleepWakeRefBox?

    /// Optional power assertion preventing system sleep. We acquire it when
    /// at least one task is running and release it otherwise.
    private var sleepAssertionID: IOPMAssertionID = 0
    private var holdingSleepAssertion = false

    init() {}

    deinit { stop() }

    /// Start observing. Throws nothing — IOKit returning a zero port is the
    /// only failure mode and we just log it.
    func start() {
        // Tear down any prior registration so start() is idempotent.
        // Without this, a second call leaks the first IOKit registration
        // and dangles the old refConBox raw pointer (use-after-free).
        if refConBox != nil { stop() }

        let box = SleepWakeRefBox(monitor: self)
        self.refConBox = box

        // Bridge the box to a raw pointer for the C callback.
        let opaque = Unmanaged.passUnretained(box).toOpaque()

        let port = IORegisterForSystemPower(
            opaque,
            &notifyPortRef,
            { (refCon, _, messageType, messageArgument) in
                guard let refCon else { return }
                let box = Unmanaged<SleepWakeRefBox>.fromOpaque(refCon).takeUnretainedValue()
                box.monitor?.handleMessage(type: messageType, argument: messageArgument)
            },
            &notifierObject
        )

        guard port != 0 else {
            BiscuitsLog.assistant.error("SleepWakeMonitor: IORegisterForSystemPower returned 0")
            return
        }
        self.rootPort = port

        if let notifyPort = notifyPortRef {
            CFRunLoopAddSource(
                CFRunLoopGetCurrent(),
                IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue(),
                .defaultMode
            )
        }

        BiscuitsLog.assistant.info("SleepWakeMonitor: registered for system power notifications")
    }

    func stop() {
        // BUG FIX: Cleanup order matters here. Apple's reference pattern is
        // 1) IODeregisterForSystemPower → no more callbacks can fire,
        // 2) IOServiceClose(rootPort)  → release service connection,
        // 3) CFRunLoopRemoveSource     → unhook the source we added,
        // 4) IONotificationPortDestroy → destroy the notify port last.
        // Previously the port was destroyed BEFORE deregister, which on
        // shutdown can land a pending callback against a freed port and
        // crash with SIGBUS.
        if notifierObject != 0 {
            IODeregisterForSystemPower(&notifierObject)
            notifierObject = 0
        }
        if rootPort != 0 {
            IOServiceClose(rootPort)
            rootPort = 0
        }
        if let notifyPort = notifyPortRef {
            CFRunLoopRemoveSource(
                CFRunLoopGetCurrent(),
                IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue(),
                .defaultMode
            )
            IONotificationPortDestroy(notifyPort)
            notifyPortRef = nil
        }
        releaseSleepAssertion()
        refConBox = nil
    }

    // MARK: - Power assertion (keep machine awake while tasks run)

    /// Acquire a power assertion that prevents the system from sleeping.
    /// Idempotent — calling twice while already holding does nothing.
    func acquireSleepAssertion(reason: String = "Biscuits is running an autonomous task") {
        guard !holdingSleepAssertion else { return }
        let cfReason = reason as CFString
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypeNoIdleSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            cfReason,
            &sleepAssertionID
        )
        if result == kIOReturnSuccess {
            holdingSleepAssertion = true
        } else {
            BiscuitsLog.assistant.error("SleepWakeMonitor: failed to create power assertion: \(result)")
        }
    }

    /// Release the assertion. Safe to call when nothing is held.
    func releaseSleepAssertion() {
        guard holdingSleepAssertion else { return }
        IOPMAssertionRelease(sleepAssertionID)
        sleepAssertionID = 0
        holdingSleepAssertion = false
    }

    // MARK: - IOKit callback dispatch

    /// Called from the IOKit-owned thread. Hops to the main runloop before
    /// invoking the user-supplied closures.
    fileprivate func handleMessage(type: natural_t, argument: UnsafeMutableRawPointer?) {
        switch type {
        case UInt32(kIOMessageCanSystemSleep):
            // We could veto sleep here by NOT calling AllowPowerChange.
            // Instead we always allow — the user expects to be able to
            // close their lid. Tasks resume on wake.
            IOAllowPowerChange(rootPort, Int(bitPattern: argument))

        case UInt32(kIOMessageSystemWillSleep):
            // Hard sleep is imminent. Notify, then ack.
            DispatchQueue.main.async { [weak self] in
                self?.onWillSleep?()
            }
            IOAllowPowerChange(rootPort, Int(bitPattern: argument))

        case UInt32(kIOMessageSystemHasPoweredOn):
            DispatchQueue.main.async { [weak self] in
                self?.onDidWake?()
            }

        default:
            break
        }
    }
}

/// Heap box used as the IOKit refCon. Holds a weak ref to the monitor so
/// we don't create a retain cycle through the C callback.
private final class SleepWakeRefBox {
    weak var monitor: SleepWakeMonitor?
    init(monitor: SleepWakeMonitor) { self.monitor = monitor }
}
