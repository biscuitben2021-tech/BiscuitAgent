import Foundation

// MARK: - Privacy Registry
//
// Process-wide map of conversation IDs to their privacy mode. Used by stores
// and services that don't carry the full `Conversation` value but still need
// to skip writes for ephemeral / incognito conversations.
//
// Why a registry instead of threading `privacy` through every API:
//   - `EditSnapshotStore.record` is called from VM tool providers that only
//     know the `conversationID` string.
//   - `AgentEventStore.log` is called from many sites with no conversation
//     handle at all (only an optional ID inside the event).
//   - `UserProfileStore` is an actor with no notion of "active conversation".
//
// The registry is the lowest-friction integration point: writers ask "is this
// ID private?" before persisting, and the chat layer keeps the registry in
// sync as conversations are created, loaded, and deleted.
//
// Thread-safe via `NSLock` so callers from any actor can query without an
// `await`. Conversation IDs are short-lived (max a few thousand entries even
// for power users), so the cost of the locked dictionary is negligible.

// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - Both mutable fields (`modes: [UUID: ConversationPrivacy]` and
//    `activeID: UUID?`) are read and written only inside methods that
//    enter `lock` first.
//  - Every accessor — `register`, `unregister`, `setActive`, `isPrivate`,
//    `isIncognito`, `current` — uses `lock.lock(); defer { lock.unlock() }`.
// All mutation is gated through the private `lock: NSLock`.
// Callers ranging from MainActor SwiftUI to background tool executors
// query this synchronously, so the NSLock posture is preferred over an
// actor that would force `await` at every read site.
final class PrivacyRegistry: @unchecked Sendable {
    static let shared = PrivacyRegistry()

    private let lock = NSLock()
    private var modes: [UUID: ConversationPrivacy] = [:]

    /// The conversation the user is currently driving from the chat UI. Used by
    /// stateless writers (like `UserProfileStore.appendMemory` called from a
    /// tool) that have no other way to know the originating conversation.
    /// Kept in sync by `ChatViewModel` whenever the active conversation changes
    /// and by `AssistantService` immediately before each turn.
    private var activeID: UUID?

    init() {}

    /// Register a conversation's privacy mode. Pass `.normal` to clear an
    /// existing entry — keeps the dictionary from growing unboundedly when a
    /// formerly-private conversation is later normalized.
    func register(_ id: UUID, privacy: ConversationPrivacy) {
        lock.lock(); defer { lock.unlock() }
        if privacy == .normal {
            modes.removeValue(forKey: id)
        } else {
            modes[id] = privacy
        }
    }

    /// Drop an entry entirely (e.g. when a conversation is deleted).
    func unregister(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        modes.removeValue(forKey: id)
    }

    /// Look up the privacy mode for a conversation. Returns `.normal` for any
    /// ID that was never registered — the safe default for legacy data.
    func privacy(for id: UUID) -> ConversationPrivacy {
        lock.lock(); defer { lock.unlock() }
        return modes[id] ?? .normal
    }

    /// True when the conversation is `.ephemeral` or `.incognito`. Convenience
    /// for the (common) case where callers only care that *some* privacy mode
    /// is in effect.
    func isPrivate(_ id: UUID?) -> Bool {
        guard let id else { return false }
        lock.lock(); defer { lock.unlock() }
        return modes[id]?.isPrivate == true
    }

    /// True only when the conversation is `.incognito`.
    func isIncognito(_ id: UUID?) -> Bool {
        guard let id else { return false }
        lock.lock(); defer { lock.unlock() }
        return modes[id] == .incognito
    }

    /// String-keyed convenience for the many call sites (event store, edit
    /// capture) that hold a `conversationID: String?` rather than a UUID.
    func isPrivate(idString: String?) -> Bool {
        guard let s = idString, let id = UUID(uuidString: s) else { return false }
        return isPrivate(id)
    }

    /// String-keyed incognito check, mirror of `isPrivate(idString:)`.
    func isIncognito(idString: String?) -> Bool {
        guard let s = idString, let id = UUID(uuidString: s) else { return false }
        return isIncognito(id)
    }

    /// Set or clear the conversation the user is actively driving. Pass `nil`
    /// when no chat is in focus.
    func setActiveConversation(_ id: UUID?) {
        lock.lock(); defer { lock.unlock() }
        activeID = id
    }

    /// True when an active conversation is set and it is `.incognito`. Used by
    /// `UserProfileStore.appendMemory` to refuse writes from incognito chats
    /// without having to thread a conversation ID through every tool call.
    func isActiveIncognito() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let id = activeID else { return false }
        return modes[id] == .incognito
    }

    /// True when an active conversation is set and it is private (ephemeral or
    /// incognito).
    func isActivePrivate() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let id = activeID else { return false }
        return modes[id]?.isPrivate == true
    }

    /// Wipe the registry. Test-only convenience.
    func reset() {
        lock.lock(); defer { lock.unlock() }
        modes.removeAll()
        activeID = nil
    }
}
