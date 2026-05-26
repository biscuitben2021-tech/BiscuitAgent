import Foundation
import Combine

/// Subscribes to `ChatViewModel.$activeConversation` and writes a markdown
/// transcript (plus a JSON mirror) into the workspace every time the
/// conversation changes. Work is throttled to one write per 2 seconds per
/// conversation so we don't hammer the VM on every token during streaming.
///
/// Output layout (per conversation):
///
///   /root/Workspace/Chats/2026-04-06_Planning_roadmap.md
///   /root/Workspace/Chats/.json/<conversation-uuid>.json
///
/// The markdown file is the user-facing transcript (nice headings, tool calls
/// and results inline). The JSON mirror is what the app would restore from if
/// we ever add "import from VM" back — it's hidden inside a dotfolder so the
/// Files app listing stays clean.
@MainActor
final class ChatAutoSaver: ObservableObject {
    private let organizer: WorkspaceOrganizer
    private unowned let chatVM: ChatViewModel
    private unowned let settingsStore: BiscuitsSettingsStore

    private var cancellables: Set<AnyCancellable> = []
    /// Last-saved timestamp per conversation ID — used for debouncing.
    private var lastSaveAt: [UUID: Date] = [:]
    /// Work item for the trailing-edge save when the throttle window is hot.
    private var pendingSaves: [UUID: Task<Void, Never>] = [:]
    /// Cached filenames so rename doesn't create a second file.
    private var filenameCache: [UUID: String] = [:]

    private let throttleInterval: TimeInterval = 2.0

    init(chatVM: ChatViewModel, organizer: WorkspaceOrganizer, settingsStore: BiscuitsSettingsStore) {
        self.chatVM = chatVM
        self.organizer = organizer
        self.settingsStore = settingsStore
        subscribe()
    }

    // MARK: - Subscription

    private func subscribe() {
        chatVM.$activeConversation
            .compactMap { $0 }
            .removeDuplicates { lhs, rhs in
                // Only consider identity + updatedAt — drop ancillary re-publishes.
                lhs.id == rhs.id && lhs.updatedAt == rhs.updatedAt && lhs.messages.count == rhs.messages.count
            }
            .sink { [weak self] conversation in
                guard let self else { return }
                self.scheduleSave(for: conversation)
            }
            .store(in: &cancellables)
    }

    // MARK: - Throttled save

    private func scheduleSave(for conversation: Conversation) {
        guard settingsStore.settings.autoSaveChatsEnabled else { return }
        // Do not persist empty or private conversations. Private chats also
        // cancel any pending trailing-edge write that was queued while the
        // conversation was still normal.
        guard Self.shouldPersist(conversation) else {
            pendingSaves[conversation.id]?.cancel()
            return
        }

        let now = Date()
        if let last = lastSaveAt[conversation.id], now.timeIntervalSince(last) < throttleInterval {
            // Throttle hot — schedule a trailing save for after the window.
            pendingSaves[conversation.id]?.cancel()
            pendingSaves[conversation.id] = Task { [weak self] in
                let delay = UInt64((self?.throttleInterval ?? 2.0) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: delay)
                if Task.isCancelled { return }
                await self?.performSave(conversation: conversation)
            }
            return
        }

        // Cold window — save immediately.
        pendingSaves[conversation.id]?.cancel()
        pendingSaves[conversation.id] = Task { [weak self] in
            await self?.performSave(conversation: conversation)
        }
    }

