import Foundation
import Combine
import UserNotifications
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Task Scheduler
//
// Persists and executes scheduled tasks at specified times. Supports one-shot,
// daily, weekly, interval, and cron-style schedules. Each execution creates a
// fresh conversation and runs through `AutonomousTaskRunner`, so scheduled tasks
// get the full autonomous pipeline (planning, execution, self-review, debugging,
// verification). Notifications are sent on completion/failure.
//
// Persistence: `~/Library/Application Support/Biscuits/v2/ScheduledTasks/tasks.json`
//
// Timer design: a single 60-second `Timer` checks all tasks on each tick.
// This is intentionally coarse — sub-minute precision is not a goal for
// autonomous agent tasks that take minutes-to-hours to complete.

// MARK: - Data Models

struct ScheduledTask: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    /// The task prompt sent to the agent. This is the "what to do" instruction.
    var prompt: String
    /// When to run.
    var schedule: TaskSchedule
    /// Whether this task is enabled. Disabled tasks are skipped by the timer.
    var isEnabled: Bool
    /// When this task last ran (nil if never).
    var lastRunAt: Date?
    /// Result of the last run.
    var lastRunResult: ScheduledTaskResult?
    /// When this task was created.
    let createdAt: Date
    /// Optional per-execution cost cap in USD. When set, overrides the global
    /// per-conversation budget for this scheduled run.
    var maxCostPerRun: Double?
    /// Whether to send a macOS notification when the task completes.
    var notifyOnComplete: Bool

    init(name: String, prompt: String, schedule: TaskSchedule,
         maxCostPerRun: Double? = nil, notifyOnComplete: Bool = true) {
        self.id = UUID()
        self.name = name
        self.prompt = prompt
        self.schedule = schedule
        self.isEnabled = true
        self.lastRunAt = nil
        self.lastRunResult = nil
        self.createdAt = Date()
        self.maxCostPerRun = maxCostPerRun
        self.notifyOnComplete = notifyOnComplete
    }
}

struct ScheduledTaskResult: Codable, Equatable {
    let success: Bool
    let summary: String
    let startedAt: Date
    let completedAt: Date
    let costUSD: Double?

    var durationFormatted: String {
        let seconds = completedAt.timeIntervalSince(startedAt)
        if seconds < 60 {
            return String(format: "%.0fs", seconds)
        } else if seconds < 3600 {
            return String(format: "%.0fm %.0fs", seconds / 60, seconds.truncatingRemainder(dividingBy: 60))
        } else {
            let hours = Int(seconds / 3600)
            let mins = Int((seconds.truncatingRemainder(dividingBy: 3600)) / 60)
            return "\(hours)h \(mins)m"
        }
    }
}

enum TaskSchedule: Codable, Equatable {
    /// Run once at a specific date/time.
    case once(at: Date)
    /// Cron-style recurring schedule.
    case recurring(CronExpression)
    /// Run every N seconds.
    case interval(seconds: TimeInterval)
    /// Daily at a specific hour and minute.
    case daily(hour: Int, minute: Int)
    /// Weekly on a specific day at a specific time.
    /// Uses Calendar convention: dayOfWeek 1=Sunday, 7=Saturday.
    /// NOTE: This differs from CronExpression which uses POSIX cron convention
    /// (0=Sunday, 6=Saturday). The conversion happens inside CronExpression.matches().
    case weekly(dayOfWeek: Int, hour: Int, minute: Int)

