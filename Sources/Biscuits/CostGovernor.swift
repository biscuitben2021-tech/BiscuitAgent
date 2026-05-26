import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Pricing Models

/// Per-million-token prices for one (provider, model) pair. All values are USD per
/// 1,000,000 tokens. Caching prices apply only to providers that bill cached tokens
/// at a different rate (Anthropic, OpenAI). Where a price is unknown the field is nil
/// and the governor falls back to `inputPerMTok` for cache lookups.
struct ModelPricing: Codable, Equatable {
    let provider: String
    let model: String
    let inputPerMTok: Double
    let outputPerMTok: Double
    /// Cache-hit input tokens. Anthropic prompt cache reads bill at ~10% of normal input.
    var cacheReadPerMTok: Double?
    /// Cache-write input tokens. Anthropic bills writes at 1.25× normal input.
    var cacheWritePerMTok: Double?
}

/// On-disk schema for the bundled pricing table. The `version` field lets a future
/// remote-fetched pricing file invalidate older clients if the schema changes.
struct PricingTable: Codable, Equatable {
    var version: Int
    var updatedAt: Date
    var models: [ModelPricing]
}

// MARK: - Budget Exceeded Action

enum BudgetExceededAction: String, Codable, CaseIterable, Identifiable {
    case warn
    case pause
    case block

    var id: String { rawValue }

    var title: String {
        switch self {
        case .warn:  return "Warn only"
        case .pause: return "Pause and ask"
        case .block: return "Block requests"
        }
    }

    var description: String {
        switch self {
        case .warn:  return "Show a banner but never stop the agent."
        case .pause: return "Stop the autonomous loop and ask before continuing."
        case .block: return "Refuse the request before it goes to the model."
        }
    }
}

// MARK: - Ledger Entry

/// One billable model call. The ledger is a flat append-only JSON file persisted
/// to BiscuitsStorage so the budget dashboard can compute month-to-date breakdowns
/// across app restarts.
struct CostLedgerEntry: Codable, Identifiable, Equatable {
    let id: UUID
    let timestamp: Date
    let conversationID: UUID?
    let messageID: UUID?
    let provider: String
    let model: String
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadTokens: Int
    let cacheCreationTokens: Int
    let costUSD: Double

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        conversationID: UUID?,
        messageID: UUID?,
        provider: String,
        model: String,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheCreationTokens: Int,
        costUSD: Double
    ) {
        self.id = id
        self.timestamp = timestamp
        self.conversationID = conversationID
        self.messageID = messageID
        self.provider = provider
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.costUSD = costUSD
    }
}

// MARK: - Budget Decision

enum CostGovernorError: LocalizedError {
    case budgetExceeded(scope: String, current: Double, limit: Double)
    case paused(scope: String, current: Double, limit: Double)

    var errorDescription: String? {
        switch self {
        case .budgetExceeded(let scope, let current, let limit):
            return String(format: "Budget exceeded — %@ spend $%.4f of $%.4f cap. Raise the cap in Settings or start a new conversation.", scope, current, limit)
        case .paused(let scope, let current, let limit):
            return String(format: "Budget paused — %@ spend hit $%.4f of $%.4f cap. Resume to keep going.", scope, current, limit)
        }
    }
}

/// Result of a pre-flight budget check. Compared against the configured action mode
/// to decide whether to proceed, warn, pause, or hard-block.
enum BudgetDecision: Equatable {
    case ok
    case warn(scope: String, current: Double, limit: Double)
    case pause(scope: String, current: Double, limit: Double)
    case block(scope: String, current: Double, limit: Double)

    var isBlocking: Bool {
        switch self {
        case .ok, .warn:        return false
        case .pause, .block:    return true
        }
    }
}

// MARK: - Cost Governor

/// Tracks token usage and dollar cost per conversation, day, and month across every
/// configured provider. Wired into `AssistantService.send` so a runaway autonomous
/// loop can be paused or blocked before the user discovers a $5 surprise.
@MainActor
final class CostGovernor: ObservableObject {

    // MARK: - Published State

    /// Cost in USD attributed to the most recent assistant turn (one `send()` call).
    /// Reset on each new turn.
    @Published private(set) var costThisTurn: Double = 0
    /// Cost in USD attributed to the active conversation. Reset via `resetConversation`.
    @Published private(set) var costThisConversation: Double = 0
    /// Cost in USD attributed to today (since local midnight).
    @Published private(set) var costToday: Double = 0
    /// Cost in USD attributed to the current calendar month.
    @Published private(set) var costThisMonth: Double = 0
    /// Whether a `.pause` decision is currently in force on the active conversation.
    /// Used by the autonomous loop to surface a "Resume anyway?" prompt.
    @Published private(set) var pausedConversationID: UUID?

