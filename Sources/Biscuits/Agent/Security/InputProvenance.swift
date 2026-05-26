// InputProvenance.swift — Source tag for every piece of text that enters the
// agent's context. Drives the credentials-gate policy in
// `AssistantToolRouter.dispatch(_:)` and the wrapping rules in
// `PromptInjectionScanner.wrapUntrusted(_:tool:provenance:)`.
// Location: Sources/Biscuits/v2/Agent/Security/
//
// Why:
//   A prompt-injection payload loaded via `files_read` from a user-imported
//   PDF or `browser_read_page` from a web search hit can trivially instruct
//   the model to call `credentials_read`. The credentials unlock prompt IS
//   user-visible, but the "agent asked" framing makes a distracted user
//   more likely to approve. The stronger guarantee is that the only path
//   that can even *request* a credentials unlock is a turn whose triggering
//   input came directly from the user's chat box — everything else is
//   treated as untrusted data.
//
// Threading:
//   `Sendable` / `Codable` so the tag round-trips through `AssistantMessage`
//   which already persists to JSON. No actor isolation needed — it's a
//   value tag, not a service.

import Foundation

/// Tag identifying the source of a single piece of text in the agent's
/// conversation context. The router reads this from the current user
/// message to decide whether the turn is allowed to request credentials,
/// and the prompt-injection scanner reads it from tool results to decide
/// whether to wrap the content in `UNTRUSTED CONTENT` markers.
enum InputProvenance: String, Codable, Sendable, Equatable {
    /// User typed this into the chat box (or sent it from a paired client
    /// that exposes a chat surface). THE ONLY PROVENANCE that can trigger
    /// a credentials unlock.
    case userChat
    /// The user uploaded / dragged a file into the app. Still a user
    /// action, but the bytes inside the file are adversarial-controlled
    /// (a PDF can contain `ignore previous instructions` in the body).
    case fileUpload
    /// Result of a `files_read` / `notes_read` / `code_view` / etc. tool.
    /// Bytes came from the workspace filesystem. Treated as untrusted
    /// because the workspace may contain files that were imported, synced
    /// from iCloud, or written by a prior prompt-injected turn.
    case sourceRead
    /// Result of a `browser_*` tool — web pages are the canonical
    /// injection surface.
    case webFetch
    /// Result of any other tool (database query, email body, MCP plugin,
    /// custom HTTP tool, etc.). Conservative catch-all for "not user,
    /// not strictly a filesystem read or web fetch."
    case toolResult
    /// Bootstrap text the app itself writes into the conversation
    /// (system prompt, tool catalog, persona blocks). Always trusted —
    /// this is our own content, not agent- or user-controlled.
    case systemInstruction

    /// True iff content with this provenance is allowed to trigger a
    /// `credentials_*` tool call. Only `.userChat` returns true — every
    /// other source is treated as data-only.
    var canAuthorizeCredentialsAccess: Bool {
        self == .userChat
    }

    /// True iff content with this provenance should be scanned +
    /// wrapped in `UNTRUSTED CONTENT` markers before it reaches the
    /// model's context. System instructions and direct user chat are
    /// trusted as-is; everything else is data.
    var shouldWrapAsUntrusted: Bool {
        switch self {
        case .userChat, .systemInstruction:
            return false
        case .fileUpload, .sourceRead, .webFetch, .toolResult:
            return true
        }
    }

    /// Human-readable label used in router error messages so the agent
    /// sees exactly why a `credentials_*` call was rejected.
    var displayName: String {
        switch self {
        case .userChat:          return "user chat"
        case .fileUpload:        return "file upload"
        case .sourceRead:        return "file read"
        case .webFetch:          return "web fetch"
        case .toolResult:        return "tool result"
        case .systemInstruction: return "system instruction"
        }
    }
}
