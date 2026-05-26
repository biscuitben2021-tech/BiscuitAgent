import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Durable home for `DraftRun` objects. One JSON file per conversation lives
/// at `<workspace>/.biscuits/drafts/<conversationID>.json`; this store keeps
/// the active conversation's draft mirrored into `currentDraft` so the chat
/// view can bind to a single source of truth.
///
/// Disk I/O is funnelled through a private serial queue so two near-
/// simultaneous mutations cannot interleave their writes. The store is
/// `@MainActor`-isolated; mutations capture a value snapshot of the run on
/// the main actor and dispatch both encode + write to the background queue
/// so JSON serialization never lands on the UI run loop. Because the
/// queue is serial, save N's snapshot always lands on disk before save
/// N+1's snapshot, even if the in-memory state has moved on by then.
@MainActor
final class DraftRunStore: ObservableObject {

    /// The draft for the currently-active conversation. `nil` when there is
    /// no in-flight draft or before `loadForConversation` has been called
    /// for the active chat.
    @Published var currentDraft: DraftRun?

    /// `<root>/.biscuits/drafts/` — directory captured once at init so the
    /// background queue does not need to hop onto `@MainActor` to read the
    /// workspace handle.
    private let draftsDirectory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// Serial queue for disk I/O. `umask(2)` is process-global, so every
    /// write must run on this queue regardless of which store instance
    /// scheduled it — static so cross-instance serialization is preserved.
    private static let ioQueue = DispatchQueue(label: "com.biscuits.draftstore.io", qos: .utility)

