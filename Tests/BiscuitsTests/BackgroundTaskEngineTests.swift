import XCTest
@testable import Biscuits

/// Tests for `BackgroundTaskEngine` mode computation and `ExecutionMode`'s
/// pure pacing properties.
///
/// We do NOT observe NSWorkspace/NSApplication/IOKit state in tests —
/// `BackgroundTaskEngine(observeSystemState: false)` disables the system-
/// state observers so we can drive the engine deterministically.
@MainActor
final class BackgroundTaskEngineTests: XCTestCase {

    private func makeEngine() -> BackgroundTaskEngine {
        BackgroundTaskEngine(
            keepAlive: ProcessKeepAlive(),
            observeSystemState: false
        )
    }

    // MARK: - ExecutionMode pacing

    func testInterCallDelayMatchesMode() {
        XCTAssertEqual(BackgroundTaskEngine.ExecutionMode.foreground.interCallDelay, 0)
        XCTAssertEqual(BackgroundTaskEngine.ExecutionMode.background.interCallDelay, 0.5)
        XCTAssertEqual(BackgroundTaskEngine.ExecutionMode.lowPower.interCallDelay, 2.0)
        XCTAssertEqual(BackgroundTaskEngine.ExecutionMode.scheduled.interCallDelay, 1.0)
    }

    func testUIUpdateIntervalMatchesMode() {
        XCTAssertEqual(BackgroundTaskEngine.ExecutionMode.foreground.uiUpdateInterval, 0)
        XCTAssertEqual(BackgroundTaskEngine.ExecutionMode.background.uiUpdateInterval, 10.0)
        XCTAssertEqual(BackgroundTaskEngine.ExecutionMode.lowPower.uiUpdateInterval, 15.0)
        XCTAssertEqual(BackgroundTaskEngine.ExecutionMode.scheduled.uiUpdateInterval, 30.0)
    }

    func testEveryModeHasDisplayLabelAndIcon() {
        for mode in BackgroundTaskEngine.ExecutionMode.allCases {
            XCTAssertFalse(mode.displayLabel.isEmpty, "\(mode) needs a displayLabel")
            XCTAssertFalse(mode.iconName.isEmpty, "\(mode) needs an SF Symbol")
        }
    }

    func testExecutionModeIsCodable() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for mode in BackgroundTaskEngine.ExecutionMode.allCases {
            let data = try encoder.encode(mode)
            let decoded = try decoder.decode(
                BackgroundTaskEngine.ExecutionMode.self, from: data
            )
            XCTAssertEqual(decoded, mode)
        }
    }

    // MARK: - Initial state

    func testEngineStartsInForegroundMode() {
        let engine = makeEngine()
        XCTAssertEqual(engine.currentMode, .foreground)
        XCTAssertFalse(engine.isTaskRunning)
    }

    // MARK: - Mode override

    func testSetModeOverrideForcesMode() {
        let engine = makeEngine()
        engine.setModeOverride(.scheduled)
        XCTAssertEqual(engine.currentMode, .scheduled)
        // Clear override → falls back to "no task running" → foreground.
        engine.setModeOverride(nil)
        XCTAssertEqual(engine.currentMode, .foreground)
    }

    func testOverrideWinsOverComputedMode() {
        let engine = makeEngine()
        // Override → scheduled. Even after taskDidStart, the override holds.
        engine.setModeOverride(.background)
        engine.taskDidStart(reason: "test")
        XCTAssertEqual(engine.currentMode, .background,
                       "explicit override beats computed mode")
        engine.taskDidEnd()
    }

    // MARK: - Task lifecycle drives mode

    func testTaskDidStartSwitchesToForegroundWhenAcPowerAndActive() {
        let engine = makeEngine()
        // Default state: isOnACPower=true, isAppActive=true, no override.
        engine.taskDidStart(reason: "test")
        XCTAssertTrue(engine.isTaskRunning)
        XCTAssertEqual(engine.currentMode, .foreground)
        engine.taskDidEnd()
        XCTAssertFalse(engine.isTaskRunning)
        XCTAssertEqual(engine.currentMode, .foreground,
                       "no-task state always resolves to foreground")
    }

    func testTaskDidEndClearsOverride() {
        let engine = makeEngine()
        engine.taskDidStart(reason: "test", isScheduled: true)
        XCTAssertEqual(engine.currentMode, .scheduled,
                       "scheduled task starts in scheduled override")
        engine.taskDidEnd()
        XCTAssertEqual(engine.currentMode, .foreground,
                       "taskDidEnd clears the scheduled override")
    }

    // MARK: - Advisory consumption

    func testConsumeShouldSaveAndPauseFalseWhenAcPower() {
        let engine = makeEngine()
        // Default isOnACPower=true.
        engine.lastAdvisory = .willSleep
        XCTAssertFalse(engine.consumeShouldSaveAndPause(),
                       "on AC, willSleep alone is not a save-and-pause signal")
        XCTAssertEqual(engine.lastAdvisory, .willSleep,
                       "advisory not consumed when condition fails")
    }

    func testConsumeShouldSaveAndPauseFalseWithoutWillSleep() {
        let engine = makeEngine()
        XCTAssertFalse(engine.consumeShouldSaveAndPause(),
                       "no willSleep advisory → not a save-and-pause signal")
    }

    // MARK: - SystemAdvisory equatability

    func testSystemAdvisoryEquality() {
        XCTAssertEqual(
            BackgroundTaskEngine.SystemAdvisory.willSleep,
            BackgroundTaskEngine.SystemAdvisory.willSleep
        )
        XCTAssertEqual(
            BackgroundTaskEngine.SystemAdvisory.batteryLow(percentRemaining: 15),
            BackgroundTaskEngine.SystemAdvisory.batteryLow(percentRemaining: 15)
        )
        XCTAssertNotEqual(
            BackgroundTaskEngine.SystemAdvisory.batteryLow(percentRemaining: 15),
            BackgroundTaskEngine.SystemAdvisory.batteryLow(percentRemaining: 20)
        )
        XCTAssertNotEqual(
            BackgroundTaskEngine.SystemAdvisory.willSleep,
            BackgroundTaskEngine.SystemAdvisory.didWake
        )
    }

    // MARK: - Status description

    func testStatusDescriptionStartsWithModeLabel() {
        let engine = makeEngine()
        let desc = engine.statusDescription
        XCTAssertTrue(desc.hasPrefix("Active"),
                      "default mode is foreground (Active): \(desc)")
    }
}
