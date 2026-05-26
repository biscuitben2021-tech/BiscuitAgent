// DaemonScheduler.swift — cron-style scheduler (Tier 4 substrate per
// tooladd4-22-4:16plan.md §"Cross-cutting infrastructure").
//
// Owned by the GUI process and/or the daemon process. One instance per
// process; handlers are in-memory and do NOT survive restart — the Tier 4
// consumers re-register their schedules from `InvestigationStore` at
// launch time.
//
// Three trigger kinds:
//   - oneShot(fireAt: Date)
//   - interval(every: TimeInterval)
//   - cron(expression: String)  — classic 5-field cron: min hour day-of-month month day-of-week
//
// Cron grammar supported:
//   - `*`           — any value
//   - `*/N`         — every N within the field range
//   - `a,b,c`       — list
//   - `a-b`         — inclusive range
//   - numeric value
// NOT supported: `@daily`/`@hourly` shortcuts, name months (JAN/FEB),
// L/W/# modifiers, seconds field.

import Foundation

/// Opaque handle returned by `schedule`. Use to `cancel`.
struct ScheduleID: Hashable, Codable {
    let value: String
    init(_ s: String = UUID().uuidString) { self.value = s }
}

enum ScheduleKind {
    case oneShot(fireAt: Date)
    case interval(every: TimeInterval)
    case cron(expression: String)
}

@MainActor
final class DaemonScheduler {
    private var slots: [ScheduleID: Slot] = [:]

    /// Schedule a handler. Returns a `ScheduleID` for later cancellation.
    /// The handler is captured `@Sendable` so it can cross actor boundaries
    /// when the timer fires.
    @discardableResult
    func schedule(kind: ScheduleKind,
                  owner: String,
                  handler: @Sendable @escaping () async -> Void) -> ScheduleID {
        let id = ScheduleID()
        let slot = Slot(id: id, kind: kind, owner: owner, handler: handler,
                        scheduler: self)
        slots[id] = slot
        slot.scheduleNext()
        if let next = slot.nextFireAt {
            BiscuitsLog.autonomous.info(
                "Schedule \(id.value, privacy: .public) (owner=\(owner, privacy: .public)) next fire at \(next.description, privacy: .public)"
            )
        }
        return id
    }

    func cancel(_ id: ScheduleID) {
        slots[id]?.cancel()
        slots.removeValue(forKey: id)
    }

    /// Cancel every schedule belonging to a given owner. Useful when a
    /// Tier 4 job is cancelled and we want to sweep its recurring slots.
    func cancelAll(ownedBy owner: String) {
        // BUG FIX: mutating `slots` while iterating its sequence is undefined
        // behavior — Dictionary iteration invalidates on insert/remove. Snapshot
        // the matching ids first, then drop them in a second pass. Without this
        // a cancel-all on a heavily-populated owner can skip slots or trap in
        // debug.
        let victims = slots.compactMap { (id, slot) in slot.owner == owner ? id : nil }
        for id in victims {
            slots[id]?.cancel()
            slots.removeValue(forKey: id)
        }
    }

    // MARK: - Slot

    fileprivate func slotDidFire(_ id: ScheduleID) {
        // oneShot slots remove themselves after firing; recurring slots
        // re-enqueue. The slot itself manages that state.
        if let s = slots[id], s.isDone {
            slots.removeValue(forKey: id)
        }
    }

    // MARK: - Concurrency
    // `Slot` is fully `@MainActor`-isolated — every method (scheduleNext,
    // cancel, fire) and every stored property is reachable only from the
    // main actor. `DispatchQueue.global().asyncAfter` delivers the timer
    // tick on the global queue, so the `DispatchWorkItem` body hops back
    // to the main actor via `Task { @MainActor in self?.fire() }` before
    // touching any Slot state. That makes the synchronization
    // compile-time-enforced rather than relying on access-pattern
    // convention, which is what the open-issue audit was flagging.
    @MainActor
    fileprivate final class Slot {
        let id: ScheduleID
        let kind: ScheduleKind
        let owner: String
        let handler: @Sendable () async -> Void
        weak var scheduler: DaemonScheduler?

        private(set) var nextFireAt: Date?
        private(set) var isDone: Bool = false
        private var dispatchItem: DispatchWorkItem?

        init(id: ScheduleID, kind: ScheduleKind, owner: String,
             handler: @Sendable @escaping () async -> Void,
             scheduler: DaemonScheduler) {
            self.id = id
            self.kind = kind
            self.owner = owner
            self.handler = handler
            self.scheduler = scheduler
        }

        func scheduleNext() {
            let now = Date()
            let fireAt: Date?
            switch kind {
            case .oneShot(let at):
                fireAt = at > now ? at : now
            case .interval(let every):
                fireAt = now.addingTimeInterval(max(0.1, every))
            case .cron(let expr):
                fireAt = CronParser.nextFire(expression: expr, after: now)
            }
            guard let at = fireAt else {
                isDone = true
                return
            }
            nextFireAt = at
            let delay = max(0, at.timeIntervalSinceNow)
            // `DispatchQueue.global().asyncAfter` delivers the timer tick
            // on the global concurrent queue — outside the main actor.
            // Hop back to the main actor before doing any Slot work so
            // every read/write of Slot state happens on the main actor.
            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in self?.fire() }
            }
            dispatchItem = item
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: item)
        }

        func cancel() {
            dispatchItem?.cancel()
            isDone = true
        }

        private func fire() {
            if isDone { return }
            let h = handler
            Task { await h() }
            switch kind {
            case .oneShot:
                isDone = true
                scheduler?.slotDidFire(self.id)
            case .interval, .cron:
                scheduleNext()
            }
        }
    }
}

