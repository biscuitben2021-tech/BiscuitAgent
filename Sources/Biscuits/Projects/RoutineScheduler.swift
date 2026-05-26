// RoutineScheduler.swift — Persists `RoutineSchedule` records and fires
// the routine runner when a schedule is due.
// Location: Sources/Biscuits/Projects/
//
// This is INTENTIONALLY a separate type from `TaskScheduler` (which keeps
// supporting `/schedule` slash commands). The two systems share nothing
// except the underlying notion of a periodic timer — the routine
// scheduler's records are scoped to projects, are paused/resumed via UI,
// and produce `RoutineRun` entries instead of `ScheduledTaskResult`.
//
// Persistence:
//   <workspace>/.biscuits/projects/<projectID>/schedules/<scheduleID>.json
//
// Timer design: a single 30-second `Timer` checks every schedule on each
// tick. Sub-minute precision isn't a goal — these are personal routines,
// not real-time triggers. The 30-second period gives a worst-case latency
// of 30s past the configured time, which is well under "the user notices."

import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Scheduler

@MainActor
final class RoutineScheduler: ObservableObject {
    @Published private(set) var schedules: [RoutineSchedule] = []
    /// Most recent error surfaced by the scheduler (timer setup, persistence
    /// failure, etc.). Nil during normal operation.
    @Published var lastError: String?

    /// Wired by `AppCoordinator` after the runner exists. Called when a
    /// schedule fires — the runner does the actual work; the scheduler
    /// just decides "fire vs. skip."
    var onFire: ((RoutineSchedule) -> Void)?

    private let projectStore: ProjectStore
    private let routineStore: RoutineStore
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private(set) var workspace: WorkspaceHandle?
    private var checkTimer: Timer?

    /// Tracks schedule IDs the runner has accepted in this tick — prevents
    /// the timer firing the same schedule twice when the runner is slow to
    /// transition `RoutineRun` from `.waiting` → `.running`.
    private var inFlight: Set<UUID> = []

    init(projectStore: ProjectStore, routineStore: RoutineStore) {
        self.projectStore = projectStore
        self.routineStore = routineStore
        self.encoder = BiscuitsStorage.makeEncoder(prettyPrinted: true)
        self.decoder = BiscuitsStorage.makeDecoder()
    }

    deinit {
        checkTimer?.invalidate()
    }

    func bind(to workspace: WorkspaceHandle) {
        if let existing = self.workspace, existing.rootURL == workspace.rootURL {
            return
        }
        self.workspace = workspace
        loadFromDisk()
        startTimer()
    }

    // MARK: - CRUD

