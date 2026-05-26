// ToolDraftStore.swift — In-flight tool drafts for the self-learn flow.
// Location: Sources/Biscuits/v2/Agent/SelfLearn/
//
// Killer Feature 1 — `self_learn` (see Killerfeature1.md §4.2).
//
// What this file is
// -----------------
// A `@MainActor` ObservableObject that holds the agent's in-flight
// `CustomToolManifest` drafts. Building one tool can span multiple turns:
//   1. Agent calls `self_learn_propose_tool` → draft enters `.proposed`
//      (or `.awaitingCredentials` if the manifest declares secrets).
//   2. User provides credentials via the capture sheet → each
//      `SecretRequirement` flips to `captured = true`.
//   3. Agent calls `self_learn_install_tool` → draft moves to `.installed`
//      and `CustomToolManager` registers the manifest.
//
// Between proposal and install the draft must survive across turns AND
// across app restarts (the user might quit Biscuits halfway through
// granting credentials). That's the persistence requirement this store
// fulfils — the alternative of holding drafts only in memory loses the
// half-finished work on every relaunch.
//
// Where data lives
// ----------------
// `<workspace>/.biscuits/tool_drafts.json`. Lives inside the workspace
// (not Application Support) so it travels with the workspace folder if
// the user moves it. The hidden `.biscuits/` directory is provisioned by
// `WorkspaceProvisioner` (the project guardrails fix #53), but this store defensively
// `createDirectory(withIntermediateDirectories: true)` before every
// write — both to be robust against an externally-deleted directory and
// to make the store standalone-testable without the full provisioner
// chain.
//
// Persistence is via `BiscuitsStorage.makeEncoder()` / `makeDecoder()`
// (the codebase-wide JSON convention: ISO-8601 dates, sorted keys,
// pretty-printed). Atomic writes follow the canonical drift-fix #91
// pattern: `umask(0o077)` narrow + `defer { umask(oldMask) }` restore +
// belt-and-suspenders `setAttributes 0o600`. Drafts can carry the agent's
// freeform reasoning trace which may include any text the user pasted
// into chat — treating the file as 0644 even briefly would mirror the
// audit-fix-#91 leak class, so this store opts in to the same posture
// as every other persistence sink in v2.
//
// Threading
// ---------
// `@MainActor` because callers are the `self_learn_*` tool dispatchers
// (which run on the main actor) and the SwiftUI drafts view (Phase F)
// will bind directly to `@Published var drafts`. The class is not safe
// to call off the main actor — the `@MainActor` isolation is the
// synchronization mechanism, no internal locks are taken.
//
// Relationship to Phases A / B / D / E / F
// ----------------------------------------
// Phase C (this file lands) provides the standalone store. There is no
// caller yet — `AppCoordinator` constructs an instance in Phase E. Phase
// D adds the credential capture sheet that mutates draft secrets via
// `markCredentialCaptured`. Phase F adds a Settings view that observes
// `drafts` to render the "what's the agent built / half-built?" panel.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Persisted types

/// One missing-secret declaration on a draft. `captured` flips to `true`
/// once the user has supplied the value via the credential capture sheet
/// (Phase D). `name` matches `CustomToolAuth.header` for `apiKey` auth or
/// the `keyName` inside `SecretSource.workspaceAgentTools(keyName:)` for
/// `bearer` auth — that linkage is what lets `CustomHTTPToolBridge` find
/// the right ciphertext at HTTP-request time.
struct SecretRequirement: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var hint: String
    var captured: Bool

    init(id: UUID = UUID(), name: String, hint: String, captured: Bool = false) {
        self.id = id
        self.name = name
        self.hint = hint
        self.captured = captured
    }
}

/// Lifecycle stage of a `ToolDraft`. Mutating methods on `ToolDraftStore`
/// transition between these values:
///   `.proposed` → `.awaitingCredentials` once a secret requirement is
///       added (or initially if `requiredSecrets` is non-empty)
///   `.awaitingCredentials` → `.ready` once every requirement is captured
///   `.ready` → `.installed` once `CustomToolManager.install` succeeds
///   any → `.discarded` on explicit removal
enum DraftStatus: String, Codable, Equatable {
    /// Freshly drafted, no missing secrets.
    case proposed
    /// At least one `SecretRequirement.captured == false`.
    case awaitingCredentials
    /// All declared secrets have been captured. `self_learn_install_tool`
    /// is permitted to proceed.
    case ready
    /// `CustomToolManager.install` has registered the manifest. Drafts in
    /// this state are kept indefinitely so the SelfLearnDraftsView (Phase
    /// F) can show install history.
    case installed
    /// Explicitly removed by the agent via `self_learn_discard_draft`. The
    /// store deletes discarded drafts outright on `discard(...)`; this
    /// case exists for completeness but should not appear on disk.
    case discarded
}