    // MARK: - Streaming Cost Estimator State

    /// Live cost tracker for streaming responses. Updated as tokens stream in
    /// so the UI can show real-time cost accrual.
    @Published var streamingProjection: CostProjection?
    @Published var streamingTokensSoFar: Int = 0

    // MARK: - Pricing

    /// In-memory pricing table. Loaded from a Swift-literal default at init, then
    /// optionally overlaid with a user-cached file at `BiscuitsStorage/v2/pricing.json`
    /// (so a future remote refresh can update prices without a new app version).
    @Published private(set) var pricing: PricingTable

    // MARK: - Persistence

    private let ledgerURL: URL
    private let pricingOverrideURL: URL
    private var ledger: [CostLedgerEntry] = []
    private let ledgerCap = 5000  // rolling window — older entries dropped on save
    private var conversationTotals: [UUID: Double] = [:]
    /// Cumulative cost per conversation that was trimmed from the ledger.
    /// Added back into `conversationTotals` during `recomputeAggregates`
    /// so per-conversation budget enforcement survives ledger cap trims.
    private var trimmedConversationCosts: [UUID: Double] = [:]
    /// Conversations the user explicitly approved past their budget. Cleared on reset.
    /// Keyed by (conversationID, scope) so overriding a per-conversation cap
    /// does not auto-silence subsequent daily/monthly cap trips.
    private var acknowledgedOverrides: [UUID: Set<String>] = [:]
    /// Start-of-day / start-of-month for the current aggregate counters. If the
    /// clock advances past these while the app is open (common for autonomous
    /// loops running overnight), the counters must be rolled over. Prior code
    /// only ever re-computed at init or on `resetConversation`, so daily/monthly
    /// budget caps read stale values across the midnight boundary.
    private var aggregateDayStart: Date = Date.distantPast
    private var aggregateMonthStart: Date = Date.distantPast

    private weak var settingsStore: BiscuitsSettingsStore?

    init(
        settingsStore: BiscuitsSettingsStore? = nil,
        baseDirectory: URL = BiscuitsStorage.directory(named: "v2")
    ) {
        self.ledgerURL = baseDirectory.appendingPathComponent("cost_ledger.json")
        self.pricingOverrideURL = baseDirectory.appendingPathComponent("pricing.json")
        self.settingsStore = settingsStore
        // Load default pricing first; let any on-disk override replace it.
        self.pricing = Self.defaultPricing()
        loadPricingOverrideIfPresent()
        loadLedger()
        recomputeAggregates()
    }

    /// Inject the settings store after init when the governor was built before settings.
    func attach(settingsStore: BiscuitsSettingsStore) {
        self.settingsStore = settingsStore
    }

    // MARK: - Pre-flight Budget Check

    /// Decide whether the next model call may proceed. Called by `AssistantService.send`
    /// before each loop iteration. Returns `.ok` when the conversation is within all
    /// configured caps, otherwise returns the most severe violation found.
    ///
    /// `acknowledged` short-circuits a paused conversation once the user has clicked
    /// "Resume anyway" — without this every loop iteration after the prompt would
    /// re-trigger the same pause and the autonomous loop would deadlock.
    func preflightCheck(conversationID: UUID) -> BudgetDecision {
        guard let settings = settingsStore?.settings else { return .ok }
        let mode = settings.onBudgetExceeded
        // Before reading day/month aggregates, roll them over if the clock
        // has crossed midnight or a month boundary since we last computed.
        rolloverAggregatesIfNeeded()

        // Conversation cap
        if settings.perConversationBudgetUSD > 0 {
            let spent = costForConversation(conversationID)
            if spent >= settings.perConversationBudgetUSD {
                return decisionFor(
                    scope: "this conversation",
                    current: spent,
                    limit: settings.perConversationBudgetUSD,
                    mode: mode,
                    conversationID: conversationID
                )
            }
        }
        // Daily cap
        if settings.dailyBudgetUSD > 0 && costToday >= settings.dailyBudgetUSD {
            return decisionFor(
                scope: "today",
                current: costToday,
                limit: settings.dailyBudgetUSD,
                mode: mode,
                conversationID: conversationID
            )
        }
        // Monthly cap
        if settings.monthlyBudgetUSD > 0 && costThisMonth >= settings.monthlyBudgetUSD {
            return decisionFor(
                scope: "this month",
                current: costThisMonth,
                limit: settings.monthlyBudgetUSD,
                mode: mode,
                conversationID: conversationID
            )
        }
        return .ok
    }

