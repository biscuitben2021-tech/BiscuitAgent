import Foundation

/// Runs deferred learning systems (SLL, training data miner, self-critique audit)
/// when the app has been idle for 30+ minutes AND the interval since the last run
/// exceeds `sllIdleIntervalDays` (default 7).
///
/// Existed because the per-turn fan-out of post-turn workloads (SLL, critique,
/// training miner, replay recording, lessons injection, complexity classifier)
/// was producing a white-screen regression on every send. Those systems still
/// run — just not while the user is actively typing.
@MainActor
final class IdleLearningScheduler {

    private weak var sllCoordinator: SelfLearningCoordinator?
    private weak var trainingMiner: TrainingDataMiner?
    private let settingsStore: BiscuitsSettingsStore

    private var idleTask: Task<Void, Never>?
    private static let lastRunKey = "IdleLearningScheduler.lastRunDate"
    private let idleDelay: TimeInterval = 1800 // 30 minutes

    init(sllCoordinator: SelfLearningCoordinator?,
         trainingMiner: TrainingDataMiner?,
         settingsStore: BiscuitsSettingsStore) {
        self.sllCoordinator = sllCoordinator
        self.trainingMiner = trainingMiner
        self.settingsStore = settingsStore
    }

    /// Call this whenever the user sends a message. Resets the idle timer.
    func activityDidOccur() {
        idleTask?.cancel()
        idleTask = nil
        scheduleIdleCheck()
    }

    /// Start watching for idle when the app launches.
    func start() {
        scheduleIdleCheck()
    }

    private func scheduleIdleCheck() {
        idleTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(self.idleDelay * 1_000_000_000))
            } catch {
                return // cancelled — user sent a message
            }
            guard !Task.isCancelled else { return }
            await self.runIfDue()
        }
    }

    private func runIfDue() async {
        let intervalDays = settingsStore.settings.sllIdleIntervalDays
        let intervalSeconds = TimeInterval(max(1, intervalDays) * 86400)
        let lastRun = UserDefaults.standard.double(forKey: Self.lastRunKey)
        let now = Date().timeIntervalSince1970
        guard now - lastRun >= intervalSeconds else { return }

        BiscuitsLog.learning.info("IdleLearningScheduler: running idle cycle (last run \(Int((now - lastRun) / 86400)) days ago)")
        UserDefaults.standard.set(now, forKey: Self.lastRunKey)

        // Run sequentially — one system at a time.
        if settingsStore.settings.selfLearningEnabled {
            await sllCoordinator?.runIdleCycle()
        }

        trainingMiner?.flushPendingTurns()
    }
}