/// One in-flight tool draft. `id` becomes `manifest.id` on install — the
/// store rejects duplicate IDs at `create(...)` time so the eventual
/// install always lands on a fresh slug.
struct ToolDraft: Codable, Identifiable, Equatable {
    let id: String
    var manifest: CustomToolManifest
    var requiredSecrets: [SecretRequirement]
    var status: DraftStatus
    var createdAt: Date
    var lastUpdatedAt: Date
    /// Freeform agent reasoning trace. Capped at 4096 Characters on every
    /// persist (truncation operates on Swift `String.prefix`, which is
    /// grapheme-aware — slightly looser than a strict 4096-byte cap but
    /// avoids splitting an emoji or combining mark mid-character; same
    /// posture `SkillStore` uses for its body caps per the project guardrails).
    var notes: String

    init(
        id: String,
        manifest: CustomToolManifest,
        requiredSecrets: [SecretRequirement] = [],
        status: DraftStatus = .proposed,
        createdAt: Date = Date(),
        lastUpdatedAt: Date = Date(),
        notes: String = ""
    ) {
        self.id = id
        self.manifest = manifest
        self.requiredSecrets = requiredSecrets
        self.status = status
        self.createdAt = createdAt
        self.lastUpdatedAt = lastUpdatedAt
        self.notes = notes
    }
}

// MARK: - Errors

/// Errors thrown by `ToolDraftStore`. `LocalizedError` so the
/// `errorDescription` surfaces cleanly when a tool dispatcher returns the
/// failure to the agent — the message is what the LLM sees, so they're
/// phrased as actionable feedback (what to do next) not just diagnostics.
enum ToolDraftStoreError: LocalizedError, Equatable {
    case duplicateID(String)
    case unknownDraft(String)
    case unknownSecret(draftID: String, secretName: String)
    case alreadyInstalled(String)

    var errorDescription: String? {
        switch self {
        case .duplicateID(let id):
            return "A draft with id '\(id)' already exists. Pick a different slug or call self_learn_discard_draft first."
        case .unknownDraft(let id):
            return "No draft with id '\(id)'. Call self_learn_list_drafts to see available drafts."
        case .unknownSecret(let draftID, let secretName):
            return "Draft '\(draftID)' has no secret requirement named '\(secretName)'."
        case .alreadyInstalled(let id):
            return "Draft '\(id)' is already installed and cannot be modified."
        }
    }
}

// MARK: - Store

/// Persistent collection of in-flight tool drafts.
///
/// All mutating methods (`create`, `update`, `markCredentialCaptured`,
/// `markInstalled`, `discard`) (a) update the affected draft's
/// `lastUpdatedAt = Date()`, (b) cap `notes` at 4096 Characters, (c)
/// persist the full list to disk, and (d) update `@Published var drafts`
/// so SwiftUI observers fire.
///
/// Threading: `@MainActor`-isolated. All callers must be on the main
/// actor. The class takes no internal locks — the actor isolation is the
/// only synchronization mechanism.
@MainActor
final class ToolDraftStore: ObservableObject {

    /// Current in-memory draft list. Mirrored to disk on every mutation.
    @Published private(set) var drafts: [ToolDraft] = []

    /// Workspace where the persisted JSON lives. Held weakly is not
    /// applicable here — the workspace handle outlives the store (it's
    /// owned by `AppCoordinator`), and we only ever read its `rootURL`,
    /// which is a value type by the time we're done with it.
    private let workspace: WorkspaceHandle

    /// Resolved at init from `workspace.rootURL` so every save/load uses
    /// the same canonical path. Caching the URL also avoids re-touching
    /// the `WorkspaceHandle` on every write.
    private let storeURL: URL

    /// Maximum `notes` length, in Swift `Character` count. See the doc
    /// comment on `ToolDraft.notes` for why this is grapheme-counted
    /// rather than byte-counted.
    private static let notesCharacterCap = 4096

    /// Drafts older than this — measured against `lastUpdatedAt`, not
    /// `createdAt` — are pruned at init unless `status == .installed`.
    /// 30 days is the same window `SelfLearningTrigger` uses for
    /// workflow-pattern aging, so the housekeeping cadences match.
    private static let pruneAge: TimeInterval = 30 * 86_400