    /// Cached formatter for display descriptions. Allocated once, reused on every call.
    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    /// Human-readable description of this schedule.
    var displayDescription: String {
        switch self {
        case .once(let date):
            return "Once at \(Self.dateTimeFormatter.string(from: date))"
        case .recurring(let cron):
            return "Cron: \(cron.expression)"
        case .interval(let seconds):
            if seconds < 60 {
                return "Every \(Int(seconds))s"
            } else if seconds < 3600 {
                return "Every \(Int(seconds / 60))m"
            } else {
                return "Every \(Int(seconds / 3600))h"
            }
        case .daily(let hour, let minute):
            return String(format: "Daily at %d:%02d", hour, minute)
        case .weekly(let dow, let hour, let minute):
            let days = ["", "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
            let dayName = dow >= 1 && dow <= 7 ? days[dow] : "Day \(dow)"
            return String(format: "%@ at %d:%02d", dayName, hour, minute)
        }
    }
}

// MARK: - Cron Expression

struct CronExpression: Codable, Equatable {
    let minute: String    // 0-59 or *
    let hour: String      // 0-23 or *
    let dayOfMonth: String // 1-31 or *
    let month: String     // 1-12 or *
    let dayOfWeek: String // 0-6 (0=Sunday) or *

    /// The original cron string for display purposes.
    var expression: String {
        "\(minute) \(hour) \(dayOfMonth) \(month) \(dayOfWeek)"
    }

    /// Parse a standard 5-field cron string: "0 2 * * *" = 2am daily.
    static func parse(_ string: String) -> CronExpression? {
        let parts = string.trimmingCharacters(in: .whitespaces)
            .split(separator: " ", omittingEmptySubsequences: true)
            .map(String.init)
        guard parts.count == 5 else { return nil }
        // Basic validation: each field must be * or a valid number/range
        for (index, part) in parts.enumerated() {
            if part == "*" { continue }
            // Accept simple numbers, ranges (1-5), lists (1,3,5), and step values (*/5)
            let valid = part.allSatisfy { $0.isNumber || $0 == "," || $0 == "-" || $0 == "/" || $0 == "*" }
            guard valid else { return nil }
            // Validate ranges for each field
            if let num = Int(part) {
                switch index {
                case 0: guard (0...59).contains(num) else { return nil }
                case 1: guard (0...23).contains(num) else { return nil }
                case 2: guard (1...31).contains(num) else { return nil }
                case 3: guard (1...12).contains(num) else { return nil }
                case 4: guard (0...6).contains(num) else { return nil }
                default: break
                }
            }
        }
        return CronExpression(
            minute: parts[0],
            hour: parts[1],
            dayOfMonth: parts[2],
            month: parts[3],
            dayOfWeek: parts[4]
        )
    }

    /// Check if the given date matches this cron expression.
    func matches(date: Date) -> Bool {
        let calendar = Calendar.current
        let components = calendar.dateComponents([.minute, .hour, .day, .month, .weekday], from: date)
        guard let min = components.minute,
              let hr = components.hour,
              let dom = components.day,
              let mo = components.month,
              let dow = components.weekday else { return false }

        // Calendar.weekday: 1=Sunday, 7=Saturday. Cron: 0=Sunday, 6=Saturday.
        let cronDow = dow - 1

        return fieldMatches(minute, value: min, rangeMin: 0)
            && fieldMatches(hour, value: hr, rangeMin: 0)
            && fieldMatches(dayOfMonth, value: dom, rangeMin: 1)
            && fieldMatches(month, value: mo, rangeMin: 1)
            && fieldMatches(dayOfWeek, value: cronDow, rangeMin: 0)
    }

    /// Check if a cron field matches a value. Supports *, exact numbers,
    /// ranges (1-5), lists (1,3,5), and step values (*/5).
    /// `rangeMin` is the minimum valid value for this field (0 for minute/hour/DOW,
    /// 1 for day-of-month and month) — needed for correct step-value computation.
    private func fieldMatches(_ field: String, value: Int, rangeMin: Int = 0) -> Bool {
        if field == "*" { return true }

        // Step values: */5 means every 5th starting from rangeMin
        if field.hasPrefix("*/"), let step = Int(field.dropFirst(2)), step > 0 {
            return (value - rangeMin) % step == 0
        }

        // List: 1,3,5
        if field.contains(",") {
            let parts = field.split(separator: ",").compactMap { Int($0) }
            return parts.contains(value)
        }

        // Range: 1-5 (guard against reversed ranges to prevent fatal error)
        if field.contains("-") {
            let parts = field.split(separator: "-").compactMap { Int($0) }
            if parts.count == 2 {
                let lo = min(parts[0], parts[1])
                let hi = max(parts[0], parts[1])
                return (lo...hi).contains(value)
            }
        }

        // Exact match
        if let exact = Int(field) {
            return exact == value
        }

        return false
    }
}

// MARK: - Scheduler Errors

enum TaskSchedulerError: Error, LocalizedError {
    case taskNotFound(String)
    case invalidSchedule(String)
    case runnerUnavailable
    case alreadyRunning(String)

