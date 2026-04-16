import Foundation

// MARK: - Replay Snapshot
//
// `ReplayStore` captures everything an assistant turn touched so the same turn
// can be reproduced later — either visually (read-only scrub) or interactively
// (re-run with a modified user message). The snapshot is keyed by `turnID`,
// which is generated at the top of `AssistantService.send(...)` and threaded
// through the rest of the pipeline.
//
// Storage layout:
//   ~/Library/Application Support/Biscuits/v2/Replays/<turnID>.json
//
// One JSON file per turn. The store walks the directory at boot to enumerate
// available replays and prunes the oldest beyond `retentionLimit` to keep the
// directory bounded.

/// Frozen state of one assistant turn. Encodes everything needed to reproduce
/// the turn deterministically: the conversation as it was, the active agent
/// state, the tool catalog, the model/provider settings, every recorded tool
/// call result in order, and the final assistant message that was produced.
struct ReplaySnapshot: Codable, Identifiable, Equatable {
    let turnID: UUID
    let conversationID: UUID
    let createdAt: Date

    /// The user message that triggered this turn (verbatim, post-trim).
    let userMessage: String

    /// Conversation state BEFORE the user message was appended. Replay starts
    /// from this exact state when re-running with a modified prompt.
    let conversationBefore: Conversation

    /// Conversation state AFTER the entire turn finished — includes the user
    /// message, the assistant message, and any tool messages that were appended
    /// during the turn. Read-only scrub uses this as the canonical "what
    /// actually happened" view.
    let conversationAfter: Conversation

    /// Recorded tool calls in execution order, each paired with its raw result
    /// payload and timing data.
    let recordedToolCalls: [RecordedToolCall]

    /// Final assistant message. May be the last message in `conversationAfter`,
    /// stored separately for easy access by the read-only viewer.
    let finalAssistantMessage: AssistantMessage?

    /// Frozen agent context (persona, soul, memories, tool catalog, settings).
    let context: ReplayContext

    /// Wall-clock duration of the turn in milliseconds.
    let durationMs: Double?

    /// Token totals reported by the provider for the turn (sum across all
    /// model calls inside the loop).
    let inputTokens: Int?
    let outputTokens: Int?

    /// Free-form note attached after the fact ("this is the broken one").
    /// Editable from the replay viewer; nil by default.
    var note: String?

    var id: UUID { turnID }
}

// MARK: - Recorded Tool Call

/// One tool call from a turn — the call as the model sent it, the recorded
/// payload that came back, the timing, and a sequence index so a mocked replay
/// can serve recordings in the right order even if the model retries the same
/// tool name.
struct RecordedToolCall: Codable, Equatable, Identifiable {
    let order: Int
    let call: ToolCall
    let result: ToolResultPayload
    let durationMs: Double
    let timestamp: Date

    /// Stable identity for SwiftUI lists. Combines the order and the call id
    /// so a list of recordings with duplicate tool names still has unique ids.
    var id: String { "\(order)-\(call.id)" }
}

// MARK: - Replay Context

/// The non-conversation slice of agent state at the moment a turn started.
/// Captured from PersonaManager, CollaborationManager, UserProfileStore, the
/// tool router, and the settings store. Sensitive fields (api keys, oauth
/// tokens) are intentionally NOT recorded.
struct ReplayContext: Codable, Equatable {
    var activePersonaID: String?
    var activePersonaName: String?
    var activeCollaborationAgentID: String?
    var activeCollaborationAgentName: String?
    var soulContent: String?
    var memoriesContent: String?

    /// Names of every tool that was advertised to the model on this turn.
    var toolNames: [String]
    /// SHA256-style hash of the sorted tool name list. Cheap way for the
    /// viewer to flag "the tool catalog has changed since this snapshot".
    var toolCatalogHash: String

    /// JSON-encoded tool definitions exactly as they were sent to the model
    /// (one element per tool). Used by the mocked replay to advertise the
    /// same tool palette to the model so it sees an identical decision space.
    var toolDefinitionsJSON: [String]

    /// Sanitized model/provider settings — apiKey and OAuth fields blanked.
    var sanitizedSettings: BiscuitsSettings
}

// MARK: - Snapshot Builder

/// Mutable accumulator that lives for the duration of one `send(...)` call.
/// `AssistantService` instantiates one at the top of `send`, calls
/// `recordToolCall` after each tool runs, and finalizes it via
/// `ReplayStore.save(builder:)` at the end of the turn.
@MainActor
final class ReplaySnapshotBuilder {
    let turnID: UUID
    let conversationID: UUID
    let userMessage: String
    let conversationBefore: Conversation
    let context: ReplayContext
    private var recordedCalls: [RecordedToolCall] = []
    private let startedAt: Date

