import Foundation

// MARK: - Message

enum MessageRole: String, Codable { case user, assistant, system, tool }

struct AssistantMessage: Identifiable, Codable, Equatable {
    let id: UUID
    let role: MessageRole
    /// Mutable so streaming deltas can be appended in place to the same message
    /// instance — see ChatViewModel.handleStreamingEvent.
    var text: String
    var toolCalls: [ToolCall]?
    let toolResult: ToolResultPayload?
    let timestamp: Date
    var metadata: MessageMetadata?

    init(id: UUID = UUID(), role: MessageRole, text: String, toolCalls: [ToolCall]? = nil,
         toolResult: ToolResultPayload? = nil, timestamp: Date = Date(), metadata: MessageMetadata? = nil) {
        self.id = id; self.role = role; self.text = text; self.toolCalls = toolCalls
        self.toolResult = toolResult; self.timestamp = timestamp; self.metadata = metadata
    }

    var isUser: Bool { role == .user }
    var isAssistant: Bool { role == .assistant }
    var hasToolCalls: Bool { !(toolCalls ?? []).isEmpty }

    /// Token estimate using NLTokenizer-based heuristic. Used by
    /// `ContextCompactor` to decide when a turn has pushed the running
    /// conversation past the compaction threshold without paying for a
    /// real tokenizer round-trip.
    var tokenEstimate: Int { TokenEstimator.estimateMessage(self) }
}

// MARK: - Tool Call / Result

struct ToolCall: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let arguments: [String: ToolValue]
    init(id: String = UUID().uuidString, name: String, arguments: [String: ToolValue]) {
        self.id = id; self.name = name; self.arguments = arguments
    }
}

struct ToolResultPayload: Codable, Equatable {
    let toolCallID: String
    let content: String
    let isError: Bool
    /// Transient flag set by `ToolResultCache` when this payload was served
    /// from a cache hit. Not persisted to JSON — the conversation history
    /// shouldn't care whether a tool result was fresh or cached on replay.
    /// `AssistantService` reads this to tag its event-store entry with
    /// `cached: true` and skip emitting a duplicate toolCall event.
    var cached: Bool
    init(toolCallID: String, content: String, isError: Bool = false, cached: Bool = false) {
        self.toolCallID = toolCallID; self.content = content; self.isError = isError
        self.cached = cached
    }

    private enum CodingKeys: String, CodingKey { case toolCallID, content, isError }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        toolCallID = try c.decode(String.self, forKey: .toolCallID)
        content = try c.decode(String.self, forKey: .content)
        isError = try c.decode(Bool.self, forKey: .isError)
        cached = false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(toolCallID, forKey: .toolCallID)
        try c.encode(content, forKey: .content)
        try c.encode(isError, forKey: .isError)
    }
}

enum ToolValue: Codable, Equatable, CustomStringConvertible {
    case string(String), number(Double), boolean(Bool), null
    /// Heterogeneous array. Needed for tools that take structured input
    /// (browser_fetch headers list, code_edit patch hunks, etc.) — without this
    /// case the bridges silently dropped any nested arrays.
    case array([ToolValue])
    /// Nested object. Same motivation as `.array`.
    case object([String: ToolValue])