    var errorDescription: String? {
        switch self {
        case .taskNotFound(let name): return "No scheduled task found matching '\(name)'"
        case .invalidSchedule(let reason): return "Invalid schedule: \(reason)"
        case .runnerUnavailable: return "Autonomous task runner is not available"
        case .alreadyRunning(let name): return "Task '\(name)' is already running"
        }
    }
}

// MARK: - Task Scheduler

@MainActor
final class TaskScheduler: ObservableObject {

    // MARK: - Published State

    @Published private(set) var tasks: [ScheduledTask] = []
    /// ID of the task currently executing, if any.
    @Published private(set) var runningTaskID: UUID?

    // MARK: - Dependencies

    /// Called when a scheduled task needs to execute. Set by AppCoordinator to
    /// bridge into AutonomousTaskRunner without creating a circular dependency.
    var onExecuteTask: ((ScheduledTask) async -> ScheduledTaskResult)?

    // MARK: - Private

    private let storageURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var checkTimer: Timer?
    /// Tracks which tasks are currently being executed to prevent overlapping runs.
    private var executingTaskIDs: Set<UUID> = []

    // MARK: - Init

    init(directory: URL = BiscuitsStorage.directory(named: "v2/ScheduledTasks")) {
        self.storageURL = directory.appendingPathComponent("tasks.json")
        self.encoder = BiscuitsStorage.makeEncoder(prettyPrinted: true)
        self.decoder = BiscuitsStorage.makeDecoder()
        loadFromDisk()
        startTimer()
    }

    deinit {
        checkTimer?.invalidate()
    }

    // MARK: - CRUD

    /// Create a new scheduled task and persist it.
    @discardableResult
    func create(_ task: ScheduledTask) -> ScheduledTask {
        tasks.append(task)
        saveToDisk()
        BiscuitsLog.autonomous.info("TaskScheduler: created task '\(task.name)' — \(task.schedule.displayDescription)")
        return task
    }

    /// Create a task from a name, prompt, and schedule.
    @discardableResult
    func create(name: String, prompt: String, schedule: TaskSchedule,
                maxCostPerRun: Double? = nil, notifyOnComplete: Bool = true) -> ScheduledTask {
        let task = ScheduledTask(
            name: name,
            prompt: prompt,
            schedule: schedule,
            maxCostPerRun: maxCostPerRun,
            notifyOnComplete: notifyOnComplete
        )
        return create(task)
    }

    /// Update an existing task by ID. Returns false if the task wasn't found.
    @discardableResult
    func update(_ task: ScheduledTask) -> Bool {
        guard let index = tasks.firstIndex(where: { $0.id == task.id }) else { return false }
        tasks[index] = task
        saveToDisk()
        return true
    }

    /// Remove a task by ID.
    @discardableResult
    func remove(id: UUID) -> Bool {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return false }
        let name = tasks[index].name
        tasks.remove(at: index)
        saveToDisk()
        BiscuitsLog.autonomous.info("TaskScheduler: removed task '\(name)'")
        return true
    }

    /// Remove a task by name (case-insensitive prefix match).
    @discardableResult
    func remove(name: String) -> Bool {
        let lower = name.lowercased()
        guard let index = tasks.firstIndex(where: {
            $0.name.lowercased() == lower || $0.name.lowercased().hasPrefix(lower)
        }) else { return false }
        let taskName = tasks[index].name
        tasks.remove(at: index)
        saveToDisk()
        BiscuitsLog.autonomous.info("TaskScheduler: removed task '\(taskName)'")
        return true
    }