    init(
        turnID: UUID = UUID(),
        conversationID: UUID,
        userMessage: String,
        conversationBefore: Conversation,
        context: ReplayContext
    ) {
        self.turnID = turnID
        self.conversationID = conversationID
        self.userMessage = userMessage
        self.conversationBefore = conversationBefore
        self.context = context
        self.startedAt = Date()
    }

    /// Append a recorded tool call. Order is auto-assigned.
    func recordToolCall(call: ToolCall, result: ToolResultPayload, durationMs: Double) {
        recordedCalls.append(RecordedToolCall(
            order: recordedCalls.count,
            call: call,
            result: result,
            durationMs: durationMs,
            timestamp: Date()
        ))
    }

    /// Finalize into an immutable `ReplaySnapshot`. Called by AssistantService
    /// once the turn finishes (success or error).
    func finalize(conversationAfter: Conversation,
                  inputTokens: Int? = nil,
                  outputTokens: Int? = nil) -> ReplaySnapshot {
        let durationMs = Date().timeIntervalSince(startedAt) * 1000
        let finalAssistant = conversationAfter.messages
            .last(where: { $0.role == .assistant && !$0.text.trimmedBiscuitsValue.isEmpty })
        return ReplaySnapshot(
            turnID: turnID,
            conversationID: conversationID,
            createdAt: startedAt,
            userMessage: userMessage,
            conversationBefore: conversationBefore,
            conversationAfter: conversationAfter,
            recordedToolCalls: recordedCalls,
            finalAssistantMessage: finalAssistant,
            context: context,
            durationMs: durationMs,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            note: nil
        )
    }
}

// MARK: - Replay Store

/// Persists `ReplaySnapshot`s to disk and serves them back to the replay UI.
/// Thread-safe via actor isolation. Boot-time directory walk populates
/// `cachedIndex` so list views render instantly without re-reading every file.
actor ReplayStore {
    static let shared = ReplayStore()

    private let directory: URL
    /// Hard cap on stored snapshots. The oldest are pruned on every `save`.
    private let retentionLimit: Int
    /// Lightweight in-memory index mapped from turnID → header (used for the
    /// list view without paying the cost of decoding every file).
    private var cachedIndex: [ReplaySnapshotHeader] = []
    private var indexLoaded: Bool = false

    init(
        base: URL = BiscuitsStorage.directory(named: "v2/Replays"),
        retentionLimit: Int = 200
    ) {
        self.directory = base
        self.retentionLimit = retentionLimit
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    // MARK: - Save

    /// Persist a finalized snapshot. Returns the on-disk URL it was written to.
    @discardableResult
    func save(_ snapshot: ReplaySnapshot) throws -> URL {
        let url = directory.appendingPathComponent("\(snapshot.turnID.uuidString).json")
        let data = try BiscuitsStorage.makeEncoder().encode(snapshot)
        try data.write(to: url, options: .atomic)
        appendToIndex(snapshot)
        pruneIfNeeded()
        return url
    }

    /// Convenience: finalize a builder and persist in one step. Used by
    /// `AssistantService.send(...)`.
    @discardableResult
    func save(builder: ReplaySnapshotBuilder,
              conversationAfter: Conversation,
              inputTokens: Int? = nil,
              outputTokens: Int? = nil) async throws -> ReplaySnapshot {
        let snapshot = await MainActor.run {
            builder.finalize(
                conversationAfter: conversationAfter,
                inputTokens: inputTokens,
                outputTokens: outputTokens
            )
        }
        try save(snapshot)
        return snapshot
    }

    // MARK: - Load

    /// Decode a single snapshot by turnID.
    func load(turnID: UUID) throws -> ReplaySnapshot {
        let url = directory.appendingPathComponent("\(turnID.uuidString).json")
        let data = try Data(contentsOf: url)
        return try BiscuitsStorage.makeDecoder().decode(ReplaySnapshot.self, from: data)
    }

    /// Best-effort fuzzy lookup by partial UUID prefix. Used by the
    /// `/replay <id>` chat command so the user can paste a short prefix.
    func resolve(prefix: String) -> ReplaySnapshotHeader? {
        ensureIndexLoaded()
        let needle = prefix.lowercased()
        return cachedIndex.first { $0.turnID.uuidString.lowercased().hasPrefix(needle) }
    }

    /// All known snapshot headers, newest first. Lightweight — does NOT decode
    /// the full `ReplaySnapshot` body.
    func listHeaders() -> [ReplaySnapshotHeader] {
        ensureIndexLoaded()
        return cachedIndex
    }

    /// Headers belonging to a specific conversation, newest first.
    func headers(forConversation conversationID: UUID) -> [ReplaySnapshotHeader] {
        ensureIndexLoaded()
        return cachedIndex.filter { $0.conversationID == conversationID }
    }

    /// Delete a single snapshot.
    func delete(turnID: UUID) {
        let url = directory.appendingPathComponent("\(turnID.uuidString).json")
        try? FileManager.default.removeItem(at: url)
        cachedIndex.removeAll { $0.turnID == turnID }
    }

    // MARK: - Bundle Export

    /// Single-file export — wraps a snapshot in a `ReplayBundle` envelope so
    /// the consumer (developer triaging a bug report) can verify the bundle
    /// version and Biscuits build that produced it.
    func exportBundle(turnID: UUID) throws -> Data {
        let snapshot = try load(turnID: turnID)
        let bundle = ReplayBundle(
            bundleVersion: ReplayBundle.currentVersion,
            exportedAt: Date(),
            biscuitsVersion: ReplayBundle.shortBuildString,
            snapshot: snapshot
        )
        return try BiscuitsStorage.makeEncoder().encode(bundle)
    }

    /// Import a previously-exported bundle and persist its snapshot. Returns
    /// the imported snapshot. Throws on version mismatch or decode errors.
    @discardableResult
    func importBundle(_ data: Data) throws -> ReplaySnapshot {
        let bundle = try BiscuitsStorage.makeDecoder().decode(ReplayBundle.self, from: data)
        guard bundle.bundleVersion <= ReplayBundle.currentVersion else {
            throw ReplayError.bundleTooNew(bundle.bundleVersion)
        }
        try save(bundle.snapshot)
        return bundle.snapshot
    }

    // MARK: - Internals

    private func ensureIndexLoaded() {
        guard !indexLoaded else { return }
        indexLoaded = true
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let decoder = BiscuitsStorage.makeDecoder()
        var headers: [ReplaySnapshotHeader] = []
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let snapshot = try? decoder.decode(ReplaySnapshot.self, from: data) else {
                continue
            }
            headers.append(ReplaySnapshotHeader(snapshot: snapshot))
        }
        headers.sort { $0.createdAt > $1.createdAt }
        cachedIndex = headers
    }

    private func appendToIndex(_ snapshot: ReplaySnapshot) {
        ensureIndexLoaded()
        cachedIndex.removeAll { $0.turnID == snapshot.turnID }
        cachedIndex.insert(ReplaySnapshotHeader(snapshot: snapshot), at: 0)
    }

    private func pruneIfNeeded() {
        guard cachedIndex.count > retentionLimit else { return }
        let toDrop = cachedIndex.suffix(cachedIndex.count - retentionLimit)
        for header in toDrop {
            let url = directory.appendingPathComponent("\(header.turnID.uuidString).json")
            try? FileManager.default.removeItem(at: url)
        }
        cachedIndex = Array(cachedIndex.prefix(retentionLimit))
    }
}