    var description: String {
        switch self {
        case .string(let s): return s
        case .number(let n): return n.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(n)) : String(n)
        case .boolean(let b): return b ? "true" : "false"
        case .null: return "null"
        case .array(let arr):
            return "[" + arr.map(\.description).joined(separator: ", ") + "]"
        case .object(let dict):
            let inside = dict
                .sorted { $0.key < $1.key }
                .map { "\($0.key): \($0.value.description)" }
                .joined(separator: ", ")
            return "{" + inside + "}"
        }
    }
    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    var intValue: Int? { if case .number(let n) = self { return Int(n) }; return nil }
    var doubleValue: Double? { if case .number(let n) = self { return n }; return nil }
    var boolValue: Bool? { if case .boolean(let b) = self { return b }; return nil }
    var arrayValue: [ToolValue]? { if case .array(let a) = self { return a }; return nil }
    var objectValue: [String: ToolValue]? { if case .object(let d) = self { return d }; return nil }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let n = try? c.decode(Double.self) { self = .number(n); return }
        if let b = try? c.decode(Bool.self) { self = .boolean(b); return }
        if let arr = try? c.decode([ToolValue].self) { self = .array(arr); return }
        if let obj = try? c.decode([String: ToolValue].self) { self = .object(obj); return }
        if c.decodeNil() { self = .null; return }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported value")
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .boolean(let b): try c.encode(b)
        case .null: try c.encodeNil()
        case .array(let arr): try c.encode(arr)
        case .object(let dict): try c.encode(dict)
        }
    }

    /// Convert this `ToolValue` into a Foundation `Any` suitable for
    /// `JSONSerialization`. Used by the request builders that hand-roll JSON
    /// for OpenAI / Anthropic / Gemini tool argument blobs.
    var jsonObject: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n
        case .boolean(let b): return b
        case .null: return NSNull()
        case .array(let arr): return arr.map(\.jsonObject)
        case .object(let dict): return dict.mapValues { $0.jsonObject }
        }
    }

    /// Build a `ToolValue` from a Foundation `Any` (typically the output of
    /// `JSONSerialization.jsonObject(with:)`). Returns `.null` for unknown
    /// shapes rather than throwing — keeps the deserialize path forgiving.
    static func from(jsonObject: Any) -> ToolValue {
        if let s = jsonObject as? String { return .string(s) }
        if let b = jsonObject as? Bool { return .boolean(b) }
        if let n = jsonObject as? Double { return .number(n) }
        if let n = jsonObject as? Int { return .number(Double(n)) }
        if let n = jsonObject as? NSNumber {
            // NSNumber straddles Bool and Double in JSON; check the objCType.
            let typeChar = String(cString: n.objCType)
            if typeChar == "c" { return .boolean(n.boolValue) }
            return .number(n.doubleValue)
        }
        if jsonObject is NSNull { return .null }
        if let arr = jsonObject as? [Any] {
            return .array(arr.map(ToolValue.from(jsonObject:)))
        }
        if let dict = jsonObject as? [String: Any] {
            var out: [String: ToolValue] = [:]
            for (k, v) in dict { out[k] = ToolValue.from(jsonObject: v) }
            return .object(out)
        }
        return .null
    }
}

struct ImageAttachment: Codable, Equatable {
    let path: String
    let altText: String?
    init(path: String, altText: String? = nil) {
        self.path = path; self.altText = altText
    }
}

struct MessageMetadata: Codable, Equatable {
    var modelUsed: String?
    var tokensUsed: Int?
    var latencyMs: Double?
    var appUsed: String?
    var imageAttachments: [ImageAttachment]?
    var inputTokens: Int?
    var outputTokens: Int?
    var sourcePlatform: String?       // "telegram", "discord", etc. — nil for native UI
    var platformMessageID: String?    // original message ID on the platform
    /// Anthropic prompt-cache write counter — input tokens billed at the (more
    /// expensive) cache-write rate when a fresh cache entry was created this turn.
    var cacheCreationInputTokens: Int?
    /// Anthropic prompt-cache hit counter (or OpenAI `cached_tokens`) — input
    /// tokens served from cache at ~10% of the normal price. The "cache hit"
    /// metric in the audit panel is `cacheReadInputTokens / (inputTokens + cacheReadInputTokens)`.
    var cacheReadInputTokens: Int?
    /// Estimated USD cost of this assistant turn, computed by `CostGovernor` from
    /// the active pricing table. Nil for messages produced before the cost
    /// governor was wired in or for providers with no listed pricing.
    var costUSD: Double?
    /// Set to true when the message was produced (or its tool calls were executed)
    /// while shadow mode was active. The chat bubble uses this to render the
    /// dashed-border / "(would have)" treatment even after the run ends and
    /// shadow mode is toggled back off. Optional so existing persisted
    /// conversations decode unchanged.
    var wasShadow: Bool?
    /// Result of `GroundingChecker` for this message: "verified", "corrected",
    /// or "unknown". Drives the green pill / red correction note in the chat
    /// bubble. Nil for messages produced before grounding was wired in or
    /// when grounding mode is `off`.
    var groundingStatus: String?
    /// Human-readable correction note from the grounding checker. Non-nil
    /// only when `groundingStatus == "corrected"`.
    var groundingNote: String?
}

// MARK: - Streaming Events