    private func decisionFor(
        scope: String,
        current: Double,
        limit: Double,
        mode: BudgetExceededAction,
        conversationID: UUID
    ) -> BudgetDecision {
        // Once the user has resumed past a pause for THIS scope, treat
        // subsequent violations of the SAME scope as `.warn` so we don't
        // bounce on every iteration. Different scopes still fire independently.
        if acknowledgedOverrides[conversationID]?.contains(scope) == true {
            return .warn(scope: scope, current: current, limit: limit)
        }
        switch mode {
        case .warn:  return .warn(scope: scope, current: current, limit: limit)
        case .pause:
            pausedConversationID = conversationID
            return .pause(scope: scope, current: current, limit: limit)
        case .block: return .block(scope: scope, current: current, limit: limit)
        }
    }

    /// Called when the user clicks "Resume anyway?" on a paused conversation.
    /// Records the override for the specific scope that tripped, so subsequent
    /// preflight checks for that scope degrade to `.warn` while other scopes
    /// (daily, monthly) can still fire independently.
    func acknowledgeOverride(conversationID: UUID, scope: String = "this conversation") {
        acknowledgedOverrides[conversationID, default: []].insert(scope)
        if pausedConversationID == conversationID {
            pausedConversationID = nil
        }
    }

    /// Forget the override for a conversation. Called when the user starts a new
    /// turn after a budget cap was raised, so a fresh pause can fire on a new violation.
    func clearOverride(conversationID: UUID) {
        acknowledgedOverrides.removeValue(forKey: conversationID)
        if pausedConversationID == conversationID {
            pausedConversationID = nil
        }
    }

    // MARK: - Recording Usage

    /// Mark the start of a new turn so the per-turn counter resets.
    func beginTurn() {
        costThisTurn = 0
    }

    /// Look up pricing for a (provider, model) pair. Falls back to the closest
    /// model in the same family by prefix match if the exact model isn't listed.
    func pricing(for provider: String, model: String) -> ModelPricing? {
        let normalizedProvider = provider.lowercased()
        let normalizedModel = model.lowercased()
        // Exact match first
        if let exact = pricing.models.first(where: {
            $0.provider.lowercased() == normalizedProvider && $0.model.lowercased() == normalizedModel
        }) {
            return exact
        }
        // Prefix match within the same provider — picks "claude-sonnet-4" over
        // "claude-sonnet" when the user has set "claude-sonnet-4-20250514".
        let candidates = pricing.models
            .filter { $0.provider.lowercased() == normalizedProvider }
            .sorted { $0.model.count > $1.model.count }
        for candidate in candidates {
            let candidateLower = candidate.model.lowercased()
            if normalizedModel.contains(candidateLower) {
                return candidate
            }
        }
        return nil
    }

    /// Estimate the cost of one assistant turn given token counts. Returns 0 if no
    /// pricing is known for the provider/model — the agent still works, but the
    /// budget dashboard simply doesn't see the spend.
    func estimateCost(
        provider: String,
        model: String,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheCreationTokens: Int
    ) -> Double {
        guard let p = pricing(for: provider, model: model) else { return 0 }
        // Provider-aware input normalization:
        // - Anthropic reports `input_tokens` as the NON-cached portion;
        //   cache read/creation tokens are separate, non-overlapping counters.
        //   Subtracting them from inputTokens would floor to 0, under-billing.
        // - OpenAI reports `prompt_tokens` as the TOTAL input; `cached_tokens`
        //   is a subset that was a cache hit, so subtraction is correct.
        let providerLower = provider.lowercased()
        let providerReportsNonCachedInput = providerLower.contains("anthropic")
            || providerLower.contains("deepseek")
            || providerLower.contains("google")
        let regularInput: Int
        if providerReportsNonCachedInput {
            regularInput = inputTokens
        } else {
            regularInput = max(0, inputTokens - cacheReadTokens - cacheCreationTokens)
        }
        let cacheReadRate = p.cacheReadPerMTok ?? p.inputPerMTok
        let cacheWriteRate = p.cacheWritePerMTok ?? p.inputPerMTok
        let cost = (Double(regularInput) * p.inputPerMTok
                  + Double(cacheReadTokens) * cacheReadRate
                  + Double(cacheCreationTokens) * cacheWriteRate
                  + Double(outputTokens) * p.outputPerMTok) / 1_000_000.0
        return cost
    }

