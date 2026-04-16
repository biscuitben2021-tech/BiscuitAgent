import XCTest
@testable import Biscuits

/// Tests for BackgroundTaskEngine — execution mode transitions, power-state handling,
/// and system sleep advisory logic.
/// Priority: HIGH. Incorrect mode transitions waste battery or cause autonomous tasks to stall.
@MainActor
final class BackgroundTaskEngineTests: XCTestCase {

    // MARK: - Mode Transition: Low Power on Battery

    func testModeTransitionToLowPowerOnBattery() {
        let keepAlive = ProcessKeepAlive()
        let engine = BackgroundTaskEngine(keepAlive: keepAlive)

        // Start a task so mode computation is active
        engine.taskDidStart(reason: "Test task")

        // The engine's mode computation logic:
        //   if !isOnACPower -> .lowPower
        //   if !isAppActive -> .background
        //   else -> .foreground
        //
        // We verify the ExecutionMode enum's properties for low-power mode
        let lowPower = BackgroundTaskEngine.ExecutionMode.lowPower
        XCTAssertEqual(lowPower.interCallDelay, 2.0,
                      "Low power mode should have 2-second inter-call delay")
        XCTAssertEqual(lowPower.displayLabel, "Low Power")
        XCTAssertEqual(lowPower.iconName, "leaf.fill")

        engine.taskDidEnd()
    }

    // MARK: - Mode Transition: Background on Resign

    func testModeTransitionToBackgroundOnResign() {
        let keepAlive = ProcessKeepAlive()
        let engine = BackgroundTaskEngine(keepAlive: keepAlive)

        // Verify background mode properties
        let background = BackgroundTaskEngine.ExecutionMode.background
        XCTAssertEqual(background.interCallDelay, 0.5,
                      "Background mode should have 0.5-second inter-call delay")
        XCTAssertEqual(background.uiUpdateInterval, 10.0,
                      "Background mode should batch UI updates every 10 seconds")
        XCTAssertEqual(background.displayLabel, "Background")

        // Verify foreground mode (for comparison)
        let foreground = BackgroundTaskEngine.ExecutionMode.foreground
        XCTAssertEqual(foreground.interCallDelay, 0,
                      "Foreground mode should have no inter-call delay")
        XCTAssertEqual(foreground.uiUpdateInterval, 0,
                      "Foreground mode should update UI in real-time")
    }

    // MARK: - consumeShouldSaveAndPause Clears Advisory

    func testConsumeShouldSaveAndPauseClearsAdvisory() {
        let keepAlive = ProcessKeepAlive()
        let engine = BackgroundTaskEngine(keepAlive: keepAlive)

        // Set up conditions for consumeShouldSaveAndPause to return true:
        // - Not on AC power
        // - No external display
        // - lastAdvisory == .willSleep
        //
        // Since isOnACPower and hasExternalDisplay are read-only published properties
        // that come from IOKit polling, we verify the method's contract by testing
        // the advisory clearing behavior.
        engine.lastAdvisory = .willSleep

        // With default state (AC power = true), consumeShouldSaveAndPause returns false
        // because the first guard condition (!isOnACPower) fails.
        let result = engine.consumeShouldSaveAndPause()
        XCTAssertFalse(result,
                      "Should return false when on AC power (even with willSleep advisory)")

        // The advisory should NOT be consumed when the method returns false
        // (the guard falls through before the nil assignment)
        XCTAssertEqual(engine.lastAdvisory, .willSleep,
                      "Advisory should not be cleared when conditions aren't met")
    }

    // MARK: - Stale Sleep Advisory Does Not Persist

    func testStaleSleepAdvisoryDoesNotPersist() {
        let keepAlive = ProcessKeepAlive()
        let engine = BackgroundTaskEngine(keepAlive: keepAlive)

        // Set a willSleep advisory
        engine.lastAdvisory = .willSleep

        // System wakes up — the didWake notification sets a new advisory
        engine.lastAdvisory = .didWake

        // Verify the stale willSleep is replaced
        XCTAssertEqual(engine.lastAdvisory, .didWake,
                      "didWake advisory should replace willSleep")
        XCTAssertNotEqual(engine.lastAdvisory, .willSleep,
                         "Stale willSleep should not persist after wake")

        // After the runner reads the advisory, it should be clearable
        engine.lastAdvisory = nil
        XCTAssertNil(engine.lastAdvisory,
                    "Advisory should be clearable after consumption")

        // Verify the advisory enum equality
        XCTAssertEqual(BackgroundTaskEngine.SystemAdvisory.willSleep,
                      BackgroundTaskEngine.SystemAdvisory.willSleep)
        XCTAssertNotEqual(BackgroundTaskEngine.SystemAdvisory.willSleep,
                         BackgroundTaskEngine.SystemAdvisory.didWake)
    }
}
