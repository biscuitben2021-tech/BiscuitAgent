import Foundation

/// Errors thrown by the browser-use port. Distinct from `VMBrowserApp.BrowserURLError`
/// because `validateURLForFetch` keeps using the existing fetch-side enum; once that
/// validator throws, the browser-use call sites wrap its message into one of the
/// `urlBlocked` / `urlInvalid` cases here so a single catch in the controller layer
/// can distinguish "user-facing URL rejection" from "session not initialized" or
/// "JavaScript evaluation failure" without losing the original SSRF reason.
///
/// SOURCE: browser-use raises a mix of Python exceptions (BrowserError, NavigationError,
/// TimeoutError) — we collapse them into a single Swift enum because Swift's error
/// taxonomy is enum-based and the controller's failure paths all go through one
/// `do/catch`.
enum BrowserUseError: LocalizedError {
    case notInitialized
    case noActiveTab
    case tabNotFound(String)
    case invalidIndex(Int)
    case domNotReady
    case urlBlocked(String)
    case urlInvalid(String)
    case navigationFailed(String)
    case javascriptFailed(String)
    case screenshotFailed(String)
    case uploadFailed(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .notInitialized:
            return "Browser session is not initialized"
        case .noActiveTab:
            return "No active browser tab — open a tab with browseruse_navigate first"
        case .tabNotFound(let id):
            return "Browser tab not found: \(id)"
        case .invalidIndex(let i):
            return "Invalid element index: \(i) — call browseruse_get_dom to refresh the index map"
        case .domNotReady:
            return "DOM is not ready — wait for the page to finish loading"
        case .urlBlocked(let url):
            return "URL blocked for security: \(url)"
        case .urlInvalid(let url):
            return "URL is malformed or unsupported: \(url)"
        case .navigationFailed(let detail):
            return "Navigation failed: \(detail)"
        case .javascriptFailed(let detail):
            return "JavaScript evaluation failed: \(detail)"
        case .screenshotFailed(let detail):
            return "Screenshot capture failed: \(detail)"
        case .uploadFailed(let detail):
            return "File upload failed: \(detail)"
        case .timeout(let what):
            return "Operation timed out: \(what)"
        }
    }
}
