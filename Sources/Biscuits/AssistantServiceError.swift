import Foundation

enum AssistantServiceError: LocalizedError {
    case noModelConfigured, apiError(String), networkError(String), decodingError(String), cancelled
    /// Hard cap from `CostGovernor` — `.block` mode. The user has to raise the cap
    /// or wait for the day/month to roll over before the next request goes out.
    case budgetBlocked(scope: String, current: Double, limit: Double)
    /// Soft pause from `CostGovernor` — `.pause` mode. The autonomous loop catches
    /// this and surfaces a "Resume anyway?" prompt; chat shows a banner.
    case budgetPaused(scope: String, current: Double, limit: Double)
    /// Per-task token cap from `TaskTokenBudget` — the active task burned its
    /// allowance for its complexity bucket. Carries the bucket name so the chat
    /// banner can render "trivial: 3,200 / 3,000 tokens".
    case taskTokenExceeded(complexity: String, used: Int, limit: Int)
    /// Rolling monthly token cap from `TaskTokenBudget` — the user has used
    /// `MONTHLY_LIMIT_NORMAL` tokens this calendar month. Resets at the start
    /// of the next month.
    case monthlyTokenExceeded(used: Int, limit: Int)

    var errorDescription: String? {
        switch self {
        case .noModelConfigured: return "No model configured. Open Settings → Model tab to add an API key."
        case .apiError(let m): return m
        case .networkError(let m): return "Could not reach the API. Check your internet connection and try again.\n(\(m))"
        case .decodingError(let m): return "The model returned an unexpected response format. Try again or switch models.\n(\(m))"
        case .cancelled: return "Cancelled."
        case .budgetBlocked(let scope, let current, let limit):
            return String(format: "Spending limit reached for %@ ($%.2f / $%.2f). Go to Settings → Diagnostics → Budget & Cost to raise the cap.", scope, current, limit)
        case .budgetPaused(let scope, let current, let limit):
            return String(format: "Spending limit hit for %@ ($%.2f / $%.2f). Click Retry to continue, or adjust in Settings → Diagnostics → Budget & Cost.", scope, current, limit)
        case .taskTokenExceeded(let complexity, let used, let limit):
            return String(format: "Token limit reached for this %@ task (%dk / %dk tokens). Start a new conversation to reset.", complexity, used / 1000, limit / 1000)
        case .monthlyTokenExceeded(let used, let limit):
            return String(format: "Monthly token limit reached (%dk / %dk tokens). Resets automatically next month, or adjust in Settings.", used / 1000, limit / 1000)
        }
    }
}