    @discardableResult
    func create(routineID: UUID, projectID: UUID, cadence: RoutineCadence) -> RoutineSchedule? {
        guard workspace != nil else {
            BiscuitsLog.storage.error("RoutineScheduler.create called before workspace bind")
            return nil
        }
        let schedule = RoutineSchedule(routineID: routineID, projectID: projectID, cadence: cadence)
        do {
            try persist(schedule)
            schedules.append(schedule)
            return schedule
        } catch {
            BiscuitsLog.storage.error("RoutineScheduler.create failed: \(error.localizedDescription)")
            lastError = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func update(_ schedule: RoutineSchedule) -> Bool {
        guard let index = schedules.firstIndex(where: { $0.id == schedule.id }) else { return false }
        do {
            try persist(schedule)
            schedules[index] = schedule
            return true
        } catch {
            BiscuitsLog.storage.error("RoutineScheduler.update failed: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func delete(id: UUID) -> Bool {
        guard let schedule = schedules.first(where: { $0.id == id }) else { return false }
        guard let url = scheduleURL(schedule) else { return false }
        try? FileManager.default.removeItem(at: url)
        schedules.removeAll(where: { $0.id == id })
        inFlight.remove(id)
        return true
    }

    /// Drop every schedule whose `projectID` matches `projectID` from the
    /// in-memory store and the in-flight set. On-disk schedule files live
    /// under the project's directory and are removed when `ProjectStore.delete`
    /// removes that directory — this purge handles the in-memory half so the
    /// 30 s `tick()` loop doesn't keep iterating phantom schedules.
    ///
    /// BUG FIX (2026-05-19 audit, HIGH): `ProjectStore.delete` previously
    /// only cleaned its own slice of state. Schedules and their `inFlight`
    /// markers survived in memory and the scheduler kept calling `onFire`
    /// for them with a `projectID` that no project owned. At minimum that
    /// was log spam and a duplicate-fire risk once `inFlight` was cleared;
    /// at worst a routine could fire under a vanished project and pick up
    /// the seeded Default's tool floor + workspace path.
    func purge(projectID: UUID) {
        let dropped = schedules.filter { $0.projectID == projectID }.map(\.id)
        guard !dropped.isEmpty else { return }
        schedules.removeAll { $0.projectID == projectID }
        for id in dropped {
            inFlight.remove(id)
        }
        BiscuitsLog.storage.info(
            "RoutineScheduler.purge: dropped \(dropped.count, privacy: .public) schedule(s) for project \(projectID.uuidString, privacy: .public)"
        )
    }

    /// Pause/resume a schedule. Pausing does NOT cancel an in-flight run —
    /// only prevents future fires.
    func setPaused(_ id: UUID, paused: Bool) {
        guard let index = schedules.firstIndex(where: { $0.id == id }) else { return }
        schedules[index].isPaused = paused
        _ = update(schedules[index])
    }

    /// Mark a schedule as having fired. Called by the runner when it picks
    /// up a fire callback — updates `lastRunAt` and clears the in-flight
    /// flag so the next tick can fire it again if cadence allows.
    func recordFire(scheduleID: UUID, status: RoutineRunStatus) {
        guard let index = schedules.firstIndex(where: { $0.id == scheduleID }) else { return }
        var schedule = schedules[index]
        schedule.lastRunAt = Date()
        schedule.lastRunStatus = status
        // For one-shots, auto-pause after the fire so the timer doesn't
        // re-trigger on a timer-clock skew that pushes "now" backwards.
        if case .once = schedule.cadence {
            schedule.isPaused = true
        }
        _ = update(schedule)
        inFlight.remove(scheduleID)
    }

    // MARK: - Queries

    func schedules(in projectID: UUID) -> [RoutineSchedule] {
        schedules.filter { $0.projectID == projectID }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func schedules(forRoutine routineID: UUID) -> [RoutineSchedule] {
        schedules.filter { $0.routineID == routineID }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Compute the next fire time for a schedule. Returns nil for paused
    /// schedules and one-shots that have already fired.
    func nextRunTime(for schedule: RoutineSchedule, now: Date = Date()) -> Date? {
        guard !schedule.isPaused else { return nil }
        switch schedule.cadence {
        case .once(let date):
            return schedule.lastRunAt == nil && date >= now ? date :
                   schedule.lastRunAt == nil ? date : nil
        case .daily(let hour, let minute):
            return nextDaily(hour: hour, minute: minute, now: now)
        case .weekdays(let hour, let minute):
            // Same algorithm as .daily, but skip Saturday (7) and Sunday (1).
            // Walk forward day by day starting from today's candidate.
            var candidate = nextDaily(hour: hour, minute: minute, now: now)
            for _ in 0..<8 {
                guard let c = candidate else { return nil }
                let wd = Calendar.current.component(.weekday, from: c)
                if wd != 1 && wd != 7 { return c }
                candidate = Calendar.current.date(byAdding: .day, value: 1, to: c)
            }
            return candidate
        case .weekly(let weekday, let hour, let minute):
            var components = DateComponents()
            components.weekday = weekday
            components.hour = hour
            components.minute = minute
            return Calendar.current.nextDate(after: now, matching: components, matchingPolicy: .nextTime)
        case .everyHours(let n):
            let interval = TimeInterval(max(1, n) * 3600)
            if let last = schedule.lastRunAt {
                return last.addingTimeInterval(interval)
            }
            return schedule.createdAt.addingTimeInterval(interval)
        }
    }

    // MARK: - Timer

    private func startTimer() {
        checkTimer?.invalidate()
        // Fire once immediately to catch schedules that came due while the
        // app was closed; then every 30s thereafter.
        DispatchQueue.main.async { [weak self] in
            self?.tick()
        }
        checkTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
    }

    private func tick() {
        let now = Date()
        // BUG FIX (2026-05-18 audit, HIGH-H): if `onFire` isn't wired yet
        // (race between scheduler init and the AppCoordinator's
        // onFire-installation), the `inFlight` insert lands but no one
        // clears it — the schedule is then permanently stuck (every
        // subsequent tick skips it because `!inFlight.contains` is
        // false). Resolve by short-circuiting the entire tick when
        // `onFire` is unset: there's nothing to fire anyway, so the
        // schedules can remain eligible for the next tick once wiring
        // completes.
        guard let onFire = self.onFire else { return }
        for schedule in schedules where !schedule.isPaused && !inFlight.contains(schedule.id) {
            if isDue(schedule, at: now) {
                inFlight.insert(schedule.id)
                onFire(schedule)
            }
        }
    }

    private func isDue(_ schedule: RoutineSchedule, at now: Date) -> Bool {
        switch schedule.cadence {
        case .once(let date):
            return schedule.lastRunAt == nil && now >= date
        case .daily(let hour, let minute):
            // BUG FIX (bug-hunter): previously required exact minute
            // match (`now.hour == hour && now.minute == minute`), which
            // dropped today's run entirely if the app wasn't running at
            // the target minute. Daily routines were silently skipped
            // whenever the user opened the app late, defeating the
            // "fire once immediately to catch schedules that came due
            // while the app was closed" intent in `startTimer`. New
            // behaviour: fire when `now` is past today's scheduled time
            // AND we haven't already run today.
            return passedScheduledTimeToday(hour: hour, minute: minute, now: now)
                && !ranInSameDay(lastRun: schedule.lastRunAt, now: now)
        case .weekdays(let hour, let minute):
            let weekday = Calendar.current.component(.weekday, from: now)
            // Skip Saturday (7) and Sunday (1). Calendar.weekday: 1=Sun, 7=Sat.
            guard weekday >= 2 && weekday <= 6 else { return false }
            // BUG FIX (bug-hunter): same catch-up semantics as .daily.
            return passedScheduledTimeToday(hour: hour, minute: minute, now: now)
                && !ranInSameDay(lastRun: schedule.lastRunAt, now: now)
        case .weekly(let weekday, let hour, let minute):
            // BUG FIX (2026-05-18 audit, HIGH-A): mirror the catch-up
            // semantics already in `.daily` and `.weekdays`. Previously
            // `.weekly` required an exact-minute match — if the app
            // wasn't running at the configured weekday + hour + minute,
            // the entire week's run was silently skipped (the user sees
            // no run, no error, and the next-run computation shows the
            // following week). Match against today's weekday + a
            // "passed scheduled time today" check + a once-per-week
            // de-dupe, so a user who opens the app late on the target
            // weekday still gets their scheduled run.
            let nowWeekday = Calendar.current.component(.weekday, from: now)
            guard nowWeekday == weekday else { return false }
            return passedScheduledTimeToday(hour: hour, minute: minute, now: now)
                && !ranInSameWeek(lastRun: schedule.lastRunAt, now: now, weekday: weekday)
        case .everyHours(let n):
            let interval = TimeInterval(max(1, n) * 3600)
            if let last = schedule.lastRunAt {
                return now.timeIntervalSince(last) >= interval
            }
            // Never run before — wait one full interval from createdAt
            // before firing the first time, so creating a schedule doesn't
            // immediately blast a run.
            return now.timeIntervalSince(schedule.createdAt) >= interval
        }
    }

    private func matchesNowMinute(hour: Int, minute: Int, lastRun: Date?, now: Date) -> Bool {
        let components = Calendar.current.dateComponents([.hour, .minute], from: now)
        return components.hour == hour && components.minute == minute
    }

    /// Returns true when `now` is at or after today's `hour:minute` in the
    /// user's local calendar. Used by `.daily` and `.weekdays` so a missed
    /// schedule (app wasn't running at the exact minute) still fires when
    /// the user next opens the app on the same day. The
    /// `ranInSameDay(lastRun:now:)` companion check prevents double-firing.
    private func passedScheduledTimeToday(hour: Int, minute: Int, now: Date) -> Bool {
        var components = Calendar.current.dateComponents([.year, .month, .day], from: now)
        components.hour = hour
        components.minute = minute
        components.second = 0
        // `Calendar.date(from:)` can return nil on DST gaps (the wall-clock
        // minute doesn't exist on that day) — treat that as "not due yet"
        // and let tomorrow's tick pick it up.
        guard let target = Calendar.current.date(from: components) else { return false }
        return now >= target
    }

    private func ranInSameDay(lastRun: Date?, now: Date) -> Bool {
        guard let last = lastRun else { return false }
        return Calendar.current.isDate(last, inSameDayAs: now)
    }

    /// True when the schedule has already fired this week for the target
    /// weekday. Used by `.weekly` to avoid double-firing in a single week
    /// while still supporting catch-up (HIGH-A). We test:
    ///   1. same calendar week as `now`, AND
    ///   2. last run's weekday matches the configured target weekday.
    /// The weekday match defends against weeks where the schedule's
    /// target weekday falls on a Sunday/Monday boundary (the calendar's
    /// `.weekOfYear` granularity can place those dates differently
    /// depending on first-weekday locale).
    private func ranInSameWeek(lastRun: Date?, now: Date, weekday: Int) -> Bool {
        guard let last = lastRun else { return false }
        let lastWeekday = Calendar.current.component(.weekday, from: last)
        guard lastWeekday == weekday else { return false }
        return Calendar.current.isDate(last, equalTo: now, toGranularity: .weekOfYear)
    }

    private func nextDaily(hour: Int, minute: Int, now: Date) -> Date? {
        var components = Calendar.current.dateComponents([.year, .month, .day], from: now)
        components.hour = hour
        components.minute = minute
        components.second = 0
        guard let candidate = Calendar.current.date(from: components) else { return nil }
        return candidate > now ? candidate : Calendar.current.date(byAdding: .day, value: 1, to: candidate)
    }

    // MARK: - Disk

    private func schedulesDirectory(for projectID: UUID) -> URL? {
        guard let workspace else { return nil }
        return projectStore.projectDirectory(for: projectID, in: workspace)
            .appendingPathComponent("schedules", isDirectory: true)
    }

    private func scheduleURL(_ schedule: RoutineSchedule) -> URL? {
        guard let dir = schedulesDirectory(for: schedule.projectID) else { return nil }
        return dir.appendingPathComponent("\(schedule.id.uuidString).json", isDirectory: false)
    }

    private func persist(_ schedule: RoutineSchedule) throws {
        guard let url = scheduleURL(schedule) else { return }
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let data = try encoder.encode(schedule)
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func loadFromDisk() {
        guard let workspace else { return }
        let projectsRoot = projectStore.rootDirectory(in: workspace)
        let fm = FileManager.default
        guard let projectDirs = try? fm.contentsOfDirectory(at: projectsRoot,
                                                            includingPropertiesForKeys: [.isDirectoryKey],
                                                            options: [.skipsHiddenFiles]) else {
            schedules = []
            return
        }
        var loaded: [RoutineSchedule] = []
        for projectDir in projectDirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: projectDir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let schedulesDir = projectDir.appendingPathComponent("schedules", isDirectory: true)
            guard fm.fileExists(atPath: schedulesDir.path) else { continue }
            guard let files = try? fm.contentsOfDirectory(at: schedulesDir,
                                                         includingPropertiesForKeys: nil,
                                                         options: [.skipsHiddenFiles]) else { continue }
            for file in files where file.pathExtension == "json" {
                // 2026-05-13 audit H4: previous `try?` swallowed both I/O
                // failures AND decode failures silently. A corrupt schedule
                // file (partial write, format drift across releases) would
                // simply disappear from the user's project — the user
                // reopens the app and their scheduled routine is gone with
                // no log entry. That looks like data loss but is actually a
                // recoverable parse failure. Surface the failure to the
                // log so the user (or a support session) can see WHY the
                // schedule vanished, and we still continue loading the
                // rest of the directory rather than aborting on one bad
                // entry. Matches the project guardrails anti-pattern #10 ("`try?` on
                // `JSONDecoder().decode(...)` for load paths that gate the
                // app's UI").
                do {
                    let data = try Data(contentsOf: file)
                    let schedule = try decoder.decode(RoutineSchedule.self, from: data)
                    loaded.append(schedule)
                } catch {
                    BiscuitsLog.storage.error(
                        "RoutineScheduler.loadFromDisk: failed to decode \(file.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)"
                    )
                }
            }
        }
        self.schedules = loaded.sorted { $0.createdAt < $1.createdAt }
    }
}