    /// Construct the store, load any existing drafts from disk, and run
    /// the 30-day prune.
    ///
    /// - Throws: Only if the parent metadata directory cannot be created
    ///   (e.g. the workspace was deleted underneath us). Decode failures
    ///   on the existing drafts file are logged via `BiscuitsLog.plugin`
    ///   and ignored — the store starts with an empty list rather than
    ///   refusing to construct, which would brick the self-learn surface
    ///   for a single corrupted JSON.
    init(workspace: WorkspaceHandle) throws {
        self.workspace = workspace
        // `<workspace>/.biscuits/tool_drafts.json`. The `.biscuits/`
        // directory is provisioned at first-run time by
        // `WorkspaceProvisioner` per the project guardrails fix #53; we still
        // `createDirectory(...)` defensively in `persist()` before each
        // write so a manually-deleted directory doesn't break the store.
        let metadataDir = workspace.rootURL.appendingPathComponent(".biscuits", isDirectory: true)
        try FileManager.default.createDirectory(at: metadataDir, withIntermediateDirectories: true)
        self.storeURL = metadataDir.appendingPathComponent("tool_drafts.json", isDirectory: false)

        loadFromDisk()
        pruneStale()
    }

    // MARK: - Public API

    /// Persist a brand-new draft. Throws if the id is already present in
    /// the store (regardless of that existing draft's status — even an
    /// `.installed` draft blocks a new draft from claiming the same id,
    /// because the tool slug must be unique across `CustomToolManager`
    /// too).
    func create(_ draft: ToolDraft) throws {
        if drafts.contains(where: { $0.id == draft.id }) {
            throw ToolDraftStoreError.duplicateID(draft.id)
        }
        var stamped = draft
        stamped.lastUpdatedAt = Date()
        stamped.notes = String(stamped.notes.prefix(Self.notesCharacterCap))
        drafts.append(stamped)
        persist()
    }

    /// Replace an existing draft with the new value. Throws if the id is
    /// not present. Refuses to mutate `.installed` drafts (use
    /// `markInstalled` to transition INTO `.installed`, never out).
    func update(_ draft: ToolDraft) throws {
        guard let idx = drafts.firstIndex(where: { $0.id == draft.id }) else {
            throw ToolDraftStoreError.unknownDraft(draft.id)
        }
        if drafts[idx].status == .installed {
            throw ToolDraftStoreError.alreadyInstalled(draft.id)
        }
        var stamped = draft
        stamped.lastUpdatedAt = Date()
        stamped.notes = String(stamped.notes.prefix(Self.notesCharacterCap))
        drafts[idx] = stamped
        persist()
    }

    /// Mark a single secret requirement as captured. If this transition
    /// makes every requirement captured, the draft moves to `.ready`.
    /// Throws `.unknownDraft` or `.unknownSecret` when the lookup fails;
    /// `.alreadyInstalled` if the draft is already installed.
    func markCredentialCaptured(draftID: String, secretName: String) throws {
        guard let idx = drafts.firstIndex(where: { $0.id == draftID }) else {
            throw ToolDraftStoreError.unknownDraft(draftID)
        }
        if drafts[idx].status == .installed {
            throw ToolDraftStoreError.alreadyInstalled(draftID)
        }
        guard let secretIdx = drafts[idx].requiredSecrets.firstIndex(where: { $0.name == secretName }) else {
            throw ToolDraftStoreError.unknownSecret(draftID: draftID, secretName: secretName)
        }
        drafts[idx].requiredSecrets[secretIdx].captured = true
        // Auto-promote to `.ready` once every requirement has been
        // captured, so the install dispatcher can rely on `status` alone
        // without re-walking requiredSecrets.
        if drafts[idx].requiredSecrets.allSatisfy({ $0.captured }) {
            drafts[idx].status = .ready
        }
        drafts[idx].lastUpdatedAt = Date()
        drafts[idx].notes = String(drafts[idx].notes.prefix(Self.notesCharacterCap))
        persist()
    }

    /// Mark a draft as installed. Idempotent — calling on an already-
    /// installed draft is a no-op rather than an error, because the
    /// install dispatcher might retry on a transient register failure
    /// and we don't want the second call to throw.
    func markInstalled(draftID: String) throws {
        guard let idx = drafts.firstIndex(where: { $0.id == draftID }) else {
            throw ToolDraftStoreError.unknownDraft(draftID)
        }
        if drafts[idx].status == .installed {
            return
        }
        drafts[idx].status = .installed
        drafts[idx].lastUpdatedAt = Date()
        drafts[idx].notes = String(drafts[idx].notes.prefix(Self.notesCharacterCap))
        persist()
    }