    /// Toggle a task's enabled state.
    func toggleEnabled(id: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[index].isEnabled.toggle()
        saveToDisk()
    }

    /// Find a task by name (case-insensitive prefix match) or UUID string.
    func find(query: String) -> ScheduledTask? {
        // Try UUID first
        if let uuid = UUID(uuidString: query) {
            return tasks.first(where: { $0.id == uuid })
        }
        // Then name prefix
        let lower = query.lowercased()
        return tasks.first(where: {
            $0.name.lowercased() == lower || $0.name.lowercased().hasPrefix(lower)
        })
    }

    // MARK: - Timer

    /// The check timer fires every 60 seconds and evaluates each task.
    private func startTimer() {
        checkTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkScheduledTasks()
            }
        }
    }

    /// Evaluate all enabled tasks to see if any are due.
    /// Tasks are queued and executed sequentially — only one scheduled task
    /// runs at a time to avoid fighting over the shared AutonomousTaskRunner.
    private func checkScheduledTasks() {
        let now = Date()
        // Only launch a new task if nothing is currently executing
        guard runningTaskID == nil else { return }
        // Find the first due task (sequential execution, not concurrent)
        guard let dueTask = tasks.first(where: { task in
            task.isEnabled && !executingTaskIDs.contains(task.id) && isDue(task, at: now)
        }) else { return }
        // BUG FIX (MED-7): claim the slot synchronously here so a coincident
        // timer tick or a manual `runDue` invocation can't dispatch a second
        // task before `executeScheduledTask` assigns runningTaskID. Without
        // this, the `guard runningTaskID == nil` check above could pass
        // twice and two scheduled tasks would run concurrently (cost-budget
        // / runner-busy guards depend on the single-task invariant).
        // We only set `runningTaskID` here — `executingTaskIDs.insert` is
        // left to `executeScheduledTask` because that path has its own
        // `guard !executingTaskIDs.contains(...)` check.
        runningTaskID = dueTask.id
        Task { [weak self] in
            await self?.executeScheduledTask(dueTask)
        }
    }

    /// Determine if a task is due at the given time.
    private func isDue(_ task: ScheduledTask, at now: Date) -> Bool {
        switch task.schedule {
        case .once(let targetDate):
            // Due if we haven't run it yet and the target time has passed
            guard task.lastRunAt == nil else { return false }
            return now >= targetDate

        case .recurring(let cron):
            // Due if the cron matches the current minute and we haven't run
            // in this minute window
            guard cron.matches(date: now) else { return false }
            if let lastRun = task.lastRunAt {
                // Don't re-trigger within the same minute
                let calendar = Calendar.current
                return !calendar.isDate(lastRun, equalTo: now, toGranularity: .minute)
            }
            return true

        case .interval(let seconds):
            if let lastRun = task.lastRunAt {
                return now.timeIntervalSince(lastRun) >= seconds
            }
            // Never run before — due immediately
            return true

        case .daily(let hour, let minute):
            let calendar = Calendar.current
            let components = calendar.dateComponents([.hour, .minute], from: now)
            // Widen the trigger window: fire if the current time is AT or PAST
            // the target time today. This handles the case where the Mac was
            // asleep during the exact target minute. The `lastRunAt` same-day
            // guard prevents double-firing.
            guard let nowHour = components.hour, let nowMin = components.minute else { return false }
            let nowMinutes = nowHour * 60 + nowMin
            let targetMinutes = hour * 60 + minute
            guard nowMinutes >= targetMinutes else { return false }
            if let lastRun = task.lastRunAt {
                return !calendar.isDate(lastRun, inSameDayAs: now)
            }
            return true

        case .weekly(let dayOfWeek, let hour, let minute):
            let calendar = Calendar.current
            let components = calendar.dateComponents([.weekday, .hour, .minute], from: now)
            guard components.weekday == dayOfWeek else { return false }
            // Widen the trigger window past the exact target minute so a Mac
            // that wakes after the scheduled minute still fires. Same-minute
            // granularity guard against double-fire via lastRunAt.
            guard let nowHour = components.hour, let nowMin = components.minute else { return false }
            let nowMinutes = nowHour * 60 + nowMin
            let targetMinutes = hour * 60 + minute
            guard nowMinutes >= targetMinutes else { return false }
            if let lastRun = task.lastRunAt {
                return !calendar.isDate(lastRun, inSameDayAs: now)
            }
            return true
        }
    }

    // MARK: - Execution

    /// Execute a scheduled task. Creates a fresh conversation context and
    /// delegates to the registered runner callback.
    private func executeScheduledTask(_ task: ScheduledTask) async {
        // Ensure runningTaskID is always cleared on every exit path so the
        // scheduler cannot wedge permanently if an early guard fires.
        defer {
            if runningTaskID == task.id {
                runningTaskID = nil
            }
        }
        guard let executor = onExecuteTask else {
            BiscuitsLog.autonomous.error("TaskScheduler: no executor configured, cannot run '\(task.name)'")
            return
        }
        guard !executingTaskIDs.contains(task.id) else {
            BiscuitsLog.autonomous.warning("TaskScheduler: task '\(task.name)' is already running, skipping")
            return
        }

        executingTaskIDs.insert(task.id)
        runningTaskID = task.id
        BiscuitsLog.autonomous.info("TaskScheduler: executing task '\(task.name)'")

        // Mark last-run time immediately so the timer doesn't re-trigger
        if let index = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[index].lastRunAt = Date()
            saveToDisk()
        }

        let result = await executor(task)

        // Re-find the task by ID after the await — other tasks may have
        // modified and persisted the array during the suspension point.
        if let index = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[index].lastRunResult = result
            tasks[index].lastRunAt = result.completedAt

            // For one-shot tasks, disable after execution
            if case .once = tasks[index].schedule {
                tasks[index].isEnabled = false
            }

            saveToDisk()
        }

        executingTaskIDs.remove(task.id)
        // runningTaskID is cleared by the defer at the top of this method.

        // Send notification if configured
        if task.notifyOnComplete {
            await sendCompletionNotification(task: task, result: result)
        }

        BiscuitsLog.autonomous.info(
            "TaskScheduler: task '\(task.name)' completed — success=\(result.success), duration=\(result.durationFormatted)"
        )
    }

    // MARK: - Next Run Time

    /// Compute the next run time for a task. Returns nil for disabled or
    /// completed one-shot tasks.
    func nextRunTime(for task: ScheduledTask) -> Date? {
        guard task.isEnabled else { return nil }
        let now = Date()

        switch task.schedule {
        case .once(let date):
            return task.lastRunAt == nil ? date : nil

        case .interval(let seconds):
            if let lastRun = task.lastRunAt {
                return lastRun.addingTimeInterval(seconds)
            }
            return now

        case .daily(let hour, let minute):
            let calendar = Calendar.current
            var components = calendar.dateComponents([.year, .month, .day], from: now)
            components.hour = hour
            components.minute = minute
            components.second = 0
            guard let candidate = calendar.date(from: components) else { return nil }
            return candidate > now ? candidate : calendar.date(byAdding: .day, value: 1, to: candidate)

        case .weekly(let dayOfWeek, let hour, let minute):
            let calendar = Calendar.current
            var components = DateComponents()
            components.weekday = dayOfWeek
            components.hour = hour
            components.minute = minute
            return calendar.nextDate(after: now, matching: components, matchingPolicy: .nextTime)

        case .recurring:
            // For cron, compute next matching minute by iterating forward
            // (up to 7 days). This is a brute-force approach but cron matching
            // is inexpensive and 7 days of minutes is only ~10K iterations.
            let calendar = Calendar.current
            var candidate = calendar.date(
                bySetting: .second, value: 0,
                of: calendar.date(byAdding: .minute, value: 1, to: now) ?? now
            ) ?? now
            let maxDate = calendar.date(byAdding: .day, value: 7, to: now) ?? now

            if case .recurring(let cron) = task.schedule {
                while candidate <= maxDate {
                    if cron.matches(date: candidate) {
                        return candidate
                    }
                    candidate = calendar.date(byAdding: .minute, value: 1, to: candidate) ?? maxDate
                }
            }
            return nil
        }
    }

    // MARK: - Notifications

    private func sendCompletionNotification(task: ScheduledTask, result: ScheduledTaskResult) async {
        let center = UNUserNotificationCenter.current()

        // Request authorization lazily
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            guard granted else { return }
        } catch {
            BiscuitsLog.autonomous.error("TaskScheduler: notification auth failed — \(error.localizedDescription)")
            return
        }

        let content = UNMutableNotificationContent()
        content.title = result.success ? "Task completed" : "Task failed"
        content.body = "\(task.name): \(result.summary.prefix(200))"
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "scheduled-\(task.id.uuidString)",
            content: content,
            trigger: nil // Deliver immediately
        )

        do {
            try await center.add(request)
        } catch {
            BiscuitsLog.autonomous.error("TaskScheduler: failed to send notification — \(error.localizedDescription)")
        }
    }

    // MARK: - Persistence

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }
        do {
            let data = try Data(contentsOf: storageURL)
            tasks = try decoder.decode([ScheduledTask].self, from: data)
        } catch {
            BiscuitsLog.autonomous.error("TaskScheduler: failed to load tasks — \(error.localizedDescription)")
            tasks = []
        }
    }

    private func saveToDisk() {
        do {
            let dir = storageURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let data = try encoder.encode(tasks)
            // TOCTOU guard (matches fixes #91/#103/#104/#110/#111/#112): narrow
            // birth mode to 0600. Scheduled tasks hold user-authored natural-
            // language prompts that can contain credentials, tokens, or PII
            // the user pasted when configuring the task.
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: storageURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
        } catch {
            BiscuitsLog.autonomous.error("TaskScheduler: failed to save tasks — \(error.localizedDescription)")
        }
    }

    // MARK: - Schedule Parsing from Natural Language

    /// Parse a schedule from a natural-language string like "daily at 8:00am",
    /// "every 30 minutes", "cron 0 2 * * *", "tomorrow at 3pm".
    static func parseSchedule(_ input: String) -> TaskSchedule? {
        let lower = input.lowercased().trimmingCharacters(in: .whitespaces)

        // Cron format: "cron <expression>" or "cron \"<expression>\""
        if lower.hasPrefix("cron ") {
            let cronStr = String(input.dropFirst(5))
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            if let cron = CronExpression.parse(cronStr) {
                return .recurring(cron)
            }
            return nil
        }

        // Weekly format: "weekly on Monday at H:MM" or "every Monday at H:MM"
        let weeklyPattern = try? NSRegularExpression(
            pattern: "(?:weekly on|every)\\s+(monday|tuesday|wednesday|thursday|friday|saturday|sunday)\\s+at\\s+(\\S+)",
            options: .caseInsensitive
        )
        if let match = weeklyPattern?.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let dayRange = Range(match.range(at: 1), in: lower),
           let timeRange = Range(match.range(at: 2), in: lower) {
            let dayName = String(lower[dayRange])
            let timeStr = String(lower[timeRange])
            if let dow = dayOfWeekFromName(dayName), let (hour, minute) = parseTime(timeStr) {
                return .weekly(dayOfWeek: dow, hour: hour, minute: minute)
            }
        }

        // Interval format: "every N minutes/hours/seconds"
        if lower.hasPrefix("every ") {
            let rest = String(lower.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            return parseInterval(rest)
        }

        // Daily format: "daily at H:MM[am/pm]"
        if lower.hasPrefix("daily at ") || lower.hasPrefix("daily ") {
            let timeStr = lower.replacingOccurrences(of: "daily at ", with: "")
                .replacingOccurrences(of: "daily ", with: "")
                .trimmingCharacters(in: .whitespaces)
            if let (hour, minute) = parseTime(timeStr) {
                return .daily(hour: hour, minute: minute)
            }
            return nil
        }

        // "at H:MM[am/pm]" (one-shot today/tomorrow)
        if lower.hasPrefix("at ") || lower.contains(" at ") {
            let timeStr: String
            if lower.hasPrefix("at ") {
                timeStr = String(lower.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else if let range = lower.range(of: " at ") {
                timeStr = String(lower[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            } else {
                return nil
            }
            if let (hour, minute) = parseTime(timeStr) {
                let calendar = Calendar.current
                var components = calendar.dateComponents([.year, .month, .day], from: Date())
                components.hour = hour
                components.minute = minute
                components.second = 0
                if var date = calendar.date(from: components) {
                    // If the time has already passed today, schedule for tomorrow
                    if date < Date() {
                        date = calendar.date(byAdding: .day, value: 1, to: date) ?? date
                    }
                    return .once(at: date)
                }
            }
        }

        return nil
    }

    /// Parse a time string like "8:00am", "14:30", "2pm", "8am".
    private static func parseTime(_ input: String) -> (hour: Int, minute: Int)? {
        let clean = input.trimmingCharacters(in: .whitespaces).lowercased()

        // Try "H:MMam/pm" or "H:MM am/pm"
        let hasPM = clean.hasSuffix("pm")
        let hasAM = clean.hasSuffix("am")
        var numPart = clean
        if hasPM || hasAM {
            numPart = String(clean.dropLast(2)).trimmingCharacters(in: .whitespaces)
        }

        let parts = numPart.split(separator: ":").map(String.init)
        if parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]) {
            var hour = h
            if hasPM && hour < 12 { hour += 12 }
            if hasAM && hour == 12 { hour = 0 }
            guard (0...23).contains(hour), (0...59).contains(m) else { return nil }
            return (hour, m)
        } else if parts.count == 1, let h = Int(parts[0]) {
            var hour = h
            if hasPM && hour < 12 { hour += 12 }
            if hasAM && hour == 12 { hour = 0 }
            guard (0...23).contains(hour) else { return nil }
            return (hour, 0)
        }

        return nil
    }

    /// Parse an interval string like "30 minutes", "2 hours", "90 seconds".
    private static func parseInterval(_ input: String) -> TaskSchedule? {
        let parts = input.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count >= 1 else { return nil }

        let numberStr = parts[0]
        guard let number = Double(numberStr), number > 0 else { return nil }

        let unit = parts.count > 1 ? parts[1].lowercased() : "minutes"

        let seconds: TimeInterval
        if unit.hasPrefix("second") || unit == "s" {
            seconds = number
        } else if unit.hasPrefix("minute") || unit == "m" || unit == "min" {
            seconds = number * 60
        } else if unit.hasPrefix("hour") || unit == "h" || unit == "hr" {
            seconds = number * 3600
        } else {
            // Default to minutes
            seconds = number * 60
        }

        guard seconds >= 60 else { return nil } // Minimum 1 minute interval
        return .interval(seconds: seconds)
    }

    /// Convert a day name to Calendar.weekday value (1=Sunday, 7=Saturday).
    private static func dayOfWeekFromName(_ name: String) -> Int? {
        switch name.lowercased() {
        case "sunday", "sun": return 1
        case "monday", "mon": return 2
        case "tuesday", "tue", "tues": return 3
        case "wednesday", "wed": return 4
        case "thursday", "thu", "thurs": return 5
        case "friday", "fri": return 6
        case "saturday", "sat": return 7
        default: return nil
        }
    }
}
