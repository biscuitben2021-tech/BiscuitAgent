import SwiftUI
import Charts

/// Settings sheet that surfaces month-to-date model spend and lets the user
/// configure budget caps + the on-exceed action. The view reads aggregates
/// straight off `CostGovernor` (no caching) so the numbers are always live;
/// the conversation list reads titles from `ChatViewModel.conversations` to
/// show human-readable rows instead of UUIDs.
///
/// Layout (top → bottom):
///   1. Headline summary — month-to-date / today / this conversation totals.
///   2. Budget caps editor — three numeric fields plus the on-exceed picker.
///   3. 30-day daily spend line chart.
///   4. Spend by provider bar chart.
///   5. Spend by model bar chart.
///   6. Top conversations list (cost descending).
///   7. Pricing table footer + "Refresh prices from URL" button.
struct BudgetDashboardView: View {
    @ObservedObject var costGovernor: CostGovernor
    @ObservedObject var settingsStore: BiscuitsSettingsStore
    /// Used to look up conversation titles for the top-conversations table.
    /// Optional so the view still works in previews / sub-agent contexts.
    var chatVM: ChatViewModel?

    @Environment(\.dismiss) private var dismiss

    @State private var pricingURLText: String = ""
    @State private var lastRefreshMessage: String?
    @State private var isRefreshingPricing: Bool = false
    @State private var selectedRange: UsageRange = .sevenDays

    enum UsageRange: String, CaseIterable {
        case twentyFourHours = "24h"
        case sevenDays = "7d"
        case thirtyDays = "30d"

        var dateInterval: DateInterval {
            let now = Date()
            switch self {
            case .twentyFourHours: return DateInterval(start: now.addingTimeInterval(-86400), end: now)
            case .sevenDays: return DateInterval(start: now.addingTimeInterval(-604800), end: now)
            case .thirtyDays: return DateInterval(start: now.addingTimeInterval(-2592000), end: now)
            }
        }
    }

    private let accentGold = Color(hex: "#C89B3C")