    /// Remove a draft outright. Discarded drafts are deleted from the
    /// store (and from disk on next persist) — they do NOT linger in
    /// `.discarded` state. The `.discarded` enum case exists so a future
    /// soft-delete variant can be added without changing the model
    /// shape; today, calling this method just drops the entry.
    func discard(draftID: String) throws {
        guard let idx = drafts.firstIndex(where: { $0.id == draftID }) else {
            throw ToolDraftStoreError.unknownDraft(draftID)
        }
        drafts.remove(at: idx)
        persist()
    }

    /// Read the full draft list. Returned by value so callers can iterate
    /// without worrying about mutation during traversal.
    func all() -> [ToolDraft] {
        return drafts
    }

    /// Look up a single draft by id. Returns `nil` (not throws) when
    /// missing — callers commonly want to branch on existence (e.g.
    /// "create or update") and the optional shape makes that natural.
    func find(_ id: String) -> ToolDraft? {
        return drafts.first(where: { $0.id == id })
    }

    // MARK: - Private — persistence

    /// Decode existing drafts from disk into `drafts`. Logs and ignores
    /// any failure: missing file is normal (first run), JSON corruption
    /// is rare-but-possible (concurrent crash mid-write, manual edit,
    /// disk error). In every failure case we start with an empty list
    /// rather than throwing — the alternative is the self-learn surface
    /// being unusable until the user manually deletes the file, which is
    /// worse UX for a recoverable condition.
    private func loadFromDisk() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: storeURL.path) else {
            return
        }
        do {
            let data = try Data(contentsOf: storeURL)
            let decoded = try BiscuitsStorage.makeDecoder().decode([ToolDraft].self, from: data)
            self.drafts = decoded
        } catch {
            BiscuitsLog.plugin.error(
                "ToolDraftStore: failed to decode \(self.storeURL.path, privacy: .public): \(error.localizedDescription, privacy: .public). Starting with empty list."
            )
            self.drafts = []
        }
    }

    /// Drop drafts whose `lastUpdatedAt` is older than 30 days, EXCEPT
    /// `.installed` ones (which are kept indefinitely so the Settings
    /// view can show install history). If the prune actually removed
    /// anything, persist immediately so the on-disk file matches the
    /// in-memory state.
    private func pruneStale() {
        let cutoff = Date().addingTimeInterval(-Self.pruneAge)
        let before = drafts.count
        drafts.removeAll { draft in
            draft.status != .installed && draft.lastUpdatedAt < cutoff
        }
        let pruned = before - drafts.count
        if pruned > 0 {
            BiscuitsLog.plugin.info("ToolDraftStore: pruned \(pruned, privacy: .public) stale draft(s) older than 30 days.")
            persist()
        }
    }

    /// Write the in-memory `drafts` list to disk. Uses the canonical
    /// drift-fix #91 pattern: `umask(0o077)` narrow so the atomic-write
    /// temp file is born 0600, `defer` restores the prior umask, and a
    /// belt-and-suspenders `setAttributes 0o600` covers any pre-existing
    /// file overwrite path. Also defensively `createDirectory` the
    /// metadata directory in case it was deleted externally.
    ///
    /// Failures are logged but not thrown — the in-memory list is the
    /// source of truth for the running session, and the next mutation
    /// will retry the write. A failure mode where every persist throws
    /// (e.g. workspace volume read-only) would surface to the user via
    /// the Settings view showing drafts that don't survive relaunch;
    /// that's a louder signal than a silent throw at deep call depth.
    private func persist() {
        let fm = FileManager.default
        let parent = storeURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            BiscuitsLog.plugin.error(
                "ToolDraftStore: failed to create \(parent.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return
        }
        let data: Data
        do {
            data = try BiscuitsStorage.makeEncoder().encode(drafts)
        } catch {
            BiscuitsLog.plugin.error(
                "ToolDraftStore: failed to encode \(self.drafts.count, privacy: .public) draft(s): \(error.localizedDescription, privacy: .public)"
            )
            return
        }
        // Canonical TOCTOU defense — see audit fix #91 / #131 / etc.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        do {
            try data.write(to: storeURL, options: .atomic)
        } catch {
            BiscuitsLog.plugin.error(
                "ToolDraftStore: failed to write \(self.storeURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return
        }
        try? fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: storeURL.path
        )
    }
}
