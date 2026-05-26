// ChatHistoryMarkdownExporter.swift — Writes conversation transcripts to the
// workspace as Markdown (Documents copy) and AES-GCM encrypted Markdown
// (Credentials copy) on every post-turn completion.
// Location: Sources/Biscuits/v2/
//
// Why two copies?
//   * Documents/ChatHistory/<slug>.md is for the USER — readable with any
//     editor, grep-able, easy to back up or share. Sensitive tool results
//     are already scrubbed (reuses `ConversationExporter.scrubSensitiveContent`)
//     so a credential value never lands here.
//
//   * Credentials/ChatHistory/<slug>.md.enc is for the AGENT — same
//     content, but AES-256-GCM sealed with the workspace master key. This
//     is the "historical context" surface the `history_read` tool serves
//     from, and reading it requires `CredentialsLock.isUnlocked()` per
//     the user's explicit approval. Default behaviour: the agent has NO
//     past-chat context beyond the in-memory messages of the current
//     conversation. The user has to say "yes, unlock credentials" before
//     the agent can page history back in.
//
// Why not reuse `ChatAutoSaver`?
//   ChatAutoSaver targets the Linux VM at `/root/Workspace/Chats/`,
//   works in throttled 2-second windows, and keeps a private JSON
//   mirror. What this file does is different:
//     - lands outside the VM, directly in the host workspace
//       (`<workspace>/Documents/ChatHistory/` and the Credentials mirror)
//     - debounces per-turn (one write per turn, never per token) instead
//       of per-change
//     - emits provenance-aware frontmatter so `history_read` can
//       intelligently filter by conversation id / date / model.
//
// Threading:
//   `@MainActor` because it subscribes to `AssistantService.delegates`.
//   The actual file writes hop to a detached task so a slow disk doesn't
//   stall the chat UI.

import Foundation
import CryptoKit

/// Writes per-conversation Markdown transcripts into the workspace after
/// every completed turn. Runs as an `AssistantServiceDelegate` so it
/// doesn't have to poll.
@MainActor
final class ChatHistoryMarkdownExporter: AssistantServiceDelegate {

    // MARK: - Collaborators

    /// Resolves the workspace subdirectory URLs (`Documents/`, `Credentials/`).
    private let workspace: WorkspaceHandle
    /// Optional credentials lock — the Documents copy is always written,
    /// but the encrypted Credentials copy depends on the lock's master key
    /// resolver. Held weak to avoid a retain cycle with `AppCoordinator`.
    private weak var credentialsLock: CredentialsLock?

    // MARK: - Per-turn debounce state
    //
    // A turn can emit many `conversationDidChange` events (one per tool
    // result, plus the final assistant message). We only want ONE
    // write per turn. Schedule a trailing-edge task keyed on the
    // conversation id; the next change cancels and reschedules.
    private var pendingWrites: [UUID: Task<Void, Never>] = [:]
    private let debounceNanos: UInt64 = 500_000_000 // 500ms

    // MARK: - Init

    init(workspace: WorkspaceHandle, credentialsLock: CredentialsLock?) {
        self.workspace = workspace
        self.credentialsLock = credentialsLock
    }

    // BUG FIX (HIGH): cancel all pending writes and clear the map. Called
    // by AppCoordinator.adoptWorkspace before swapping in a new exporter
    // so stale debounced tasks don't write to the OLD workspace path.
    func shutdown() {
        for task in pendingWrites.values {
            task.cancel()
        }
        pendingWrites.removeAll()
    }

    /// Cancel any pending debounced write for a specific conversation. Called
    /// by ChatViewModel.deleteConversation so the debounced write doesn't
    /// re-create the on-disk markdown after the user explicitly deleted the chat.
    func cancelPendingWrites(for conversationID: UUID) {
        pendingWrites[conversationID]?.cancel()
        pendingWrites.removeValue(forKey: conversationID)
    }