/// Live events emitted by AssistantService while a model response is streaming.
/// Subscribers (ChatViewModel) use these to grow the in-progress assistant message
/// in place inside the conversation, instead of rendering a separate "fake" bubble
/// that swaps with the final message at the end of the stream.
enum StreamingEvent {
    /// A new assistant message has begun streaming. Subscribers should insert a
    /// placeholder `AssistantMessage(id: messageID, role: .assistant, text: "")`
    /// into the conversation so that subsequent `.contentDelta` events can append.
    case started(messageID: UUID)
    /// A fragment of text has arrived. The receiver appends `delta` to the message
    /// with the matching id.
    case contentDelta(messageID: UUID, delta: String)
    /// A tool call block has finished streaming and has its full arguments. The
    /// receiver attaches it to the in-progress message (informational — the call
    /// is also returned in the final AssistantMessage).
    case toolCallReady(messageID: UUID, call: ToolCall)
    /// Updated streaming metrics (token counts, tok/s). Receiver may republish.
    case metricsUpdate(StreamingMetrics)
    /// The assistant message has finished streaming. Receiver should mark the
    /// in-progress message as final.
    case done(messageID: UUID)
    /// A transient error triggered a retry. Receivers may show a non-blocking
    /// banner so the user knows the request is being re-attempted automatically.
    case retryProgress(attempt: Int, maxAttempts: Int, delaySeconds: Double)
}

// MARK: - Streaming Metrics

struct StreamingMetrics: Equatable {
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var totalTokens: Int { inputTokens + outputTokens }
    var startTime: Date = Date()
    var firstTokenTime: Date?
    /// Count of SSE text-delta chunks received so far. This is NOT an exact
    /// token count — each chunk may contain multiple tokens or partial tokens.
    /// Used as an approximation for progress display and streaming speed.
    var outputChunksSoFar: Int = 0
    /// Anthropic only — input tokens written to a fresh cache entry this turn.
    var cacheCreationInputTokens: Int = 0
    /// Anthropic prompt-cache hits / OpenAI `cached_tokens`. Driving the cache
    /// hit-rate counter in the tool audit panel.
    var cacheReadInputTokens: Int = 0

    var elapsedSeconds: Double { Date().timeIntervalSince(startTime) }
    var tokensPerSecond: Double {
        guard let first = firstTokenTime else { return 0 }
        let elapsed = Date().timeIntervalSince(first)
        return elapsed > 0 ? Double(outputChunksSoFar) / elapsed : 0
    }
    var timeToFirstToken: Double? {
        firstTokenTime.map { $0.timeIntervalSince(startTime) }
    }
}

// MARK: - Compacted History

/// One slice of conversation that ContextCompactor has folded into a summary.
/// The original turns are kept verbatim so the user can expand the
/// CompactionBanner in ChatView and (optionally) restore the conversation
/// back to its pre-compaction state.
struct CompactedSegment: Codable, Equatable, Identifiable {
    let id: UUID
    let compactedAt: Date
    /// The model-generated summary text (without the "[Compacted summary…]" tag).
    var summary: String
    /// The exact original messages that were replaced. Held verbatim so a
    /// banner-driven restore puts the conversation back exactly as it was.
    var originalMessages: [AssistantMessage]

    init(id: UUID = UUID(), compactedAt: Date = Date(),
         summary: String, originalMessages: [AssistantMessage]) {
        self.id = id
        self.compactedAt = compactedAt
        self.summary = summary
        self.originalMessages = originalMessages
    }
}

// MARK: - Conversation Privacy

/// Privacy mode for a conversation. Drives whether the conversation, its
/// derived data, and surrounding services persist or skip writes.
///
/// - `.normal`     — full persistence and side-effects (memory extraction,
///                   edit snapshots, event retention, self-critique).
/// - `.ephemeral`  — never persisted to `ConversationStore` after the session
///                   ends; `MemoryExtractor` skips the turn; no
///                   `EditSnapshotStore` entries are written.
/// - `.incognito`  — same as ephemeral, plus the conversation is stripped from
///                   `AgentEventStore` retention and `SelfCritiqueService` is
///                   disabled (no extra LLM calls). `UserProfileStore` refuses
///                   to write any memories.
enum ConversationPrivacy: String, Codable, Equatable, CaseIterable {
    case normal
    case ephemeral
    case incognito

    var isPrivate: Bool { self != .normal }

    var displayName: String {
        switch self {
        case .normal:    return "Normal"
        case .ephemeral: return "Ephemeral"
        case .incognito: return "Incognito"
        }
    }

    /// SF Symbol used in the conversation row badge + new-chat menu.
    var systemImage: String {
        switch self {
        case .normal:    return "bubble.left.fill"
        case .ephemeral: return "eye.slash.fill"
        case .incognito: return "lock.shield.fill"
        }
    }