// MARK: - Header

/// Lightweight header used in list views. Avoids decoding the full snapshot
/// body when all the UI needs is "what turn happened when, against which
/// conversation, with which model".
struct ReplaySnapshotHeader: Identifiable, Equatable {
    let turnID: UUID
    let conversationID: UUID
    let createdAt: Date
    let userMessagePreview: String
    let modelName: String
    let toolCallCount: Int
    let durationMs: Double?

    var id: UUID { turnID }

    init(snapshot: ReplaySnapshot) {
        self.turnID = snapshot.turnID
        self.conversationID = snapshot.conversationID
        self.createdAt = snapshot.createdAt
        let preview = snapshot.userMessage.trimmedBiscuitsValue
        self.userMessagePreview = preview.count > 80
            ? String(preview.prefix(80)) + "…"
            : preview
        self.modelName = snapshot.context.sanitizedSettings.resolvedModelName
        self.toolCallCount = snapshot.recordedToolCalls.count
        self.durationMs = snapshot.durationMs
    }
}

// MARK: - Bundle

/// Versioned export envelope. Wrapping the snapshot in a bundle gives us a
/// place to record the schema version and the Biscuits build that produced it
/// — both useful for debugging when an older snapshot can't be replayed by a
/// newer build.
struct ReplayBundle: Codable {
    static let currentVersion: Int = 1
    static var shortBuildString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(version)+\(build)"
    }

    let bundleVersion: Int
    let exportedAt: Date
    let biscuitsVersion: String
    let snapshot: ReplaySnapshot
}

// MARK: - Errors

enum ReplayError: LocalizedError {
    case snapshotNotFound(UUID)
    case bundleTooNew(Int)
    case toolDefinitionDecode(String)
    case noSnapshotForLiveReplay

