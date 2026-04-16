import Foundation
import UserNotifications

/// Posts native macOS notifications when a long-running operation crosses a
/// configurable threshold, so the user can switch away from Biscuits and still
/// be alerted when work finishes (or stalls).
///
/// Behavior:
/// - `begin()` arms a watchdog `Task` that waits `threshold` seconds. If the
///   operation hasn't called `complete()` by then, a "still working" alert is
///   delivered.
/// - `complete()` cancels the watchdog. If the threshold alert already fired,
///   it follows up with a "Finished" notification so the user knows to come back.
/// - Authorization is requested lazily on the first delivery — never on app
///   launch — and cached. If the user denies, all subsequent calls become
///   silent no-ops (no error spam).
@MainActor
final class LongRunningNotificationManager {
    static let shared = LongRunningNotificationManager()

    private struct PendingTask {
        let title: String
        let startedAt: Date
        let threshold: TimeInterval
        var firedThresholdAlert: Bool
        var watchdog: Task<Void, Never>?
    }

    private var pendingTasks: [String: PendingTask] = [:]
    /// Tri-state: nil = not yet requested, true = granted, false = denied.
    private var authorizationGranted: Bool? = nil

    private init() {}

    // MARK: - Public API

    /// Arm a watchdog. If `complete(taskID:)` is not called within `threshold`
    /// seconds, a notification is delivered.
    func begin(taskID: String, title: String, threshold: TimeInterval) {
        // Cancel any prior pending entry for this id (caller is reusing it).
        if let existing = pendingTasks[taskID] {
            existing.watchdog?.cancel()
        }

        var task = PendingTask(
            title: title,
            startedAt: Date(),
            threshold: threshold,
            firedThresholdAlert: false,
            watchdog: nil
        )

        // Spawn the watchdog. We capture taskID and threshold by value so the
        // closure stays self-contained.
        let watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(threshold * 1_000_000_000))
            if Task.isCancelled { return }
            await self?.fireThresholdAlert(taskID: taskID)
        }
        task.watchdog = watchdog
        pendingTasks[taskID] = task
    }

    /// Mark the operation as finished. If the threshold alert already fired,
    /// post a follow-up "Finished" notification. Otherwise stay silent.
    func complete(taskID: String, summary: String? = nil) {
        guard let task = pendingTasks.removeValue(forKey: taskID) else { return }
        task.watchdog?.cancel()
        guard task.firedThresholdAlert else { return }

        let elapsed = Int(Date().timeIntervalSince(task.startedAt))
        let body: String
        if let summary, !summary.isEmpty {
            body = "\(summary) (\(elapsed)s total)"
        } else {
            body = "Finished after \(elapsed)s."
        }

        let content = UNMutableNotificationContent()
        content.title = task.title
        content.body = body
        content.sound = .default

        Task { await deliver(content) }
    }

    /// Same as `complete` but for the failure case, with an error glyph in the body.
    func fail(taskID: String, error: String) {
        guard let task = pendingTasks.removeValue(forKey: taskID) else { return }
        task.watchdog?.cancel()
        guard task.firedThresholdAlert else { return }

        let elapsed = Int(Date().timeIntervalSince(task.startedAt))
        let content = UNMutableNotificationContent()
        content.title = task.title
        content.body = "Failed after \(elapsed)s — \(error)"
        content.sound = .default

        Task { await deliver(content) }
    }

    // MARK: - Internal

    private func fireThresholdAlert(taskID: String) async {
        guard var task = pendingTasks[taskID] else { return }
        let elapsed = Int(Date().timeIntervalSince(task.startedAt))
        task.firedThresholdAlert = true
        pendingTasks[taskID] = task

        let content = UNMutableNotificationContent()
        content.title = task.title
        content.body = "Still working… (\(elapsed)s)"
        content.sound = .default
        await deliver(content)
    }

    private func deliver(_ content: UNMutableNotificationContent) async {
        let granted = await ensureAuthorization()
        guard granted else { return }
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            BiscuitsLog.assistant.warning("Notification delivery failed: \(error.localizedDescription)")
        }
    }

    private func ensureAuthorization() async -> Bool {
        if let cached = authorizationGranted { return cached }
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
            authorizationGranted = granted
            return granted
        } catch {
            authorizationGranted = false
            return false
        }
    }
}
