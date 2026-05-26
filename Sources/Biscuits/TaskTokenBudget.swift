import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Task Complexity

/// Task-budget complexity buckets. Distinct from `RequestComplexity`, which is a
/// 3-tier system used purely for system-prompt sizing. This one carries an
/// 8-bucket per-task token budget so a runaway "trivial" Q&A can't accidentally
/// burn the same allowance as a "project" full-stack build.
///
/// The token caps mirror the `TASK_TOKEN_LIMITS_NORMAL` table from the spec
/// and are intentionally hard-coded so the budget surface is the same on every
/// install. Override at runtime by mutating `TaskTokenBudget.taskLimits`.
enum TaskComplexity: String, CaseIterable, Codable {
    case trivial    // Q&A with context
    case easy       // Script, single component, quick automation
    case medium     // Multi-file edit, blog + research, analysis
    case hard       // Full API, debug session, component + tests
    case complex    // Multi-feature build, codebase refactor
    case project    // Full-stack app, migration, agent workflow
    case research   // Deep research, 10+ pages, comparison
    case devops     // CI/CD pipeline, multi-service Docker

    /// Human-readable label for logs / UI.
    var displayName: String {
        switch self {
        case .trivial:  return "Trivial"
        case .easy:     return "Easy"
        case .medium:   return "Medium"
        case .hard:     return "Hard"
        case .complex:  return "Complex"
        case .project:  return "Project"
        case .research: return "Research"
        case .devops:   return "DevOps"
        }
    }
}

// MARK: - Token Budget Decision

enum TaskTokenDecision: Equatable {
    case ok
    /// The current task has already burned its per-task allowance. The agent
    /// should stop the loop and surface the cap to the user.
    case taskExceeded(complexity: TaskComplexity, used: Int, limit: Int)
    /// The rolling monthly token total is at or above the configured cap. No
    /// more model calls until the user raises the cap or the month rolls over.
    case monthlyExceeded(used: Int, limit: Int)
}

// MARK: - Persisted Monthly Counter

/// On-disk state for the rolling monthly token counter. Auto-resets when the
/// calendar month changes so a new month starts with a fresh budget.
private struct MonthlyTokenLedger: Codable, Equatable {
    var year: Int
    var month: Int
    var tokensUsed: Int

    static let empty = MonthlyTokenLedger(year: 0, month: 0, tokensUsed: 0)
}

// MARK: - Task Token Budget

/// Token-based sibling to `CostGovernor`. Where `CostGovernor` enforces dollar
/// caps per conversation/day/month, this enforces *token* caps per task and per
/// month. The two governors are independent — the chat path runs both preflight
/// checks before each model call and either one can pause the loop.
///
/// **Per-task scope.** A "task" is one user-initiated unit of work. For a normal
/// chat send, the task spans the whole `AssistantService.send(...)` call (which
/// can loop through many tools internally). For autonomous mode, the loop calls
/// `beginTask` once per subtask. Sub-agents have their own internal cap so they
/// skip this governor entirely.
///
/// **Monthly scope.** Every recorded token bumps a calendar-month counter
/// persisted to `BiscuitsStorage/v2/monthly_token_usage.json`. When the calendar
/// month rolls over, the next `recordUsage` call detects the mismatch and resets
/// the counter to zero before adding.
@MainActor
final class TaskTokenBudget: ObservableObject {

    // MARK: - Constants (matches the spec exactly)

    /// Per-task token allowances. Edit at runtime via `taskLimits` if needed.
    static let defaultTaskLimits: [TaskComplexity: Int] = [
        .trivial:          0,
        .easy:             0,
        .medium:           0,
        .hard:             0,
        .complex:          0,
        .project:          0,
        .research:         0,
        .devops:           0,
    ]

    /// Default monthly token cap. 0 = unlimited.
    static let defaultMonthlyLimit: Int = 0

    // MARK: - Configurable State

    /// Per-task token limits. Mutable so a future settings UI can override.
    var taskLimits: [TaskComplexity: Int] = TaskTokenBudget.defaultTaskLimits
    /// Monthly token cap. 0 = unlimited.
    var monthlyLimit: Int = TaskTokenBudget.defaultMonthlyLimit

    // MARK: - Published Live State