    // MARK: - AssistantServiceDelegate

    func assistantService(_ service: AssistantService, conversationDidChange conversation: Conversation) {
        // Every conversation mutation schedules a debounced write. The
        // debounce collapses the many per-tool-result events into one
        // file-per-turn so we don't hammer the disk.
        scheduleWrite(for: conversation)
    }

    // MARK: - Debounced scheduling

    /// Schedule a write after the debounce window. A second call within
    /// the window cancels the first so we only emit ONE file for the
    /// trailing state of each turn's run of mutations.
    ///
    /// BUG FIX (blank chat pane during agent response): the scheduling
    /// closure runs on `@MainActor` because this class is main-isolated,
    /// and the prior `performWrite(conversation:)` ran its heavy work
    /// (scrubSensitiveContent → render → AES seal → two atomic disk
    /// writes) on the main actor. For a conversation with ~50 messages
    /// that easily blocked the main thread for several hundred ms, and
    /// the layout pipeline starved hard enough that SwiftUI rendered
    /// the entire NavigationSplitView (sidebar AND detail) as blank
    /// white until the write cycle finished. The work has no reason to
    /// be on the main thread — we resolve the three immutable URLs
    /// from `WorkspaceHandle` up-front (while still main-isolated) and
    /// hand everything off to `Task.detached` for the render + crypto +
    /// disk I/O. The pending-writes cancellation state stays on
    /// MainActor (that's where it's read/written).
    private func scheduleWrite(for conversation: Conversation) {
        // Don't bother for empty conversations — first-open noise.
        guard !conversation.messages.isEmpty else { return }
        // CRITICAL: respect the privacy contract. Incognito / ephemeral
        // conversations are explicitly excluded from disk persistence by
        // `ConversationStore.save`; this delegate has to honor the same
        // rule or the user's "no disk persistence" promise is broken three
        // ways (Documents/, .biscuits/chat-history/, Credentials/).
        if conversation.privacy != .normal || PrivacyRegistry.shared.isPrivate(conversation.id) {
            pendingWrites[conversation.id]?.cancel()
            return
        }
        pendingWrites[conversation.id]?.cancel()
        // Snapshot the URLs NOW (cheap, main-actor access to a @MainActor
        // WorkspaceHandle's `let` fields). After this the detached task
        // never touches `self.workspace` or any other main-isolated state.
        let docsDir = workspace.chatHistoryURL
        let documentsRoot = workspace.rootURL
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("ChatHistory", isDirectory: true)
        let encRoot = workspace.credentialsURL
            .appendingPathComponent("ChatHistory", isDirectory: true)
        let workspaceRoot = workspace.rootURL
        let debounceNanos = self.debounceNanos
        pendingWrites[conversation.id] = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: debounceNanos)
            if Task.isCancelled { return }
            Self.performWrite(
                conversation: conversation,
                docsDir: docsDir,
                documentsRoot: documentsRoot,
                encRoot: encRoot,
                workspaceRoot: workspaceRoot
            )
        }
    }

    /// Render the conversation to Markdown and drop both the plaintext
    /// Documents copy and the encrypted Credentials copy. Swallows errors
    /// — export failures are logged but must never break the chat path.
    ///
    /// Runs OFF the main actor (called from `Task.detached` inside
    /// `scheduleWrite`). `nonisolated static` so Swift's isolation checker
    /// knows no main-actor state is touched — the URLs and the Conversation
    /// value are passed in as arguments. (`static` alone inherits the
    /// enclosing class's MainActor isolation.)
    nonisolated private static func performWrite(
        conversation: Conversation,
        docsDir: URL,
        documentsRoot: URL,
        encRoot: URL,
        workspaceRoot: URL
    ) {
        guard conversation.privacy == .normal,
              !PrivacyRegistry.shared.isPrivate(conversation.id) else {
            return
        }
        let scrubbed = ConversationExporter.scrubSensitiveContent(conversation)
        let markdown = render(scrubbed)
        let slug = slug(for: scrubbed)
        let docFilename = "\(slug).md"
        let encFilename = "\(slug).md.enc"

        // 1. Documents copy — plaintext, user-readable.
        writePlaintext(markdown: markdown, filename: docFilename, to: documentsRoot, workspaceRoot: workspaceRoot)
        // Keep the older `ChatHistory/` directory too so anything that
        // pointed at the chatHistoryURL still finds a copy — cheap, and
        // guarantees no regression for agents that already knew the
        // path. (One debounced write, two fsync — negligible cost.)
        if docsDir.path != documentsRoot.path {
            writePlaintext(markdown: markdown, filename: docFilename, to: docsDir, workspaceRoot: workspaceRoot)
        }

        // 2. Credentials copy — AES-256-GCM encrypted, for `history_read`.
        writeEncrypted(markdown: markdown, filename: encFilename, to: encRoot, workspaceRoot: workspaceRoot)
    }

    // MARK: - Plaintext write

    nonisolated private static func writePlaintext(markdown: String, filename: String, to dir: URL, workspaceRoot: URL) {
        do {
            let url = dir.appendingPathComponent(filename, isDirectory: false)
            try WorkspaceSafeWriter.writeString(
                markdown,
                to: url,
                workspaceRoot: workspaceRoot,
                permissions: 0o600
            )
        } catch {
            BiscuitsLog.storage.warning(
                "ChatHistoryMarkdownExporter: plaintext write failed — \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Encrypted write

    /// Encrypt the markdown with the workspace master key and write to
    /// `<workspace>/Credentials/ChatHistory/<slug>.md.enc`. Note:
    /// `SettingsEncryption.encrypt(_:)` returns a base64 string prefixed
    /// with `ENC:` — we strip the prefix before writing raw ciphertext
    /// bytes, keeping the on-disk file self-contained (no mixed text/binary).
    nonisolated private static func writeEncrypted(markdown: String, filename: String, to dir: URL, workspaceRoot: URL) {
        do {
            let key = SettingsEncryption.masterKey()
            let sealed = try AES.GCM.seal(Data(markdown.utf8), using: key)
            guard let combined = sealed.combined else {
                BiscuitsLog.storage.warning("ChatHistoryMarkdownExporter: AES seal produced nil combined blob")
                return
            }
            let url = dir.appendingPathComponent(filename, isDirectory: false)
            try WorkspaceSafeWriter.write(
                combined,
                to: url,
                workspaceRoot: workspaceRoot,
                permissions: 0o600
            )
        } catch {
            BiscuitsLog.storage.warning(
                "ChatHistoryMarkdownExporter: encrypted write failed — \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Rendering
    //
    // Frontmatter (YAML-style) so `history_read` can filter without
    // parsing the whole body. Per-message sections use the same `## Role`
    // heading convention as `ChatAutoSaver.renderMarkdown` so any tool that
    // already understands our chat markdown format works against both
    // copies.

    nonisolated static func render(_ conversation: Conversation) -> String {
        let safeConversation = ConversationExporter.scrubSensitiveContent(conversation)
        let iso8601 = makeISO8601Formatter()
        let displayDate = makeDisplayDateFormatter()
        var out: [String] = []

        // YAML frontmatter — indexable by any Markdown tooling.
        out.append("---")
        out.append("id: \(safeConversation.id.uuidString)")
        out.append("title: \(escapeYAML(safeConversation.title))")
        out.append("created: \(iso8601.string(from: safeConversation.createdAt))")
        out.append("updated: \(iso8601.string(from: safeConversation.updatedAt))")
        if let platform = safeConversation.sourcePlatform {
            out.append("source: \(escapeYAML(platform))")
        }
        out.append("messageCount: \(safeConversation.messages.count)")
        // Provide a model hint — the LAST assistant metadata's modelUsed
        // is a reasonable single-field summary for multi-turn chats.
        let lastModel = safeConversation.messages
            .compactMap { $0.metadata?.modelUsed }
            .last ?? "unknown"
        out.append("model: \(escapeYAML(lastModel))")
        out.append("---")
        out.append("")

        // Title-as-H1 for easier reading in Markdown viewers.
        out.append("# \(safeConversation.title)")
        out.append("")
        out.append("_Started: \(displayDate.string(from: safeConversation.createdAt))_")
        out.append("_Updated: \(displayDate.string(from: safeConversation.updatedAt))_")
        out.append("")
        out.append("---")
        out.append("")

        for msg in safeConversation.messages {
            let tsLabel = displayDate.string(from: msg.timestamp)
            switch msg.role {
            case .user:
                out.append("## User · \(tsLabel)")
                out.append("")
                let body = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty { out.append(body); out.append("") }
            case .assistant:
                out.append("## Assistant · \(tsLabel)")
                out.append("")
                let body = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty { out.append(body); out.append("") }
                if let calls = msg.toolCalls, !calls.isEmpty {
                    out.append("**Tool calls:**")
                    for call in calls {
                        let safeArgs = Redactor.scrubToolCallArguments(
                            toolName: call.name,
                            arguments: call.arguments
                        )
                        let args = safeArgs
                            .map { (k, v) -> String in "\(k): \(v.description)" }
                            .sorted()
                            .joined(separator: ", ")
                        out.append("- `\(call.name)(\(args))`")
                    }
                    out.append("")
                }
            case .system:
                out.append("## System · \(tsLabel)")
                out.append("")
                let body = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty { out.append(body); out.append("") }
            case .tool:
                let name = msg.toolResult.map { _ in "Tool Result" } ?? "Tool"
                out.append("## \(name) · \(tsLabel)")
                out.append("")
                if let result = msg.toolResult {
                    out.append(result.isError ? "**Error:**" : "**Output:**")
                    out.append("```")
                    out.append(Redactor.scrub(result.content))
                    out.append("```")
                    out.append("")
                }
            }
        }

        return out.joined(separator: "\n")
    }

    // MARK: - Slug

    /// Build the filename for this conversation's Markdown export. Uses
    /// `<first-60-chars-of-title>-<short-id>.md` so concurrent chats with
    /// identical titles don't collide.
    nonisolated static func slug(for conversation: Conversation) -> String {
        let rawTitle = conversation.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleSlug = slugifyTitle(rawTitle.isEmpty ? "conversation" : rawTitle)
        // Short id: first 8 chars of the UUID, uppercase — disambiguates
        // but keeps the filename short.
        let idSuffix = String(conversation.id.uuidString.prefix(8))
        let trimmedSlug = titleSlug.prefix(60)
        return "\(trimmedSlug)-\(idSuffix)"
    }

    nonisolated private static func slugifyTitle(_ raw: String) -> String {
        var out = ""
        var lastWasSeparator = false
        for scalar in raw.unicodeScalars {
            let ch = Character(scalar)
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                lastWasSeparator = false
            } else if ch == " " || ch == "-" || ch == "_" {
                if !lastWasSeparator { out.append("-") }
                lastWasSeparator = true
            }
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return out.isEmpty ? "conversation" : out
    }

    // MARK: - YAML escape

    nonisolated private static func escapeYAML(_ raw: String) -> String {
        // Simple scalar escape: quote if the value contains `:`, `#`, a
        // leading dash, or a control character. Inside quotes, `"` and
        // `\` get backslash-escaped.
        let needsQuoting = raw.contains(":") || raw.contains("#")
            || raw.hasPrefix("-") || raw.contains("\n") || raw.contains("\r")
        if !needsQuoting { return raw }
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "")
        return "\"\(escaped)\""
    }

    // MARK: - Formatters

    nonisolated private static func makeISO8601Formatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }

    nonisolated private static func makeDisplayDateFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }
}