    init(workspaceHandle: WorkspaceHandle) {
        // `WorkspaceHandle` is `@MainActor`; reading its URL on the main
        // actor here means the background queue never has to touch it.
        self.draftsDirectory = workspaceHandle.metadataURL
            .appendingPathComponent("drafts", isDirectory: true)
        self.encoder = BiscuitsStorage.makeEncoder(prettyPrinted: true)
        self.decoder = BiscuitsStorage.makeDecoder()
        let dir = draftsDirectory
        Self.ioQueue.async {
            try? FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    // MARK: - Lifecycle (drafting)

    /// Spin up a fresh `DraftRun` for `conversationID`, replace any prior
    /// draft for the same conversation, persist, and return the new run.
    @discardableResult
    func startNewDraft(conversationID: UUID, userGoal: String, messageID: UUID?) -> DraftRun {
        let run = DraftRun(
            conversationID: conversationID,
            status: .drafting,
            phases: [],
            userGoal: userGoal,
            messageID: messageID
        )
        currentDraft = run
        scheduleSave(run)
        BiscuitsLog.assistant.debug(
            "DraftRunStore: started draft \(run.id.uuidString, privacy: .public) for conversation \(conversationID.uuidString, privacy: .public)"
        )
        return run
    }

    /// Append `call` to the last pending phase. If no pending phase exists,
    /// open one using `phaseHint` (or fall back to a numbered placeholder).
    /// Touches `updatedAt` and persists.
    func appendToolCallToCurrentPhase(
        _ call: DraftToolCall,
        phaseHint: (name: String, summary: String)?
    ) {
        guard var run = currentDraft else { return }
        if run.phases.last?.status != .pending {
            let phaseName = phaseHint?.name ?? "Step \(run.phases.count + 1)"
            let phaseSummary = phaseHint?.summary ?? ""
            run.phases.append(DraftPhase(name: phaseName, summary: phaseSummary))
        }
        guard let lastIndex = run.phases.indices.last else { return }
        run.phases[lastIndex].toolCalls.append(call)
        run.updatedAt = Date()
        currentDraft = run
        scheduleSave(run)
    }

    /// Close the current pending phase (if any) and open a new one. The
    /// previous phase keeps its `pending` status — the new phase becomes
    /// the active append target for subsequent tool calls.
    func startNewPhase(name: String, summary: String) {
        guard var run = currentDraft else { return }
        run.phases.append(DraftPhase(name: name, summary: summary))
        run.updatedAt = Date()
        currentDraft = run
        scheduleSave(run)
    }

    /// Flip status from `.drafting` to `.awaitingReview`. No-op when the
    /// run is in any other state — protects against double-finalization
    /// when the agent emits a stop signal and `AssistantService` also calls
    /// this on its post-turn delegate path.
    func finalizeDrafting() {
        guard var run = currentDraft, run.status == .drafting else { return }
        run.status = .awaitingReview
        run.updatedAt = Date()
        currentDraft = run
        scheduleSave(run)
    }

    // MARK: - Lifecycle (review + execution)

    /// Update one phase. Status transitions are recorded as-is — validation
    /// of legal transitions belongs to the caller (router during playback,
    /// view-model on user input).
    func updatePhaseStatus(
        _ phaseID: UUID,
        _ status: DraftPhaseStatus,
        feedback: String? = nil,
        errorMessage: String? = nil
    ) {
        guard var run = currentDraft,
              let idx = run.phases.firstIndex(where: { $0.id == phaseID })
        else { return }
        run.phases[idx].status = status
        if let feedback = feedback { run.phases[idx].userFeedback = feedback }
        if let errorMessage = errorMessage { run.phases[idx].errorMessage = errorMessage }
        run.updatedAt = Date()
        currentDraft = run
        scheduleSave(run)
    }

    /// Stash the result of a single tool call back into the draft. Called
    /// during executor playback so the review card can show real output
    /// alongside the queued args.
    func updateToolCallResult(callID: String, result: ToolResultPayload) {
        guard var run = currentDraft else { return }
        for phaseIdx in run.phases.indices {
            if let callIdx = run.phases[phaseIdx].toolCalls.firstIndex(where: { $0.id == callID }) {
                run.phases[phaseIdx].toolCalls[callIdx].result = result
                run.phases[phaseIdx].toolCalls[callIdx].executedAt = Date()
                run.updatedAt = Date()
                currentDraft = run
                scheduleSave(run)
                return
            }
        }
    }

    /// Set the run-level status. Used by the playback driver to flip
    /// `.awaitingReview` -> `.executing` -> `.completed` / `.failed`.
    func updateRunStatus(_ status: DraftRunStatus) {
        guard var run = currentDraft else { return }
        run.status = status
        run.updatedAt = Date()
        currentDraft = run
        scheduleSave(run)
    }

    /// Drop the current draft entirely. Deletes the on-disk file and clears
    /// `currentDraft`. Used by the user-facing "Discard draft" button and by
    /// `startNewDraft` when a fresh draft replaces an abandoned one.
    func discardCurrentDraft() {
        let runID = currentDraft?.id
        guard let conversationID = currentDraft?.conversationID else {
            currentDraft = nil
            return
        }
        currentDraft = nil
        let url = fileURL(for: conversationID)
        Self.ioQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
        if let runID = runID {
            BiscuitsLog.assistant.debug(
                "DraftRunStore: discarded draft \(runID.uuidString, privacy: .public)"
            )
        }
    }

    // MARK: - Conversation switching

    /// Load the draft for `conversationID` from disk into `currentDraft`.
    /// Sets `currentDraft` to `nil` when no file exists. Decode failures
    /// are quarantined and logged; a corrupt file does NOT bounce the user
    /// out of the chat. If the active conversation has since switched
    /// (caller invoked `loadForConversation` again with a different id
    /// while this load was in flight), the result is discarded so a
    /// background read cannot clobber the fresh state.
    func loadForConversation(_ conversationID: UUID) {
        let url = fileURL(for: conversationID)
        let decoder = self.decoder
        currentlyLoadingConversationID = conversationID
        Self.ioQueue.async { [weak self] in
            let loaded = Self.readAndDecode(url: url, decoder: decoder)
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                guard self.currentlyLoadingConversationID == conversationID else { return }
                self.currentDraft = loaded
            }
        }
    }

    /// Tracks the most-recently-requested conversation so an out-of-order
    /// background load does not overwrite a newer one. Written and read
    /// only on the main actor.
    private var currentlyLoadingConversationID: UUID?

    /// One-shot lookup that does not touch `currentDraft`. Used by callers
    /// that need to peek without affecting the bound UI state (e.g. history
    /// sweeps, sanity checks).
    ///
    /// BUG FIX (foundation audit): the store is `@MainActor`-isolated, so a
    /// synchronous variant that called `Data(contentsOf:)` directly would
    /// block the main thread on a stat + read (the project guardrails anti-pattern #8
    /// territory). Make the call `async` and run the read off-main on the
    /// shared `ioQueue` so disk latency never lands on the UI run loop.
    func currentDraft(forConversation conversationID: UUID) async -> DraftRun? {
        let url = fileURL(for: conversationID)
        let decoder = self.decoder
        return await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                continuation.resume(returning: Self.readAndDecode(url: url, decoder: decoder))
            }
        }
    }

    /// One-shot directory scan for every persisted draft belonging to
    /// `conversationID`. The current layout stores at most one draft per
    /// conversation (file name == `<conversationID>.json`), so this returns
    /// a 0- or 1-element array; the API exists so a future "draft history"
    /// view can expand the layout without breaking callers.
    ///
    /// Same off-main rationale as `currentDraft(forConversation:)`.
    func allDraftsForConversation(_ conversationID: UUID) async -> [DraftRun] {
        if let run = await currentDraft(forConversation: conversationID) {
            return [run]
        }
        return []
    }

    // MARK: - Private

    private func fileURL(for conversationID: UUID) -> URL {
        draftsDirectory.appendingPathComponent("\(conversationID.uuidString).json")
    }

    /// Capture the run snapshot by value on the main actor (so encoded bytes
    /// match the state at-schedule-time), then encode + write on the I/O
    /// queue. BUG FIX (foundation audit): encoding on the main actor stalled
    /// the UI for large drafts (hundreds of queued tool calls with sizeable
    /// argument blobs) — `DraftRun` is a value type, so capturing it in the
    /// closure gives the queue a stable snapshot to encode at its own pace.
    private func scheduleSave(_ run: DraftRun) {
        let url = fileURL(for: run.conversationID)
        let runSnapshot = run
        let runID = run.id.uuidString
        let encoder = self.encoder
        Self.ioQueue.async {
            let data: Data
            do {
                data = try encoder.encode(runSnapshot)
            } catch {
                BiscuitsLog.storage.error(
                    "DraftRunStore.scheduleSave: encode failed for \(runID, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                return
            }
            Self.atomicWrite(data: data, to: url)
        }
    }

    /// Atomic write with `umask(0o077)` + belt-and-suspenders `0o600`
    /// posix-permissions — same discipline as `BiscuitsSettings.save`.
    /// Drafts carry user-input plus agent-generated commands that may
    /// reference sensitive paths, so the file must never be born world-
    /// readable.
    private static func atomicWrite(data: Data, to url: URL) {
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        do {
            try data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
        } catch {
            BiscuitsLog.storage.error(
                "DraftRunStore.atomicWrite: failed for \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Read + decode + corrupt-file quarantine. Mirrors the
    /// `BiscuitsSettings.load` pattern: decode failures rename the bad file
    /// to `<path>.corrupt-<timestamp>` so the user (or support) can recover
    /// the bytes while the live slot starts fresh.
    private static func readAndDecode(url: URL, decoder: JSONDecoder) -> DraftRun? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try decoder.decode(DraftRun.self, from: data)
        } catch {
            BiscuitsLog.storage.error(
                "DraftRunStore.readAndDecode: failed for \(url.path, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            if (error as? DecodingError) != nil {
                let stamp = ISO8601DateFormatter().string(from: Date())
                    .replacingOccurrences(of: ":", with: "-")
                let salvage = url.deletingLastPathComponent()
                    .appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp)")
                try? FileManager.default.copyItem(at: url, to: salvage)
                BiscuitsLog.storage.error(
                    "DraftRunStore.readAndDecode: copied corrupt draft to \(salvage.path, privacy: .public) for recovery"
                )
            }
            return nil
        }
    }
}