    /// Token total accumulated by the active task scope. Reset by `beginTask`.
    @Published private(set) var tokensThisTask: Int = 0
    /// The complexity bucket the active task is being budgeted against.
    @Published private(set) var activeComplexity: TaskComplexity?
    /// Token total spent in the current calendar month, hydrated from disk on init.
    @Published private(set) var tokensThisMonth: Int = 0

    // MARK: - Persistence

    private let ledgerURL: URL
    private var ledger: MonthlyTokenLedger = .empty

    init(baseDirectory: URL = BiscuitsStorage.directory(named: "v2")) {
        self.ledgerURL = baseDirectory.appendingPathComponent("monthly_token_usage.json")
        loadLedger()
        rolloverIfNeeded()
        self.tokensThisMonth = ledger.tokensUsed
    }

    // MARK: - Task Scope

    /// Start a new task scope with the given complexity. Resets the per-task
    /// counter. Called by `AssistantService.send(...)` at the top of each user
    /// turn and by `AutonomousAgentLoop.executeTask(...)` at the top of each
    /// subtask.
    func beginTask(complexity: TaskComplexity) {
        activeComplexity = complexity
        tokensThisTask = 0
    }

    /// Clear the active task scope. Called from the `defer` block at the end of
    /// `AssistantService.send(...)` so the streaming pill stops showing a stale
    /// per-task count between turns.
    func endTask() {
        activeComplexity = nil
        tokensThisTask = 0
    }

    /// Token cap for the active task, or nil when no task is active. Returns 0
    /// when the bucket is missing from `taskLimits` (treat as no cap).
    var currentTaskLimit: Int? {
        guard let c = activeComplexity else { return nil }
        return taskLimits[c]
    }

    // MARK: - Pre-flight

    /// Decide whether the next model call may proceed. Called by
    /// `AssistantService.send(...)` once per loop iteration before the model
    /// round-trip, identical pattern to `CostGovernor.preflightCheck`.
    ///
    /// Returns `.ok` when both the active task allowance and the monthly cap
    /// are still under their limits. Returns `.taskExceeded` first if the
    /// per-task budget has been hit (so the chat banner can name the bucket),
    /// otherwise `.monthlyExceeded` when the rolling monthly total has caught
    /// up to `monthlyLimit`.
    func preflightCheck() -> TaskTokenDecision {
        rolloverIfNeeded()

        if let complexity = activeComplexity, let limit = taskLimits[complexity], limit > 0,
           tokensThisTask >= limit {
            return .taskExceeded(complexity: complexity, used: tokensThisTask, limit: limit)
        }
        if monthlyLimit > 0 && tokensThisMonth >= monthlyLimit {
            return .monthlyExceeded(used: tokensThisMonth, limit: monthlyLimit)
        }
        return .ok
    }

    // MARK: - Recording Usage

    /// Record one model call's billed token total against both the active task
    /// scope and the rolling monthly counter. Called by `AssistantService` after
    /// every successful model round-trip, with the same `inputTokens +
    /// outputTokens` total that bumps `sessionTokenTotal`.
    func recordUsage(tokens: Int) {
        guard tokens > 0 else { return }
        rolloverIfNeeded()
        tokensThisTask += tokens
        ledger.tokensUsed += tokens
        tokensThisMonth = ledger.tokensUsed
        saveLedger()
    }

    /// Drop the rolling monthly counter back to zero. Used by the budget
    /// dashboard's "Reset" affordance and by tests.
    func resetMonthlyCounter() {
        let now = currentYearMonth()
        ledger = MonthlyTokenLedger(year: now.year, month: now.month, tokensUsed: 0)
        tokensThisMonth = 0
        saveLedger()
    }

    // MARK: - Classification

    /// Heuristic classifier mapping a user message to a `TaskComplexity` bucket.
    /// Mirrors the regex/keyword approach used by `AssistantService.classify`
    /// — calling an LLM to classify would cost more than the savings on the
    /// trivial bucket, and false negatives are recoverable since the cap is
    /// per-task, not global.
    ///
    /// Priority order matches "most specific keyword wins":
    /// `devops` → `research` → `project` → `complex` → `hard` → `medium` →
    /// `easy` → `trivial`.
    static func classify(message: String, autonomousMode: Bool = false) -> TaskComplexity {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .easy }
        let lower = trimmed.lowercased()
        let wordCount = trimmed.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count