    private var startOfMonth: Date {
        Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: Date())) ?? Date()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                budgetEditor
                dailyChart
                tokenUsageChart
                providerChart
                modelChart
                conversationsList
                pricingFooter
            }
            .padding(20)
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 600, idealHeight: 740)
        .navigationTitle("Budget Dashboard")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Budget & Cost")
                .font(.title2.weight(.semibold))
            Text("Tracks model spend across every provider so a runaway autonomous loop can't quietly burn through your wallet.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                summaryTile(
                    label: "This month",
                    value: costGovernor.costThisMonth.biscuitsCostString,
                    icon: "calendar"
                )
                summaryTile(
                    label: "Today",
                    value: costGovernor.costToday.biscuitsCostString,
                    icon: "sun.max"
                )
                summaryTile(
                    label: "This conversation",
                    value: costGovernor.costThisConversation.biscuitsCostString,
                    icon: "bubble.left.and.bubble.right"
                )
                summaryTile(
                    label: "This turn",
                    value: costGovernor.costThisTurn.biscuitsCostString,
                    icon: "bolt"
                )
            }
        }
    }

    private func summaryTile(label: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(accentGold)
                Text(label.uppercased())
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            Text(value)
                .font(.system(size: 18, weight: .semibold, design: .monospaced))
                .foregroundColor(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    // MARK: - Budget Editor

    private var budgetEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Budget caps")
                .font(.headline)
            Text("Set any cap to 0 to disable it. The on-exceed action controls what happens the moment a cap is hit.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                budgetRow(
                    label: "Per conversation",
                    binding: $settingsStore.settings.perConversationBudgetUSD,
                    placeholder: "0.10"
                )
                budgetRow(
                    label: "Daily",
                    binding: $settingsStore.settings.dailyBudgetUSD,
                    placeholder: "5.00"
                )
                budgetRow(
                    label: "Monthly",
                    binding: $settingsStore.settings.monthlyBudgetUSD,
                    placeholder: "100.00"
                )
            }

            HStack {
                Text("On exceed:")
                    .font(.system(size: 12))
                Picker("", selection: $settingsStore.settings.onBudgetExceeded) {
                    ForEach(BudgetExceededAction.allCases) { action in
                        Text(action.title).tag(action)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
            }
            Text(settingsStore.settings.onBudgetExceeded.description)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.5))
        )
    }

    private func budgetRow(label: String, binding: Binding<Double>, placeholder: String) -> some View {
        GridRow {
            Text(label)
                .font(.system(size: 12))
                .gridColumnAlignment(.leading)
            HStack(spacing: 4) {
                Text("$")
                    .foregroundColor(.secondary)
                TextField(placeholder, value: binding, format: .number.precision(.fractionLength(0...4)))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
            }
        }
    }

    // MARK: - Daily chart

    private var dailyChart: some View {
        let series = costGovernor.dailySpendSeries(days: 30)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Last 30 days")
                .font(.headline)
            if series.allSatisfy({ $0.cost == 0 }) {
                emptyChartPlaceholder(message: "No spend yet — make a model call to see the chart fill in.")
            } else {
                Chart {
                    ForEach(series, id: \.day) { point in
                        LineMark(
                            x: .value("Day", point.day),
                            y: .value("Cost (USD)", point.cost)
                        )
                        .foregroundStyle(accentGold)
                        .interpolationMethod(.monotone)
                        AreaMark(
                            x: .value("Day", point.day),
                            y: .value("Cost (USD)", point.cost)
                        )
                        .foregroundStyle(accentGold.opacity(0.15))
                        .interpolationMethod(.monotone)
                    }
                }
                .frame(height: 160)
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 5)) { value in
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                        AxisGridLine()
                    }
                }
                .chartYAxis {
                    AxisMarks { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let dollars = value.as(Double.self) {
                                Text(dollars.biscuitsCostString)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Token Usage chart

    private var tokenUsageChart: some View {
        let series = costGovernor.hourlyUsage(for: selectedRange.dateInterval)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Token Usage")
                .font(.headline)
            Picker("Range", selection: $selectedRange) {
                ForEach(UsageRange.allCases, id: \.self) { range in
                    Text(range.rawValue).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 200)
            .padding(.bottom, 4)

            if series.isEmpty {
                emptyChartPlaceholder(message: "No token usage recorded for this range.")
            } else {
                Chart {
                    ForEach(series, id: \.date) { point in
                        BarMark(
                            x: .value("Hour", point.date),
                            y: .value("Tokens", point.inputTokens)
                        )
                        .foregroundStyle(by: .value("Type", "Input"))
                        BarMark(
                            x: .value("Hour", point.date),
                            y: .value("Tokens", point.outputTokens)
                        )
                        .foregroundStyle(by: .value("Type", "Output"))
                    }
                }
                .chartForegroundStyleScale([
                    "Input": accentGold,
                    "Output": accentGold.opacity(0.5)
                ])
                .frame(height: 180)
                .chartXAxis {
                    AxisMarks { value in
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day().hour())
                        AxisGridLine()
                    }
                }
            }
        }
    }

    // MARK: - Provider chart

    private var providerChart: some View {
        let rows = costGovernor.spendByProvider(since: startOfMonth)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Spend by provider (this month)")
                .font(.headline)
            if rows.isEmpty {
                emptyChartPlaceholder(message: "No model calls billed this month yet.")
            } else {
                Chart {
                    ForEach(rows, id: \.provider) { row in
                        BarMark(
                            x: .value("Cost", row.cost),
                            y: .value("Provider", row.provider)
                        )
                        .foregroundStyle(accentGold)
                        .annotation(position: .trailing) {
                            Text(row.cost.biscuitsCostString)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .frame(height: CGFloat(max(120, rows.count * 32)))
            }
        }
    }

    // MARK: - Model chart

    private var modelChart: some View {
        let rows = costGovernor.spendByModel(since: startOfMonth)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Spend by model (this month)")
                .font(.headline)
            if rows.isEmpty {
                emptyChartPlaceholder(message: "No model calls billed this month yet.")
            } else {
                Chart {
                    ForEach(rows.prefix(10), id: \.model) { row in
                        BarMark(
                            x: .value("Cost", row.cost),
                            y: .value("Model", row.model)
                        )
                        .foregroundStyle(accentGold.opacity(0.7))
                        .annotation(position: .trailing) {
                            Text(row.cost.biscuitsCostString)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .frame(height: CGFloat(max(120, min(rows.count, 10) * 28)))
            }
        }
    }

    // MARK: - Conversations list

    private var conversationsList: some View {
        let rows = costGovernor.spendByConversation(since: startOfMonth, limit: 20)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Top conversations (this month)")
                .font(.headline)
            if rows.isEmpty {
                Text("No spend recorded yet.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    // BUG FIX: ID by conversationID, not enumeration offset, so
                    // SwiftUI preserves identity when rows reorder by cost.
                    ForEach(rows, id: \.conversationID) { row in
                        HStack {
                            Text(conversationTitle(for: row.conversationID))
                                .font(.system(size: 12))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            Text("\(row.calls) calls")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.secondary)
                            Text(row.cost.biscuitsCostString)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundColor(accentGold)
                                .frame(width: 80, alignment: .trailing)
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 10)
                        .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))
                        Divider().opacity(0.3)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.3))
                )
            }
        }
    }

    private func conversationTitle(for id: UUID) -> String {
        if let convo = chatVM?.conversations.first(where: { $0.id == id }) {
            let trimmed = convo.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "(untitled)" : trimmed
        }
        return id.uuidString.prefix(8) + "…"
    }

    // MARK: - Pricing footer

    private var pricingFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pricing table")
                .font(.headline)
            Text("Loaded \(costGovernor.pricing.models.count) models · v\(costGovernor.pricing.version) · updated \(formattedDate(costGovernor.pricing.updatedAt))")
                .font(.system(size: 11))
                .foregroundColor(.secondary)

            HStack(spacing: 8) {
                TextField("https://example.com/pricing.json", text: $pricingURLText)
                    .textFieldStyle(.roundedBorder)
                Button {
                    refreshPricing()
                } label: {
                    if isRefreshingPricing {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Refresh prices")
                    }
                }
                .buttonStyle(.bordered)
                // BUG FIX (SSRF): require an https URL before allowing the
                // fetch. file://, ftp://, ws://, and bare http:// are all
                // refused at the UI gate so the user can't trigger an
                // exfiltration path against internal HTTP services that
                // SSRFGuardedFetcher would still need to reject at the
                // network layer.
                .disabled(!isPricingURLValid || isRefreshingPricing)
            }
            if let msg = lastRefreshMessage {
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
    }

    /// Only enable Refresh when the URL is syntactically valid AND uses
    /// the https scheme. Mirrors the disabled-state validation in the
    /// pricing footer so the user cannot tap into the SSRF-guarded fetch
    /// with an unsupported scheme.
    private var isPricingURLValid: Bool {
        let trimmed = pricingURLText.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return false }
        return url.scheme?.lowercased() == "https"
    }

    private func refreshPricing() {
        let trimmed = pricingURLText.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: trimmed) else {
            lastRefreshMessage = "Invalid URL"
            return
        }
        // BUG FIX (SSRF): refuse non-https schemes outright. The "Refresh"
        // button is already gated on `isPricingURLValid`, but defend in
        // depth in case the binding state lags the URL text.
        guard url.scheme?.lowercased() == "https" else {
            lastRefreshMessage = "URL must use https://"
            return
        }
        isRefreshingPricing = true
        lastRefreshMessage = nil
        Task {
            // BUG FIX (SSRF): route the fetch through SSRFGuardedFetcher
            // instead of URLSession.shared.data(from:). The previous path
            // landed on whatever IP the OS resolver returned (loopback,
            // 169.254.169.254 cloud-metadata, RFC 1918, octal-encoded
            // private IPs) with no validation — a user pasting a malicious
            // URL is exactly the DNS-rebinding shape this fetcher exists
            // to defend against. The 1 MB cap is generous for a pricing
            // manifest (real ones are <10 KB) and bounds memory if a
            // hostile server replies with garbage.
            var request = URLRequest(url: url)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let resultMessage: String
            do {
                let (data, response) = try await SSRFGuardedFetcher.fetch(
                    request: request,
                    maxBytes: 1 * 1_048_576,
                    timeout: 15
                )
                if (200..<300).contains(response.statusCode) {
                    let table = try BiscuitsStorage.makeDecoder().decode(PricingTable.self, from: data)
                    await MainActor.run { costGovernor.updatePricing(table) }
                    resultMessage = "Pricing reloaded — \(table.models.count) models."
                } else {
                    resultMessage = "Server returned HTTP \(response.statusCode)."
                }
            } catch let e as SSRFGuardedFetcher.FetchError {
                resultMessage = "Fetch refused: \(e.localizedDescription)"
            } catch {
                resultMessage = "Refresh failed: \(error.localizedDescription)"
            }
            await MainActor.run {
                isRefreshingPricing = false
                lastRefreshMessage = resultMessage
            }
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func emptyChartPlaceholder(message: String) -> some View {
        Text(message)
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, minHeight: 100)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.3))
            )
    }

    private func formattedDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f.string(from: date)
    }
}