    var errorDescription: String? {
        switch self {
        case .snapshotNotFound(let id):
            return "No replay snapshot found for turn \(id.uuidString.prefix(8))"
        case .bundleTooNew(let v):
            return "Replay bundle is version \(v) but this build only understands version \(ReplayBundle.currentVersion). Update Biscuits to import."
        case .toolDefinitionDecode(let msg):
            return "Failed to decode tool definitions from snapshot: \(msg)"
        case .noSnapshotForLiveReplay:
            return "Live replay needs at least one recorded turn to anchor against."
        }
    }
}

// MARK: - Mocked Replay Tool Provider

/// A `VMAppToolProvider` that advertises the *exact* tool definitions captured
/// in a `ReplaySnapshot` and serves the recorded results back when the model
/// calls them. Used by the mocked replay path to guarantee determinism — the
/// model sees the same tool palette it saw on the original turn, and every
/// matching call returns the same payload.
///
/// Mismatched calls (the model picked a tool that wasn't recorded, or called
/// the same tool more times than were recorded) return a clearly-labeled
/// `[replay-mock: ...]` payload so the user can see exactly where the new
/// run diverged from the original.
@MainActor
final class ReplayMockToolProvider: AgentToolProvider {
    static let mockAppID = "replay_mock"

    let appID: String = ReplayMockToolProvider.mockAppID
    let providedToolNames: [String]
    /// Conforms to AgentToolProvider so the router treats it as always-on
    /// infrastructure and bypasses the per-app `enabledAppIDs` filter — a
    /// throwaway router doesn't get a chance to enable apps in settings.
    let toolVersion: String = "replay-1.0.0"

    private let recordings: [RecordedToolCall]
    private let cachedToolDefinitions: [[String: Any]]
    /// Per-tool consumption pointer so repeated calls to the same tool name
    /// walk through the recordings in order.
    private var consumptionIndex: [String: Int] = [:]

    init(snapshot: ReplaySnapshot) {
        self.recordings = snapshot.recordedToolCalls
        self.providedToolNames = snapshot.context.toolNames

        // Decode the JSON-encoded tool definitions captured in the snapshot.
        // Anything that fails to round-trip is silently dropped — better to
        // serve a partial palette than crash the replay.
        var defs: [[String: Any]] = []
        for raw in snapshot.context.toolDefinitionsJSON {
            guard let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let dict = object as? [String: Any] else { continue }
            defs.append(dict)
        }
        self.cachedToolDefinitions = defs
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        cachedToolDefinitions
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let name = call.name
        let pointer = consumptionIndex[name] ?? 0
        let matches = recordings.filter { $0.call.name == name }
        if pointer < matches.count {
            consumptionIndex[name] = pointer + 1
            let recorded = matches[pointer]
            return ToolResultPayload(
                toolCallID: call.id,
                content: recorded.result.content,
                isError: recorded.result.isError
            )
        }
        return ToolResultPayload(
            toolCallID: call.id,
            content: "[replay-mock: no recorded result for \(name) (call #\(pointer + 1))]",
            isError: true
        )
    }

    /// AgentToolProvider conformance. The router never reaches this for
    /// `ReplayMockToolProvider` because our explicit `execute(_:)` above
    /// short-circuits the protocol extension's default. Implemented for
    /// completeness.
    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let call = ToolCall(name: input.toolName, arguments: input.parameters)
        let result = await execute(call)
        let metadata = AgentToolMetadata.measured(start: Date(), toolVersion: toolVersion)
        if result.isError {
            return .failure(
                AgentToolError(
                    code: "REPLAY_MOCK_MISS",
                    message: result.content,
                    retryable: false,
                    suggestedFix: nil
                ),
                metadata: metadata
            )
        }
        return .success(.text(result.content), metadata: metadata)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        "(replayed) \(call.name)"
    }

    func isReadOnly(_ toolName: String) -> Bool { true }
}

// MARK: - Settings Sanitizer

extension BiscuitsSettings {
    /// Returns a copy with API keys and OAuth client IDs blanked. Used by
    /// `ReplayStore` so persisted snapshots never contain credentials.
    func sanitizedForReplay() -> BiscuitsSettings {
        var copy = self
        copy.apiKey = ""
        copy.googleClientID = ""
        return copy
    }
}

// MARK: - Tool Definition Hash

enum ReplayToolHash {
    /// Stable hash of a tool name list. Not cryptographically strong — just a
    /// short fingerprint for the viewer to flag "the catalog has drifted".
    static func hash(toolNames: [String]) -> String {
        let joined = toolNames.sorted().joined(separator: "|")
        var h: UInt64 = 1469598103934665603
        for byte in joined.utf8 {
            h ^= UInt64(byte)
            h &*= 1099511628211
        }
        return String(h, radix: 16)
    }
}
