import Foundation
#if canImport(Darwin)
import Darwin
#endif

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
    /// BUG FIX (audit 15, CRITICAL): toolCallIDs belonging to credentials-gated
    /// calls. Populated by `recordToolCall`; consulted by `finalize` to scrub
    /// matching tool-role messages inside `conversationAfter`. Fix #98 closed
    /// the leak in `recordedToolCalls[].result.content`, but the SAME turn is
    /// also serialized through `ReplaySnapshot.conversationAfter: Conversation`,
    /// whose `[Message]` includes tool-role messages whose `toolResult.content`
    /// holds the raw decrypted credential material. Without this scrub, the
    /// vault secret sits at rest in `Replays/<turnID>.json` even though the
    /// dedicated ledger has been redacted — exactly the threat fix #98 was
    /// authored to close, reachable through a parallel code path.
    private var gatedToolCallIDs: Set<String> = []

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
    ///
    /// **Credentials redaction.** Tool calls that read from the encrypted
    /// credentials vault (`credentials_*` family and `history_read` — see
    /// `AssistantToolRouter.isCredentialsGatedTool`) have their result body
    /// replaced with a fixed placeholder BEFORE the snapshot is persisted.
    /// The full, unredacted payload is what the model saw mid-turn, but
    /// writing it into the per-turn replay JSON (read/write anywhere in
    /// Application Support) would defeat the whole point of the vault —
    /// the decrypted secret would sit at rest on disk. Fix #75 sanitised
    /// `BiscuitsSettings` for the same class of leak; this closes the
    /// much bigger hole in `recordedToolCalls`.
    func recordToolCall(call: ToolCall, result: ToolResultPayload, durationMs: Double) {
        let storedResult: ToolResultPayload
        if AssistantToolRouter.isCredentialsGatedTool(call.name) && !result.isError {
            storedResult = ToolResultPayload(
                toolCallID: result.toolCallID,
                content: "[REDACTED FROM REPLAY — credentials-gated tool output]",
                isError: false
            )
            // Track the toolCallID so `finalize` can also scrub the matching
            // tool-role message inside `conversationAfter.messages`.
            gatedToolCallIDs.insert(result.toolCallID)
        } else {
            storedResult = result
        }
        // BUG FIX (C2-1, CRITICAL): scrub credentials-gated tool-call arguments
        // before persisting. `credentials_write` accepts a `value` argument that
        // is the raw secret — storing it verbatim in the replay JSON defeats the
        // vault's at-rest encryption. Sanitize by replacing every string-valued
        // argument with the redaction placeholder for gated tools; preserve
        // non-sensitive keys (name, reason) only as "[REDACTED]" so the replay
        // structure is still inspectable.
        let storedCall: ToolCall
        if AssistantToolRouter.isCredentialsGatedTool(call.name) {
            var sanitizedArgs: [String: ToolValue] = [:]
            for (k, _) in call.arguments {
                sanitizedArgs[k] = .string("[REDACTED FROM REPLAY — credentials-gated tool argument]")
            }
            storedCall = ToolCall(id: call.id, name: call.name, arguments: sanitizedArgs)
        } else {
            // BUG FIX (HIGH): non-gated tools that incidentally return tokens
            // (e.g. browser_fetch echoing an API key, custom_http_* leaking an
            // Authorization header, email_read with a verification token) were
            // stored verbatim. the project guardrails mandates that modern access-token
            // shapes are "scrubbed everywhere" via Redactor.scrub, independent
            // of conversation context. ConversationExporter already runs
            // Redactor.scrub on every message; ReplayStore must do the same.
            storedCall = ToolCall(id: call.id, name: call.name,
                                 arguments: call.arguments.mapValues { Redactor.scrub($0) })
        }
        // Scrub result content for non-gated tools (gated tools already have
        // the wholesale placeholder from above).
        let finalResult: ToolResultPayload
        if storedResult.content != "[REDACTED FROM REPLAY — credentials-gated tool output]" {
            finalResult = ToolResultPayload(
                toolCallID: storedResult.toolCallID,
                content: Redactor.scrub(storedResult.content),
                isError: storedResult.isError
            )
        } else {
            finalResult = storedResult
        }
        recordedCalls.append(RecordedToolCall(
            order: recordedCalls.count,
            call: storedCall,
            result: finalResult,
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
        // BUG FIX (audit 15, CRITICAL): scrub tool-role messages whose
        // toolCallID matches a credentials-gated call. Only the PERSISTED
        // copy is scrubbed — the live in-memory conversation handed to
        // the model mid-turn is untouched.
        let scrubbedAfter = redactCredentialsFromConversation(conversationAfter)
        let finalAssistant = scrubbedAfter.messages
            .last(where: { $0.role == .assistant && !$0.text.trimmedBiscuitsValue.isEmpty })
        // BUG FIX (HIGH): scrub userMessage for access-token patterns. A user
        // who pastes a key directly ("test this: sk-proj-...") would have it
        // stored verbatim in the snapshot's top-level `userMessage` field.
        let scrubbedUserMessage = Redactor.scrub(userMessage)
        return ReplaySnapshot(
            turnID: turnID,
            conversationID: conversationID,
            createdAt: startedAt,
            userMessage: scrubbedUserMessage,
            conversationBefore: conversationBefore,
            conversationAfter: scrubbedAfter,
            recordedToolCalls: recordedCalls,
            finalAssistantMessage: finalAssistant,
            context: context,
            durationMs: durationMs,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            note: nil
        )
    }

    /// Rebuild the conversation with credentials-gated tool messages replaced
    /// by the same placeholder used in `recordedToolCalls`. `AssistantMessage`
    /// is a struct with `let toolResult`, so we can't mutate in place — we
    /// emit a fresh `AssistantMessage` whose `text` and `toolResult.content`
    /// are the placeholder, preserving `toolCallID`, `role`, `timestamp`,
    /// and `provenance` so replay determinism isn't broken on shape.
    private func redactCredentialsFromConversation(_ convo: Conversation) -> Conversation {
        // BUG FIX (C2-2, CRITICAL): scan the ENTIRE conversation for credentials-
        // gated tool calls, not just those recorded during this turn. A prior turn
        // may have called `credentials_read` and the live in-memory conversation
        // still holds the unredacted result. Without this whole-history scan, Turn
        // N+1's snapshot leaks Turn N's credential material if Turn N+1 itself
        // doesn't call any gated tool (the old early-exit `guard` would return
        // the conversation untouched). Matches `ConversationExporter` lines 87-91.
        var allGatedIDs = gatedToolCallIDs
        for msg in convo.messages {
            if let toolCalls = msg.toolCalls {
                for tc in toolCalls where AssistantToolRouter.isCredentialsGatedTool(tc.name) {
                    allGatedIDs.insert(tc.id)
                }
            }
        }
        guard !allGatedIDs.isEmpty else { return convo }
        let toolPlaceholder = "[REDACTED FROM REPLAY — credentials-gated tool output]"
        let assistantPlaceholder = "[REDACTED FROM REPLAY — assistant text echoed after credentials-gated tool call]"
        var scrubbed = convo
        scrubbed.messages = convo.messages.map { msg -> AssistantMessage in
            // Arm 1 — tool-role result for a gated call: wholesale redact.
            if msg.role == .tool,
               let tr = msg.toolResult,
               allGatedIDs.contains(tr.toolCallID),
               !tr.isError {
                return AssistantMessage(
                    id: msg.id,
                    role: msg.role,
                    text: toolPlaceholder,
                    toolCalls: Self.scrubGatedToolCallArgs(msg.toolCalls, gatedIDs: allGatedIDs),
                    toolResult: ToolResultPayload(
                        toolCallID: tr.toolCallID,
                        content: toolPlaceholder,
                        isError: false
                    ),
                    timestamp: msg.timestamp,
                    metadata: msg.metadata,
                    provenance: msg.provenance
                )
            }
            // Arm 2 — assistant text after a gated call. the project guardrails mandates
            // this arm exists alongside the tool-role redaction. Apply the
            // canonical token scrubber AND a legacy-keyword sweep ("password",
            // "PEM", "private key", "Authorization: Bearer", "AWS_SECRET",
            // etc.). The token scrubber misses prose echoes like "the
            // password is hunter2" because no regex matches them; the
            // keyword sweep is the safety net. If anything matched, replace
            // the text wholesale so a partial match doesn't leave a
            // bisected secret half-redacted.
            if msg.role == .assistant {
                if Redactor.containsSensitiveContent(msg.text) {
                    return AssistantMessage(
                        id: msg.id,
                        role: msg.role,
                        text: assistantPlaceholder,
                        toolCalls: Self.scrubGatedToolCallArgs(msg.toolCalls, gatedIDs: allGatedIDs),
                        toolResult: msg.toolResult,
                        timestamp: msg.timestamp,
                        metadata: msg.metadata,
                        provenance: msg.provenance
                    )
                }
                // Also redact reasoningContent — DeepSeek-style providers
                // surface CoT that may echo the secret verbatim.
                if let reasoning = msg.reasoningContent {
                    if Redactor.containsSensitiveContent(reasoning) {
                        return AssistantMessage(
                            id: msg.id,
                            role: msg.role,
                            text: assistantPlaceholder,
                            toolCalls: Self.scrubGatedToolCallArgs(msg.toolCalls, gatedIDs: allGatedIDs),
                            toolResult: msg.toolResult,
                            timestamp: msg.timestamp,
                            metadata: msg.metadata,
                            provenance: msg.provenance
                        )
                    }
                }
            }
            // BUG FIX (C2-2): even if the message text didn't trigger
            // redaction, scrub any gated tool-call arguments it carries so
            // `credentials_write` `value` args don't leak through the
            // conversation snapshot.
            if let tcs = msg.toolCalls, tcs.contains(where: { AssistantToolRouter.isCredentialsGatedTool($0.name) }) {
                return AssistantMessage(
                    id: msg.id,
                    role: msg.role,
                    text: msg.text,
                    toolCalls: Self.scrubGatedToolCallArgs(msg.toolCalls, gatedIDs: allGatedIDs),
                    toolResult: msg.toolResult,
                    timestamp: msg.timestamp,
                    metadata: msg.metadata,
                    provenance: msg.provenance
                )
            }
            return msg
        }
        return scrubbed
    }

    /// BUG FIX (C2-2, CRITICAL): scrub arguments of credentials-gated tool
    /// calls embedded in conversation messages. The `toolCalls` array on
    /// assistant-role messages carries the original `call.arguments` dict —
    /// including the raw `value` from `credentials_write`. This helper
    /// replaces every string argument with a placeholder for gated tools.
    private static func scrubGatedToolCallArgs(_ toolCalls: [ToolCall]?, gatedIDs: Set<String>) -> [ToolCall]? {
        guard let calls = toolCalls else { return nil }
        return calls.map { tc in
            guard AssistantToolRouter.isCredentialsGatedTool(tc.name) else { return tc }
            var sanitized: [String: ToolValue] = [:]
            for (k, _) in tc.arguments {
                sanitized[k] = .string("[REDACTED FROM REPLAY — credentials-gated tool argument]")
            }
            return ToolCall(id: tc.id, name: tc.name, arguments: sanitized)
        }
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
        // TOCTOU guard (matches fixes #91/#103/#104/#110/#111/#112): the atomic
        // write creates a temp file at process umask (typically 0022 → 0644,
        // world-readable) BEFORE any chmod narrows it. Replay snapshots contain
        // full conversation transcripts, tool outputs, fetched web pages,
        // email bodies, and (on turns that bypass #98/#99 gating) could still
        // hold PII — narrow the birth mode to 0600 via umask wrap.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: url, options: .atomic)
        // Belt-and-suspenders for any pre-existing file being overwritten.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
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
    /// Returns a copy with every sensitive/credential-adjacent field blanked.
    /// Used by `ReplayStore` so persisted snapshots under `Replays/` never
    /// contain credentials or host-identifying configuration.
    ///
    /// The prior implementation only blanked `apiKey` and `googleClientID`
    /// and left `openAIClientID` (encrypted OAuth client ID added in
    /// audit #21), `apiBaseURL`, `specialInstructions`, and the whole
    /// `emailConfig` (IMAP/SMTP host + username) untouched. Those values
    /// were written straight into per-turn replay JSON, contradicting the
    /// doc comment in `ReplaySnapshot` that claims sensitive fields are
    /// "intentionally NOT recorded". Full sanitisation closes that leak
    /// at the source.
    ///
    /// Note: `BiscuitsProfile` entries live on `BiscuitsSettingsStore`
    /// (an @Published array), not on this value struct, and are not
    /// included in replay snapshots.
    func sanitizedForReplay() -> BiscuitsSettings {
        var copy = self
        // Root-level credential / host fields.
        copy.apiKey = ""
        copy.apiBaseURL = ""
        copy.googleClientID = ""
        copy.openAIClientID = ""
        copy.specialInstructions = ""
        // Email account — hosts and username can identify the user even
        // without the password (which is stored in Keychain, not here).
        copy.emailConfig = EmailAccountConfig()
        // BUG FIX (HIGH): additional fields that leak user identity,
        // infrastructure, and platform presence into replay snapshots.
        // SSH host configs (host/user/port, potentially private-key paths).
        copy.sshHosts = [:]
        // Security-scoped bookmarks encoding host paths.
        copy.workspaceFolderBookmarks = []
        // Agent network peer addresses.
        copy.agentNetworkPeers = []
        // User's pre-approved external destinations.
        copy.domainAllowlist = []
        // Host-control bundle IDs the user approved.
        copy.hostControlAllowedBundleIDs = []
        // Workspace root path is the user's literal home directory path.
        copy.workspaceRootPath = ""
        // Platform gateway settings contain per-platform user IDs and
        // channel IDs the user communicates with.
        copy.platformGateway = PlatformGatewaySettings()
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