    /// Human-readable explanation of what this mode skips. Used by the chat
    /// header indicator's hover tooltip.
    var explanation: String {
        switch self {
        case .normal:
            return "Normal conversation — persisted, memorized, and indexed."
        case .ephemeral:
            return "Ephemeral chat — not saved to disk, no memory extraction, no edit snapshots."
        case .incognito:
            return "Incognito chat — not saved, no memory, no edit snapshots, no event retention, no self-critique."
        }
    }
}

// MARK: - Conversation

struct Conversation: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var messages: [AssistantMessage]
    var profileID: UUID?
    var collaborationSession: CollaborationSession?
    var isPinned: Bool
    var folderName: String?
    var createdAt: Date
    var updatedAt: Date
    /// Platform identifier when this conversation was created from a chat gateway
    /// (e.g. "telegram", "slack", "discord", "whatsapp"). Nil means desktop or local web.
    var sourcePlatform: String?
    /// Each entry is one slice of older turns that ContextCompactor replaced
    /// with a summary message. Persisted alongside the conversation so the
    /// expand-banner / restore flows survive a relaunch. Nil = never compacted.
    var compactedHistory: [CompactedSegment]?
    /// When this conversation is a fork, points to the parent it branched from.
    /// The fork is seeded with the parent's history up to (and including)
    /// `forkedFromMessageID` and continues independently from that point.
    var parentID: UUID?
    /// The message in the parent conversation that this fork branched at.
    /// Nil for root conversations.
    var forkedFromMessageID: UUID?
    /// Privacy mode for this conversation. Defaults to `.normal` so JSON
    /// records that pre-date the privacy field still decode as full-persistence
    /// chats — see the custom `init(from:)` below.
    var privacy: ConversationPrivacy

    init(id: UUID = UUID(), title: String = "New Conversation", messages: [AssistantMessage] = [],
         profileID: UUID? = nil, collaborationSession: CollaborationSession? = nil,
         isPinned: Bool = false, folderName: String? = nil,
         createdAt: Date = Date(), updatedAt: Date = Date(),
         sourcePlatform: String? = nil,
         compactedHistory: [CompactedSegment]? = nil,
         parentID: UUID? = nil,
         forkedFromMessageID: UUID? = nil,
         privacy: ConversationPrivacy = .normal) {
        self.id = id; self.title = title; self.messages = messages
        self.profileID = profileID; self.collaborationSession = collaborationSession
        self.isPinned = isPinned; self.folderName = folderName
        self.createdAt = createdAt; self.updatedAt = updatedAt
        self.sourcePlatform = sourcePlatform
        self.compactedHistory = compactedHistory
        self.parentID = parentID
        self.forkedFromMessageID = forkedFromMessageID
        self.privacy = privacy
    }

    /// Custom decoder so older conversation JSON without the `privacy` field
    /// still loads (defaulting to `.normal`).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        self.messages = try c.decode([AssistantMessage].self, forKey: .messages)
        self.profileID = try c.decodeIfPresent(UUID.self, forKey: .profileID)
        self.collaborationSession = try c.decodeIfPresent(CollaborationSession.self, forKey: .collaborationSession)
        self.isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        self.folderName = try c.decodeIfPresent(String.self, forKey: .folderName)
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        self.sourcePlatform = try c.decodeIfPresent(String.self, forKey: .sourcePlatform)
        self.compactedHistory = try c.decodeIfPresent([CompactedSegment].self, forKey: .compactedHistory)
        self.parentID = try c.decodeIfPresent(UUID.self, forKey: .parentID)
        self.forkedFromMessageID = try c.decodeIfPresent(UUID.self, forKey: .forkedFromMessageID)
        self.privacy = try c.decodeIfPresent(ConversationPrivacy.self, forKey: .privacy) ?? .normal
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, messages, profileID, collaborationSession, isPinned, folderName
        case createdAt, updatedAt, sourcePlatform, compactedHistory, parentID, forkedFromMessageID, privacy
    }

    /// True if this conversation was forked from another.
    var isFork: Bool { parentID != nil }

    var isEmpty: Bool { messages.isEmpty }
    var previewText: String {
        messages.last(where: { $0.role == .assistant })?.text
        ?? messages.last(where: { $0.role == .user })?.text
        ?? "Empty conversation"
    }

    mutating func append(_ msg: AssistantMessage) { messages.append(msg); updatedAt = Date() }
    mutating func autoTitle() {
        guard title == "New Conversation",
              let first = messages.first(where: { $0.role == .user })?.text else { return }
        let t = first.trimmedBiscuitsValue
        title = String(t.prefix(60)) + (t.count > 60 ? "…" : "")
    }
}