    /// Record one billable assistant turn into the ledger and bump every counter.
    /// Called by `AssistantService` after each successful model call.
    func recordUsage(
        provider: String,
        model: String,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int = 0,
        cacheCreationTokens: Int = 0,
        conversationID: UUID?,
        messageID: UUID?
    ) {
        let cost = estimateCost(
            provider: provider, model: model,
            inputTokens: inputTokens, outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens, cacheCreationTokens: cacheCreationTokens
        )
        let entry = CostLedgerEntry(
            conversationID: conversationID,
            messageID: messageID,
            provider: provider,
            model: model,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheCreationTokens: cacheCreationTokens,
            costUSD: cost
        )
        // BUG FIX (audit 15, HIGH): roll over BEFORE appending the new entry.
        // The previous order was (1) append entry, (2) rollover — which calls
        // `recomputeAggregates()` and iterates the WHOLE ledger (INCLUDING
        // the just-appended entry) to reset `costToday`/`costThisMonth` —
        // then (3) `costToday += cost` / `costThisMonth += cost`. On the
        // first `recordUsage` call after midnight, the new entry contributed
        // its cost twice and tripped the daily/monthly budget caps by exactly
        // one turn's cost. Self-corrected on the next aggregate recompute,
        // but any autonomous loop crossing midnight hit a spurious cap-trip
        // at the wrong moment. Rolling over first means recompute sees only
        // pre-existing entries and the `+=` below is the single correct update.
        rolloverAggregatesIfNeeded()
        ledger.append(entry)
        if ledger.count > ledgerCap {
            let trimCount = ledger.count - ledgerCap
            // Accumulate trimmed entries' per-conversation cost so
            // recomputeAggregates can restore them. Without this,
            // conversationTotals silently shrinks on recompute and
            // per-conversation budget caps weaken.
            for i in 0..<trimCount {
                if let cid = ledger[i].conversationID {
                    trimmedConversationCosts[cid, default: 0] += ledger[i].costUSD
                }
            }
            ledger.removeFirst(trimCount)
        }
        // Incremental aggregate updates so the UI updates without a full rescan.
        costThisTurn += cost
        if let cid = conversationID {
            conversationTotals[cid, default: 0] += cost
            costThisConversation = conversationTotals[cid] ?? 0
        }
        costToday += cost
        costThisMonth += cost
        saveLedger()
    }

    /// Switch the published "this conversation" total to a different conversation.
    /// Called when the user opens a different chat from the sidebar.
    func switchActiveConversation(_ conversationID: UUID?) {
        guard let cid = conversationID else {
            costThisConversation = 0
            return
        }
        costThisConversation = conversationTotals[cid] ?? 0
    }

    /// Drop all spend attributed to a conversation. Called when the user deletes one.
    func resetConversation(_ conversationID: UUID) {
        conversationTotals[conversationID] = 0
        ledger.removeAll { $0.conversationID == conversationID }
        acknowledgedOverrides.removeValue(forKey: conversationID)
        if pausedConversationID == conversationID { pausedConversationID = nil }
        recomputeAggregates()
        saveLedger()
    }

    // MARK: - Aggregates for Dashboard

    /// Total dollar spend grouped by provider, sorted descending.
    func spendByProvider(since: Date? = nil) -> [(provider: String, cost: Double)] {
        let entries = filteredEntries(since: since)
        var totals: [String: Double] = [:]
        for entry in entries { totals[entry.provider, default: 0] += entry.costUSD }
        return totals
            .map { (provider: $0.key, cost: $0.value) }
            .sorted { $0.cost > $1.cost }
    }

    /// Total dollar spend grouped by model, sorted descending.
    func spendByModel(since: Date? = nil) -> [(model: String, cost: Double)] {
        let entries = filteredEntries(since: since)
        var totals: [String: Double] = [:]
        for entry in entries { totals[entry.model, default: 0] += entry.costUSD }
        return totals
            .map { (model: $0.key, cost: $0.value) }
            .sorted { $0.cost > $1.cost }
    }