// MARK: - Cron parser

/// Minimal 5-field cron parser used by `DaemonScheduler.cron`. Public so
/// Tier 4 tool providers can sanity-check expressions at launch time
/// without waiting for the first fire attempt.
enum CronParser {

    /// Maximum days in each month (non-leap). Used to reject unsatisfiable
    /// day-of-month + month combos at parse time.
    private static let maxDaysInMonth: [Int: Int] = [
        1: 31, 2: 29, 3: 31, 4: 30, 5: 31, 6: 30,
        7: 31, 8: 31, 9: 30, 10: 31, 11: 30, 12: 31,
    ]

    /// Return the next fire date strictly after `after`, or nil on parse error
    /// or unsatisfiable expression.
    static func nextFire(expression: String, after: Date) -> Date? {
        guard let spec = parse(expression: expression) else { return nil }

        // Reject unsatisfiable day-of-month + month combos up front so we
        // don't burn ~2M Calendar iterations on expressions like "0 0 31 2 *"
        // (Feb 31 does not exist). Check: at least one requested month must
        // have a day count >= at least one requested day-of-month.
        let satisfiable = spec.months.contains { month in
            let maxDay = maxDaysInMonth[month] ?? 31
            return spec.daysOfMonth.contains { $0 <= maxDay }
        }
        guard satisfiable else { return nil }

        // Search forward minute-by-minute up to 4 years. 4y × 365d × 1440m
        // = 2.1M candidates worst case — trivial.
        let cal = Calendar(identifier: .gregorian)
        var comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: after)
        comps.second = 0
        let baseline = cal.date(from: comps) ?? after
        var candidate = baseline.addingTimeInterval(60)
        let limit = candidate.addingTimeInterval(Double(4 * 365 * 86400))
        while candidate < limit {
            let comps = cal.dateComponents([.minute, .hour, .day, .month, .weekday], from: candidate)
            if let m = comps.minute, spec.minutes.contains(m),
               let h = comps.hour, spec.hours.contains(h),
               let d = comps.day, spec.daysOfMonth.contains(d),
               let mo = comps.month, spec.months.contains(mo),
               let w = comps.weekday, spec.daysOfWeek.contains(Self.normalizeWeekday(w)) {
                return candidate
            }
            candidate = candidate.addingTimeInterval(60)
        }
        return nil
    }

    /// Cron weekdays are 0–6 with 0=Sunday; `Calendar.weekday` returns 1–7
    /// with 1=Sunday. Normalize to the cron convention.
    static func normalizeWeekday(_ calendarWeekday: Int) -> Int {
        (calendarWeekday - 1) % 7
    }

    struct Spec {
        let minutes: Set<Int>     // 0–59
        let hours: Set<Int>       // 0–23
        let daysOfMonth: Set<Int> // 1–31
        let months: Set<Int>      // 1–12
        let daysOfWeek: Set<Int>  // 0–6 (Sunday==0)
    }

    static func parse(expression: String) -> Spec? {
        let fields = expression.split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard fields.count == 5 else { return nil }
        guard let min = parseField(fields[0], min: 0, max: 59),
              let hour = parseField(fields[1], min: 0, max: 23),
              let dom = parseField(fields[2], min: 1, max: 31),
              let mon = parseField(fields[3], min: 1, max: 12),
              let dow = parseField(fields[4], min: 0, max: 6) else { return nil }
        return Spec(minutes: min, hours: hour, daysOfMonth: dom,
                    months: mon, daysOfWeek: dow)
    }

    static func parseField(_ raw: String, min minVal: Int, max maxVal: Int) -> Set<Int>? {
        // Support comma-separated list, each term may be: *, */N, a-b, a.
        let range = Set(minVal...maxVal)
        var out = Set<Int>()
        for part in raw.split(separator: ",") {
            let term = String(part).trimmingCharacters(in: .whitespaces)
            if term.isEmpty { return nil }
            if term == "*" {
                out.formUnion(range); continue
            }
            // Step: */N or a-b/N
            if let slashIdx = term.firstIndex(of: "/") {
                let lhs = String(term[..<slashIdx])
                let rhs = String(term[term.index(after: slashIdx)...])
                guard let step = Int(rhs), step > 0 else { return nil }
                let baseRange: [Int]
                if lhs == "*" {
                    baseRange = Array(range).sorted()
                } else if let dash = lhs.firstIndex(of: "-") {
                    let a = String(lhs[..<dash])
                    let b = String(lhs[lhs.index(after: dash)...])
                    guard let aI = Int(a), let bI = Int(b),
                          aI <= bI, aI >= minVal, bI <= maxVal else { return nil }
                    baseRange = Array(aI...bI)
                } else if let aI = Int(lhs), aI >= minVal, aI <= maxVal {
                    baseRange = Array(aI...maxVal)
                } else {
                    return nil
                }
                for (i, v) in baseRange.enumerated() where i % step == 0 {
                    out.insert(v)
                }
                continue
            }
            // Range: a-b
            if let dash = term.firstIndex(of: "-") {
                let a = String(term[..<dash])
                let b = String(term[term.index(after: dash)...])
                guard let aI = Int(a), let bI = Int(b),
                      aI <= bI, aI >= minVal, bI <= maxVal else { return nil }
                for v in aI...bI { out.insert(v) }
                continue
            }
            // Single numeric
            if let v = Int(term), v >= minVal, v <= maxVal {
                out.insert(v)
                continue
            }
            return nil
        }
        return out.isEmpty ? nil : out
    }
}