// MARK: - Conversation Store

actor ConversationStore {
    static let shared = ConversationStore()
    private let dir: URL
    private let searchIndex: ConversationSearchIndex

    init(
        base: URL = BiscuitsStorage.directory(named: "v2/Conversations"),
        searchIndex: ConversationSearchIndex = .shared
    ) {
        self.dir = base
        self.searchIndex = searchIndex
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    func save(_ c: Conversation) throws {
        // Privacy gate: ephemeral and incognito conversations never touch
        // the on-disk store. We also actively wipe any leftover JSON / FTS
        // entry — this matters when a conversation is *converted* to a
        // private mode mid-session: the prior `.normal` save would otherwise
        // remain on disk forever.
        guard c.privacy == .normal else {
            try? FileManager.default.removeItem(
                at: dir.appendingPathComponent("\(c.id.uuidString).json")
            )
            let id = c.id
            let index = searchIndex
            Task { await index.remove(id: id) }
            return
        }
        try BiscuitsStorage.makeEncoder().encode(c).write(to: dir.appendingPathComponent("\(c.id.uuidString).json"), options: .atomic)
        // Keep the FTS index in sync — fire-and-forget so a slow index write
        // never blocks the user-visible save path.
        let conversation = c
        let index = searchIndex
        Task { await index.index(conversation) }
    }
    func load(id: UUID) -> Conversation? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("\(id.uuidString).json")) else { return nil }
        return try? BiscuitsStorage.makeDecoder().decode(Conversation.self, from: d)
    }
    func loadAll(profileID: UUID? = nil) -> [Conversation] {
        let all = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles))?
            .filter { $0.pathExtension == "json" }
            .compactMap { try? Data(contentsOf: $0) }
            .compactMap { try? BiscuitsStorage.makeDecoder().decode(Conversation.self, from: $0) }
            .sorted { $0.updatedAt > $1.updatedAt } ?? []
        guard let profileID else { return all }
        // Conversations with no profileID (created before profiles) are shown for all profiles (backwards compat).
        return all.filter { $0.profileID == nil || $0.profileID == profileID }
    }
    func delete(id: UUID) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(id.uuidString).json"))
        let index = searchIndex
        Task { await index.remove(id: id) }
        PrivacyRegistry.shared.unregister(id)
    }

    // MARK: - Search

    /// Full-text search across every persisted conversation. The first call
    /// builds the FTS5 index lazily by walking the conversations directory;
    /// every subsequent `save()` keeps it incrementally up to date.
    func search(query: String, limit: Int = 50) async -> [SearchHit] {
        await searchIndex.search(query: query, limit: limit)
    }

    // MARK: - Export

    /// Output formats supported by `export(id:format:)`.
    enum ExportFormat: String, CaseIterable, Identifiable {
        case markdown, json, pdf
        var id: String { rawValue }

        var fileExtension: String {
            switch self {
            case .markdown: return "md"
            case .json:     return "json"
            case .pdf:      return "pdf"
            }
        }

        var displayName: String {
            switch self {
            case .markdown: return "Markdown"
            case .json:     return "JSON"
            case .pdf:      return "PDF"
            }
        }
    }

    enum ExportError: Error, LocalizedError {
        case notFound
        case renderFailed(String)

        var errorDescription: String? {
            switch self {
            case .notFound: return "Conversation not found"
            case .renderFailed(let why): return "Failed to render export: \(why)"
            }
        }
    }

    /// Materialized export — bytes plus a suggested filename. Callers persist
    /// the payload via `WorkspaceOrganizer` so it lands in
    /// `/root/Workspace/Exports/`.
    struct ExportPayload {
        let filename: String
        let data: Data
    }

    func export(id: UUID, format: ExportFormat) async throws -> ExportPayload {
        guard let conversation = load(id: id) else { throw ExportError.notFound }
        let filename = ConversationExporter.filename(for: conversation, format: format)
        do {
            let data = try ConversationExporter.render(conversation, as: format)
            return ExportPayload(filename: filename, data: data)
        } catch {
            throw ExportError.renderFailed(error.localizedDescription)
        }
    }
}