    /// Spend grouped by conversation, sorted descending. The dashboard renders the
    /// top entries — full conversation titles are looked up by the caller.
    func spendByConversation(since: Date? = nil, limit: Int = 20) -> [(conversationID: UUID, cost: Double, calls: Int)] {
        let entries = filteredEntries(since: since)
        var totals: [UUID: (cost: Double, calls: Int)] = [:]
        for entry in entries {
            guard let cid = entry.conversationID else { continue }
            var current = totals[cid] ?? (0, 0)
            current.cost += entry.costUSD
            current.calls += 1
            totals[cid] = current
        }
        return totals
            .map { (conversationID: $0.key, cost: $0.value.cost, calls: $0.value.calls) }
            .sorted { $0.cost > $1.cost }
            .prefix(limit)
            .map { $0 }
    }

    /// Daily spend points for the last N days, suitable for plotting in the dashboard.
    func dailySpendSeries(days: Int = 30) -> [(day: Date, cost: Double)] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        guard let earliest = calendar.date(byAdding: .day, value: -(days - 1), to: today) else {
            return []
        }
        var bucket: [Date: Double] = [:]
        for entry in ledger where entry.timestamp >= earliest {
            let day = calendar.startOfDay(for: entry.timestamp)
            bucket[day, default: 0] += entry.costUSD
        }
        var series: [(day: Date, cost: Double)] = []
        for offset in 0..<days {
            guard let day = calendar.date(byAdding: .day, value: offset, to: earliest) else { continue }
            series.append((day, bucket[day] ?? 0))
        }
        return series
    }

    /// Cost attributed to one conversation, summed across all entries in the ledger.
    func costForConversation(_ conversationID: UUID) -> Double {
        conversationTotals[conversationID] ?? 0
    }

    /// Group token usage by hour for a given time range.
    func hourlyUsage(for range: DateInterval) -> [(date: Date, inputTokens: Int, outputTokens: Int)] {
        let filtered = ledger.filter { range.contains($0.timestamp) }
        let calendar = Calendar.current
        var buckets: [Date: (input: Int, output: Int)] = [:]

        for entry in filtered {
            let hour = calendar.dateInterval(of: .hour, for: entry.timestamp)?.start ?? entry.timestamp
            let existing = buckets[hour, default: (0, 0)]
            buckets[hour] = (existing.input + entry.inputTokens, existing.output + entry.outputTokens)
        }

        return buckets.map { (date: $0.key, inputTokens: $0.value.input, outputTokens: $0.value.output) }
            .sorted { $0.date < $1.date }
    }

    private func filteredEntries(since: Date?) -> [CostLedgerEntry] {
        guard let since else { return ledger }
        return ledger.filter { $0.timestamp >= since }
    }

    // MARK: - Aggregate Recomputation

    /// Walk the ledger and rebuild every running counter from scratch. Called on
    /// init and after `resetConversation`.
    private func recomputeAggregates() {
        // Start with the cumulative per-conversation costs that were trimmed
        // from the ledger so budget enforcement stays honest.
        var convo: [UUID: Double] = trimmedConversationCosts
        var today: Double = 0
        var month: Double = 0
        let calendar = Calendar.current
        let now = Date()
        let startOfMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
        for entry in ledger {
            if let cid = entry.conversationID {
                convo[cid, default: 0] += entry.costUSD
            }
            if calendar.isDateInToday(entry.timestamp) {
                today += entry.costUSD
            }
            if entry.timestamp >= startOfMonth {
                month += entry.costUSD
            }
        }
        self.conversationTotals = convo
        self.costToday = today
        self.costThisMonth = month
        self.aggregateDayStart = calendar.startOfDay(for: now)
        self.aggregateMonthStart = startOfMonth
    }

    /// Cheap rollover check called before every read/write of the day/month
    /// counters. If wall-clock time has crossed the previously-recorded day
    /// or month boundary, walk the ledger once to rebuild the aggregates.
    /// This is how autonomous loops running across midnight (or month-end)
    /// keep their budget enforcement honest without a wake-up timer.
    private func rolloverAggregatesIfNeeded() {
        let calendar = Calendar.current
        let now = Date()
        let currentDayStart = calendar.startOfDay(for: now)
        let currentMonthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
        if currentDayStart != aggregateDayStart || currentMonthStart != aggregateMonthStart {
            recomputeAggregates()
        }
    }

    // MARK: - Persistence

    private func loadLedger() {
        guard let data = try? Data(contentsOf: ledgerURL),
              let entries = try? BiscuitsStorage.makeDecoder().decode([CostLedgerEntry].self, from: data) else {
            return
        }
        self.ledger = entries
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
            BiscuitsLog.storage.error("CostGovernor: failed to save ledger: \(error.localizedDescription)")
        }
    }

    private func loadPricingOverrideIfPresent() {
        guard let data = try? Data(contentsOf: pricingOverrideURL),
              let table = try? BiscuitsStorage.makeDecoder().decode(PricingTable.self, from: data),
              !table.models.isEmpty else {
            return
        }
        self.pricing = table
    }

    /// Replace the pricing table with a freshly fetched one and persist it to disk.
    /// Used by the "Refresh Pricing" button in the dashboard. Network fetch happens
    /// on the caller's task — this method just validates and stores.
    func updatePricing(_ table: PricingTable) {
        guard !table.models.isEmpty else { return }
        self.pricing = table
        do {
            let data = try BiscuitsStorage.makeEncoder().encode(table)
            do {
                let oldMask = umask(0o077)
                defer { umask(oldMask) }
                try data.write(to: pricingOverrideURL, options: .atomic)
            }
            try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: pricingOverrideURL.path)
        } catch {
            BiscuitsLog.storage.error("CostGovernor: failed to save pricing override: \(error.localizedDescription)")
        }
    }

    /// Fetch a pricing.json from a remote URL and overlay it on the in-memory table.
    /// Provider must serve the same `PricingTable` schema. Used by the dashboard's
    /// "Refresh prices" action — kept lightweight so it works without an API key.
    ///
    /// HIGH fix (H9, 2026-05-18 core-services audit): route the fetch
    /// through `SSRFGuardedFetcher`. The function takes an arbitrary `URL`
    /// parameter, so any future caller (UI control, slash command, self-
    /// learned tool) that lets an LLM influence the URL would otherwise
    /// hit `URLSession.shared`'s DNS-rebinding TOCTOU window. Routing
    /// through the SSRF-guarded fetcher closes that window unconditionally.
    /// The classification block in `SSRFGuardedFetcher.swift` (lines 88-92)
    /// previously called this "hardcoded host" — that was misclassified
    /// for the current code; reclassify under the LLM-controlled / user-
    /// controlled bucket. Hostname validation against the private-range
    /// table fails closed for loopback / link-local / metadata IPs.
    func refreshPricingFromRemote(url: URL) async {
        do {
            // Pricing tables are small JSON (typical ~10 KB) — cap at 256 KB
            // to defeat a hostile or misconfigured origin returning a giant
            // payload.
            let request = URLRequest(url: url)
            let (data, response) = try await SSRFGuardedFetcher.fetch(
                request: request,
                maxBytes: 256 * 1024
            )
            guard (200..<300).contains(response.statusCode) else { return }
            let table = try BiscuitsStorage.makeDecoder().decode(PricingTable.self, from: data)
            self.updatePricing(table)
        } catch {
            BiscuitsLog.storage.warning("CostGovernor: remote pricing fetch failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Default Pricing Table

    /// Hardcoded baseline pricing as of early 2026. Acts as a safe fallback when
    /// no on-disk override exists. All prices are USD per 1,000,000 tokens.
    /// Source: vendor pricing pages — kept conservative (rounds up to the nearest
    /// listed published rate so we don't underestimate spend).
    private static func defaultPricing() -> PricingTable {
        let models: [ModelPricing] = [
            // Anthropic — 4.x family
            .init(provider: "anthropic", model: "claude-opus-4",
                  inputPerMTok: 15.00, outputPerMTok: 75.00,
                  cacheReadPerMTok: 1.50, cacheWritePerMTok: 18.75),
            .init(provider: "anthropic", model: "claude-sonnet-4",
                  inputPerMTok: 3.00, outputPerMTok: 15.00,
                  cacheReadPerMTok: 0.30, cacheWritePerMTok: 3.75),
            .init(provider: "anthropic", model: "claude-haiku-4",
                  inputPerMTok: 1.00, outputPerMTok: 5.00,
                  cacheReadPerMTok: 0.10, cacheWritePerMTok: 1.25),
            // Anthropic — 3.x family (legacy aliases the user may still have configured)
            .init(provider: "anthropic", model: "claude-3-5-sonnet",
                  inputPerMTok: 3.00, outputPerMTok: 15.00,
                  cacheReadPerMTok: 0.30, cacheWritePerMTok: 3.75),
            .init(provider: "anthropic", model: "claude-3-5-haiku",
                  inputPerMTok: 0.80, outputPerMTok: 4.00,
                  cacheReadPerMTok: 0.08, cacheWritePerMTok: 1.00),
            .init(provider: "anthropic", model: "claude-3-opus",
                  inputPerMTok: 15.00, outputPerMTok: 75.00,
                  cacheReadPerMTok: 1.50, cacheWritePerMTok: 18.75),
            .init(provider: "anthropic", model: "claude-3-haiku",
                  inputPerMTok: 0.25, outputPerMTok: 1.25,
                  cacheReadPerMTok: 0.03, cacheWritePerMTok: 0.30),

            // OpenAI
            .init(provider: "openAI", model: "gpt-4o",
                  inputPerMTok: 2.50, outputPerMTok: 10.00, cacheReadPerMTok: 1.25),
            .init(provider: "openAI", model: "gpt-4o-mini",
                  inputPerMTok: 0.15, outputPerMTok: 0.60, cacheReadPerMTok: 0.075),
            .init(provider: "openAI", model: "gpt-4-turbo",
                  inputPerMTok: 10.00, outputPerMTok: 30.00),
            .init(provider: "openAI", model: "gpt-4",
                  inputPerMTok: 30.00, outputPerMTok: 60.00),
            .init(provider: "openAI", model: "gpt-3.5-turbo",
                  inputPerMTok: 0.50, outputPerMTok: 1.50),
            .init(provider: "openAI", model: "o1",
                  inputPerMTok: 15.00, outputPerMTok: 60.00),
            .init(provider: "openAI", model: "o1-mini",
                  inputPerMTok: 3.00, outputPerMTok: 12.00),
            .init(provider: "openAI", model: "o1-preview",
                  inputPerMTok: 15.00, outputPerMTok: 60.00),

            // Google Gemini
            .init(provider: "google", model: "gemini-2.0-flash",
                  inputPerMTok: 0.10, outputPerMTok: 0.40),
            .init(provider: "google", model: "gemini-2.0-flash-lite",
                  inputPerMTok: 0.075, outputPerMTok: 0.30),
            .init(provider: "google", model: "gemini-1.5-pro",
                  inputPerMTok: 1.25, outputPerMTok: 5.00),
            .init(provider: "google", model: "gemini-1.5-flash",
                  inputPerMTok: 0.075, outputPerMTok: 0.30),

            // DeepSeek (cache pricing applies to chat — reasoner uses standard rates)
            .init(provider: "deepseek", model: "deepseek-chat",
                  inputPerMTok: 0.27, outputPerMTok: 1.10, cacheReadPerMTok: 0.07),
            .init(provider: "deepseek", model: "deepseek-reasoner",
                  inputPerMTok: 0.55, outputPerMTok: 2.19, cacheReadPerMTok: 0.14),

            // OpenRouter (best-effort — actual cost depends on the upstream model;
            // these are for the most common pass-through routes)
            .init(provider: "openRouter", model: "anthropic/claude-sonnet-4",
                  inputPerMTok: 3.00, outputPerMTok: 15.00),
            .init(provider: "openRouter", model: "anthropic/claude-opus-4",
                  inputPerMTok: 15.00, outputPerMTok: 75.00),
            .init(provider: "openRouter", model: "openai/gpt-4o",
                  inputPerMTok: 2.50, outputPerMTok: 10.00),

            // Local providers — cost is always zero, but recording calls keeps
            // the ledger consistent so the dashboard shows usage even when free.
            .init(provider: "ollama", model: "llama3.1", inputPerMTok: 0, outputPerMTok: 0),
            .init(provider: "lmStudio", model: "default", inputPerMTok: 0, outputPerMTok: 0),
        ]
        return PricingTable(version: 1, updatedAt: Date(timeIntervalSince1970: 1_736_640_000), models: models)
    }
}

// MARK: - Streaming Cost Estimator
//
// Provides real-time cost projections before and during model execution.
// The estimate is based on the current pricing table and token counts
// from the system prompt builder.

extension CostGovernor {
    /// Pre-execution cost projection. Given the estimated input token count
    /// (from system prompt + conversation history) and an assumed output
    /// token budget, returns the projected cost range. Shown in the UI
    /// before the user confirms an expensive operation.
    struct CostProjection: Equatable {
        /// Provider + model used for the estimate.
        let provider: String
        let model: String
        /// Estimated input tokens (system prompt + history + tools).
        let estimatedInputTokens: Int
        /// Output token budget (from settings maxTokensPerMessage).
        let maxOutputTokens: Int
        /// Minimum cost: assumes no output (e.g., model says "I can't do that").
        let minCostUSD: Double
        /// Expected cost: assumes 50% of max output budget is used.
        let expectedCostUSD: Double
        /// Maximum cost: assumes full output budget is consumed.
        let maxCostUSD: Double

        /// Human-readable summary for the streaming pill.
        var displayString: String {
            if maxCostUSD == 0 { return "Free (local model)" }
            if expectedCostUSD < 0.001 { return "< $0.001" }
            return "~\(expectedCostUSD.biscuitsCostString)"
        }

        /// Detailed breakdown for the cost tooltip.
        var detailString: String {
            """
            Model: \(model)
            Input: ~\(estimatedInputTokens.formatted()) tokens
            Output budget: \(maxOutputTokens.formatted()) tokens
            Cost range: \(minCostUSD.biscuitsCostString) - \(maxCostUSD.biscuitsCostString)
            Expected: \(expectedCostUSD.biscuitsCostString)
            """
        }
    }

    /// Compute a cost projection for an upcoming model call.
    /// Called by the streaming pill UI to show the user what to expect.
    func projectCost(
        provider: String,
        model: String,
        estimatedInputTokens: Int,
        maxOutputTokens: Int,
        cacheReadTokens: Int = 0,
        cacheCreationTokens: Int = 0
    ) -> CostProjection {
        // Min cost: input tokens only, no output
        let minCost = estimateCost(
            provider: provider, model: model,
            inputTokens: estimatedInputTokens, outputTokens: 0,
            cacheReadTokens: cacheReadTokens, cacheCreationTokens: cacheCreationTokens
        )
        // Expected: 50% of output budget
        let expectedCost = estimateCost(
            provider: provider, model: model,
            inputTokens: estimatedInputTokens, outputTokens: maxOutputTokens / 2,
            cacheReadTokens: cacheReadTokens, cacheCreationTokens: cacheCreationTokens
        )
        // Max: full output budget
        let maxCost = estimateCost(
            provider: provider, model: model,
            inputTokens: estimatedInputTokens, outputTokens: maxOutputTokens,
            cacheReadTokens: cacheReadTokens, cacheCreationTokens: cacheCreationTokens
        )

        return CostProjection(
            provider: provider,
            model: model,
            estimatedInputTokens: estimatedInputTokens,
            maxOutputTokens: maxOutputTokens,
            minCostUSD: minCost,
            expectedCostUSD: expectedCost,
            maxCostUSD: maxCost
        )
    }

    /// Begin tracking a streaming response. Called when the model starts
    /// generating tokens.
    func beginStreamingEstimate(provider: String, model: String, inputTokens: Int, maxOutputTokens: Int) {
        streamingTokensSoFar = 0
        streamingProjection = projectCost(
            provider: provider, model: model,
            estimatedInputTokens: inputTokens,
            maxOutputTokens: maxOutputTokens
        )
    }

    /// Update the streaming token count as tokens arrive. The UI reads
    /// `streamingTokensSoFar` to show live cost.
    func updateStreamingTokens(_ outputTokensSoFar: Int) {
        streamingTokensSoFar = outputTokensSoFar
    }

    /// End streaming tracking. Called when the model finishes or is cancelled.
    func endStreamingEstimate() {
        streamingProjection = nil
        streamingTokensSoFar = 0
    }

    /// Current cost of the in-progress streaming response, based on the
    /// projection's pricing and the tokens received so far.
    var streamingCostSoFar: Double {
        guard let proj = streamingProjection else { return 0 }
        return estimateCost(
            provider: proj.provider, model: proj.model,
            inputTokens: proj.estimatedInputTokens,
            outputTokens: streamingTokensSoFar,
            cacheReadTokens: 0, cacheCreationTokens: 0
        )
    }
}

// MARK: - Formatting Helpers

extension Double {
    /// Cost-friendly formatter — auto-picks "$0.0042" vs "$1.23" depending on magnitude
    /// so the streaming pill stays readable for both 1¢ turns and $5 conversations.
    var biscuitsCostString: String {
        if self == 0 { return "$0" }
        if self < 0.01 { return String(format: "$%.4f", self) }
        if self < 1   { return String(format: "$%.3f", self) }
        return String(format: "$%.2f", self)
    }
}
