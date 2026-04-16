import Foundation

// MARK: - Skill Health Monitor
//
// Phase 6 of the Self-Learning Loop. Tracks skill effectiveness over time
// and triggers evolution when skills degrade. Inspired by OpenSpace's quality
// tracking metrics.
//
// Health actions:
//   isDegraded (3+ consecutive failures OR success rate < 40% over 5+ uses):
//     -> Trigger SkillEvolver.fix()
//   isStale (not used in 30+ days):
//     -> Demote from Tier 1 catalog to Tier 2 only
//   skipCount > 70% of applications:
//     -> Optimize trigger description
//
// Storage: ~/Library/Application Support/Biscuits/v2/Skills/health_metrics.json

// MARK: - Types

struct SkillHealthMetrics: Codable, Identifiable {
    var id: String { skillID.uuidString }
    let skillID: UUID
    var totalApplications: Int
    var successCount: Int
    var failureCount: Int
    var skipCount: Int
    var avgTokensWithSkill: Double
    var avgTokensWithout: Double
    var lastApplied: Date?
    var lastFailed: Date?
    var degradationStreak: Int

    var successRate: Double {
        totalApplications > 0 ? Double(successCount) / Double(totalApplications) : 0
    }

    var isEffective: Bool {
        successRate > 0.6 && totalApplications >= 3
    }

    var isDegraded: Bool {
        degradationStreak >= 3 || (totalApplications >= 5 && successRate < 0.4)
    }

    var isStale: Bool {
        guard let last = lastApplied else { return true }
        return Date().timeIntervalSince(last) > 30 * 86400
    }

    var isSkippedOften: Bool {
        totalApplications > 0 && Double(skipCount) > Double(totalApplications) * 0.7
    }

    /// Health status for UI display.
    var status: HealthStatus {
        if isDegraded { return .degraded }
        if isStale { return .stale }
        if isEffective { return .healthy }
        return .unknown
    }

    enum HealthStatus: String, Codable {
        case healthy
        case degraded
        case stale
        case unknown
    }

    init(skillID: UUID) {
        self.skillID = skillID
        self.totalApplications = 0
        self.successCount = 0
        self.failureCount = 0
        self.skipCount = 0
        self.avgTokensWithSkill = 0
        self.avgTokensWithout = 0
        self.lastApplied = nil
        self.lastFailed = nil
        self.degradationStreak = 0
    }
}

// MARK: - Monitor

@MainActor
final class SkillHealthMonitor: ObservableObject {
    private let skillStore: SkillStore
    private let eventStore: AgentEventStore?

    /// All health metrics indexed by skill ID string.
    private var metrics: [String: SkillHealthMetrics] = [:]

    /// Published health report for UI dashboard.
    @Published var healthReport: [SkillHealthMetrics] = []

    /// Callback for triggering evolution when degradation is detected.
    /// Set by SelfLearningCoordinator after construction.
    var onDegradationDetected: ((UUID, String) async -> Void)?

    /// Callback for optimizing trigger descriptions when skills are skipped often.
    var onTriggerOptimizationNeeded: ((UUID) async -> Void)?

    private let metricsURL: URL

    init(skillStore: SkillStore, eventStore: AgentEventStore?) {
        self.skillStore = skillStore
        self.eventStore = eventStore

        let skillsDir = BiscuitsStorage.directory(named: "v2/Skills")
        self.metricsURL = skillsDir.appendingPathComponent("health_metrics.json")

        loadMetrics()
    }

    // MARK: - Public API

    /// Record a skill application result. Called post-task.
    func recordApplication(skillID: UUID, outcome: TaskOutcome) {
        let key = skillID.uuidString
        var m = metrics[key] ?? SkillHealthMetrics(skillID: skillID)

        m.totalApplications += 1
        m.lastApplied = Date()

        switch outcome {
        case .success:
            m.successCount += 1
            m.degradationStreak = 0
        case .failure:
            m.failureCount += 1
            m.lastFailed = Date()
            m.degradationStreak += 1
        case .partial:
            // Count partial as half-success for metrics
            m.successCount += 1
            m.degradationStreak = 0
        }

        metrics[key] = m
        saveMetrics()
        updateHealthReport()
    }

    /// Record that a skill was retrieved but the agent ignored it.
    func recordSkip(skillID: UUID) {
        let key = skillID.uuidString
        var m = metrics[key] ?? SkillHealthMetrics(skillID: skillID)
        m.skipCount += 1
        metrics[key] = m
        saveMetrics()
        updateHealthReport()
    }

    /// Run periodic health check on all skills. Called on app launch + every 24h.
    func runHealthCheck() async {
        BiscuitsLog.learning.info("Running skill health check on \(self.metrics.count) skills")

        for (key, metric) in metrics {
            // Degraded: trigger evolution fix
            if metric.isDegraded, let callback = onDegradationDetected {
                let context = "Success rate: \(String(format: "%.0f%%", metric.successRate * 100)), " +
                    "degradation streak: \(metric.degradationStreak), " +
                    "total applications: \(metric.totalApplications)"
                BiscuitsLog.learning.warning("Skill \(key) is degraded: \(context)")
                await callback(metric.skillID, context)
            }

            // Skipped often: optimize trigger description
            if metric.isSkippedOften, let callback = onTriggerOptimizationNeeded {
                BiscuitsLog.learning.info("Skill \(key) is skipped often (\(metric.skipCount)/\(metric.totalApplications)), triggering optimization")
                await callback(metric.skillID)
            }
        }

        updateHealthReport()
    }

    /// Get health metrics for a specific skill.
    func metricsFor(skillID: UUID) -> SkillHealthMetrics? {
        metrics[skillID.uuidString]
    }

    /// Get all metrics.
    func allMetrics() -> [SkillHealthMetrics] {
        Array(metrics.values)
    }

    // MARK: - Private

    private func updateHealthReport() {
        healthReport = Array(metrics.values).sorted { a, b in
            // Sort: degraded first, then by total applications desc
            if a.isDegraded != b.isDegraded { return a.isDegraded }
            return a.totalApplications > b.totalApplications
        }
    }

    private func loadMetrics() {
        guard FileManager.default.fileExists(atPath: metricsURL.path),
              let data = try? Data(contentsOf: metricsURL),
              let decoded = try? BiscuitsStorage.makeDecoder().decode([String: SkillHealthMetrics].self, from: data) else {
            return
        }
        metrics = decoded
        updateHealthReport()
    }

    private func saveMetrics() {
        do {
            let encoder = BiscuitsStorage.makeEncoder()
            let data = try encoder.encode(metrics)
            try data.write(to: metricsURL, options: .atomic)
        } catch {
            BiscuitsLog.learning.error("Failed to save health metrics: \(error.localizedDescription)")
        }
    }
}