        // 1. DevOps signals (most specific so they short-circuit before the
        // generic "build" / "deploy" verbs land in lower buckets).
        let devopsMarkers = [
            "ci/cd", "ci / cd", "cicd", "github actions", "gitlab ci", "circleci",
            "jenkins", "pipeline", "dockerfile", "docker compose", "docker-compose",
            "kubernetes", "k8s", "helm chart", "terraform", "ansible", "deploy to",
            "deploy ", "deployment", "infrastructure as code", "iac"
        ]
        if devopsMarkers.contains(where: { lower.contains($0) }) { return .devops }

        // 2. Research signals — long-form synthesis, comparisons, deep dives.
        let researchMarkers = [
            "deep research", "deep dive", "literature review", "compare ",
            "comparison of", "survey of", "investigate", "research the",
            "10+ pages", "ten pages", "long-form", "long form", "white paper",
            "whitepaper"
        ]
        if researchMarkers.contains(where: { lower.contains($0) }) { return .research }

        // 3. Project signals — full apps, migrations, end-to-end builds.
        let projectMarkers = [
            "full-stack", "full stack", "fullstack", "build an app", "build a app",
            "build a full", "create an app", "create a app", "migrate ",
            "migration", "rewrite the codebase", "rewrite the project",
            "agent workflow", "from scratch"
        ]
        if projectMarkers.contains(where: { lower.contains($0) }) { return .project }

        // 4. Complex signals — multi-feature builds, refactors.
        let complexMarkers = [
            "refactor", "refactoring", "multi-feature", "multiple features",
            "redesign the", "rewrite this", "overhaul"
        ]
        if complexMarkers.contains(where: { lower.contains($0) }) { return .complex }

        // 5. Hard signals — APIs, debug sessions, component + tests.
        let hardMarkers = [
            "full api", "api endpoint", "rest api", "graphql", "debug session",
            "debug this", "fix this bug", "with tests", "and tests",
            "end-to-end", "end to end"
        ]
        if hardMarkers.contains(where: { lower.contains($0) }) { return .hard }

        // 6. Medium signals — multi-file edits, blog posts, analysis.
        let mediumMarkers = [
            "multi-file", "multiple files", "across files", "blog post",
            "write a blog", "analyze ", "analysis of", "summary of",
            "write a report", "review the"
        ]
        if mediumMarkers.contains(where: { lower.contains($0) }) { return .medium }

        // 7. Easy signals — scripts, single components, quick automation.
        let easyMarkers = [
            "script", "single component", "single function", "write a function",
            "write a class", "automation", "automate ", "small ", "quick "
        ]
        if easyMarkers.contains(where: { lower.contains($0) }) { return .easy }

        // 8. Trivial — short, no signals, no autonomous mode.
        if !autonomousMode && wordCount <= 8 { return .trivial }

        // Default fallback. Autonomous mode bumps unknown turns to .complex
        // since they almost always involve multi-step planning.
        return autonomousMode ? .complex : .medium
    }

    // MARK: - Persistence

    private func loadLedger() {
        guard let data = try? Data(contentsOf: ledgerURL),
              let decoded = try? BiscuitsStorage.makeDecoder().decode(MonthlyTokenLedger.self, from: data) else {
            return
        }
        self.ledger = decoded
    }

    private func saveLedger() {
        do {
            let data = try BiscuitsStorage.makeEncoder(prettyPrinted: false).encode(ledger)
            do {
                let oldMask = umask(0o077)
                defer { umask(oldMask) }
                try data.write(to: ledgerURL, options: .atomic)
            }
            try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: ledgerURL.path)
        } catch {
            BiscuitsLog.storage.error("TaskTokenBudget: failed to save monthly ledger: \(error.localizedDescription)")
        }
    }

    /// If the persisted ledger is from an earlier calendar month, reset the
    /// counter to zero so the new month starts fresh. Called from init,
    /// preflight, and recordUsage so we never miss a rollover.
    private func rolloverIfNeeded() {
        let now = currentYearMonth()
        if ledger.year != now.year || ledger.month != now.month {
            ledger = MonthlyTokenLedger(year: now.year, month: now.month, tokensUsed: 0)
            tokensThisMonth = 0
            saveLedger()
        }
    }

    private func currentYearMonth() -> (year: Int, month: Int) {
        let components = Calendar.current.dateComponents([.year, .month], from: Date())
        return (components.year ?? 0, components.month ?? 0)
    }
}