    private func performSave(conversation: Conversation) async {
        // Capture the latest version of the conversation in case it mutated
        // while this task was waiting in the queue.
        let current = chatVM.activeConversation?.id == conversation.id
            ? (chatVM.activeConversation ?? conversation)
            : conversation
        guard Self.shouldPersist(current) else { return }

        // Scrub through the same canonical path manual exports use BEFORE
        // both the markdown render and the JSON mirror. Both autosave sinks
        // land in `<workspace>/Chats/...` and persist indefinitely, so they
        // must share ConversationExporter/Redactor coverage exactly.
        let redacted = Self.redactCredentialsGated(current)

        let markdown = Self.renderMarkdown(redacted)
        let filename = filenameForConversation(redacted)

        do {
            _ = try await organizer.saveText(
                kind: .chat,
                filename: filename,
                content: markdown
            )
            // JSON mirror in the hidden subfolder. Encode the REDACTED copy
            // so the JSON sink lands scrubbed bytes too.
            if let data = try? BiscuitsStorage.makeEncoder().encode(redacted),
               let json = String(data: data, encoding: .utf8) {
                _ = try? await organizer.saveChatJSON(
                    filename: "\(redacted.id.uuidString).json",
                    content: json
                )
            }
            lastSaveAt[redacted.id] = Date()
        } catch {
            BiscuitsLog.storage.error("ChatAutoSaver save failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Autosave privacy / redaction

    /// True only for conversations that may be written to the VM workspace
    /// autosave mirrors.
    nonisolated static func shouldPersist(_ conversation: Conversation) -> Bool {
        conversation.privacy == .normal
            && !PrivacyRegistry.shared.isPrivate(conversation.id)
            && !conversation.messages.isEmpty
    }

    /// Build a Conversation copy with persistent-export redaction applied.
    /// Kept under the historical name for existing tests/callers, but the
    /// implementation deliberately delegates to `ConversationExporter` so
    /// autosave, JSON export, Markdown export, and PDF export cannot drift.
    nonisolated static func redactCredentialsGated(_ conversation: Conversation) -> Conversation {
        ConversationExporter.scrubSensitiveContent(conversation)
    }

    // MARK: - Filename

    private func filenameForConversation(_ conversation: Conversation) -> String {
        // Memoize the filename per conversation so a rename mid-session
        // doesn't spawn a second file. First save wins for the lifetime of
        // the app run; on next launch a new filename is chosen.
        if let cached = filenameCache[conversation.id] { return cached }
        let dateString = Self.filenameDateFormatter.string(from: conversation.createdAt)
        let slug = Self.slugify(conversation.title)
        let base = "\(dateString)_\(slug)"
        let final = "\(base).md"
        filenameCache[conversation.id] = final
        return final
    }

    // MARK: - Markdown rendering

    nonisolated static func renderMarkdown(_ conversation: Conversation) -> String {
        var out: [String] = []
        out.append("# \(conversation.title)")
        out.append("")
        out.append("_Started: \(displayDateFormatter.string(from: conversation.createdAt))_")
        out.append("_Updated: \(displayDateFormatter.string(from: conversation.updatedAt))_")
        if let platform = conversation.sourcePlatform {
            out.append("_Source: \(platform)_")
        }
        out.append("")
        out.append("---")
        out.append("")

        for msg in conversation.messages {
            let roleLabel: String
            switch msg.role {
            case .user: roleLabel = "User"
            case .assistant: roleLabel = "Assistant"
            case .system: roleLabel = "System"
            case .tool: roleLabel = "Tool"
            }
            let tsLabel = displayDateFormatter.string(from: msg.timestamp)
            out.append("## \(roleLabel) · \(tsLabel)")
            out.append("")
            let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                out.append(trimmed)
                out.append("")
            }

            if let calls = msg.toolCalls, !calls.isEmpty {
                out.append("**Tool calls:**")
                for call in calls {
                    let args = call.arguments
                        .map { key, value in "\(key): \(value.description)" }
                        .sorted()
                        .joined(separator: ", ")
                    out.append("- `\(call.name)(\(args))`")
                }
                out.append("")
            }

            if let result = msg.toolResult {
                let label = result.isError ? "**Tool error:**" : "**Tool result:**"
                out.append(label)
                // Fence the result so multi-line tool output renders cleanly.
                out.append("```")
                out.append(result.content)
                out.append("```")
                out.append("")
            }

            if let atts = msg.metadata?.imageAttachments, !atts.isEmpty {
                out.append("**Attachments:**")
                for att in atts {
                    if let alt = att.altText, !alt.isEmpty {
                        out.append("- ![\(alt)](\(att.path))")
                    } else {
                        out.append("- ![](\(att.path))")
                    }
                }
                out.append("")
            }
        }

        return out.joined(separator: "\n")
    }

    // MARK: - Formatters

    nonisolated private static let filenameDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    nonisolated private static let displayDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    /// Strip characters that are awkward in filenames and collapse runs of
    /// whitespace / punctuation into underscores. Matches the sort of
    /// filenames a user would hand-type.
    nonisolated static func slugify(_ input: String) -> String {
        var slug = ""
        var lastWasSeparator = false
        for scalar in input.unicodeScalars {
            let ch = Character(scalar)
            if ch.isLetter || ch.isNumber {
                slug.append(ch)
                lastWasSeparator = false
            } else if ch == " " || ch == "-" || ch == "_" {
                if !lastWasSeparator { slug.append("_") }
                lastWasSeparator = true
            }
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if slug.isEmpty { slug = "conversation" }
        // Cap at 60 chars so the filename stays readable.
        if slug.count > 60 { slug = String(slug.prefix(60)) }
        return slug
    }
}
