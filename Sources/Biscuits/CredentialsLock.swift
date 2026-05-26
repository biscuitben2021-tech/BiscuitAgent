// CredentialsLock.swift — Host-side gate for the workspace Credentials vault.
// Location: Sources/Biscuits/v2/
//
// Responsibilities (OS files plan §8):
//   1. Hold the current lock state: `.locked` vs `.unlocked(until:)`.
//   2. Surface a user-visible unlock prompt when the agent asks for a
//      credential read. The request is publish-only — the UI layer picks it
//      up via `@Published pendingRequest` and presents a modal; when the
//      user taps Allow / Deny, the UI calls `resolve(request:grant:)` which
//      resumes the awaiting continuation inside `requestUnlock`.
//   3. Auto-relock after the granted window expires, when the app resigns
//      active, or at the end of the current turn if
//      `settings.credentialsAutoRelockAfterTurn == true` (the default).
//   4. Mirror state into `WorkspaceHandle.credentialsLockState` so the
//      workspace's `resolveSubpath(_:containment:.credentialsOnly)` can
//      cheaply check unlock status without depending on the lock instance.
//
// Why in-process instead of XPC?
//
//   The OS plan §9.2 picks an XPC bridge as Option A for the credentials
//   flow. v2 ships as a single process today — the agent's shell runs as a
//   sandboxed subprocess via `sandbox-exec`, not a separate app. Since the
//   sandbox profile (§9.1, this patch) already denies `Credentials/` to the
//   subprocess, there is no "agent process" to trust/distrust: credential
//   reads happen in the host app regardless. Keeping the lock in-process
//   also avoids adding an XPC service target which would double the ship
//   surface for this pass.
//
//   If v2 ever splits off the shell into a true external process (XPC
//   service with a live mach port), this file is the exact shape a future
//   `AgentOSHostIPC.requestCredential(name:reason:)` façade would wrap.
//
// Threading:
//   @MainActor because the prompt lives in SwiftUI and we observe app
//   activation through NotificationCenter. The `readSecret` / `writeSecret`
//   helpers are async to match what a future XPC version would look like —
//   today they're one-hop trivially but the callsite won't have to change.

import Foundation
import AppKit
import CryptoKit

/// Surfaced by `writeSecret` (and `writeToolSecret`) when AES-GCM seal
/// succeeds but `SealedBox.combined` returns nil — a distinct error from
/// "vault is locked" so the user / logs reflect what actually happened
/// (nonce/tag packing failure, OOM during seal). Hoisted to file scope so
/// both the user-vault write path and the agent-tool-secret write path can
/// throw the same shape; previously inlined inside `writeSecret`.
struct CredentialSealFailed: LocalizedError {
    let name: String
    var errorDescription: String? {
        "Failed to encrypt credential '\(name)' (crypto error)."
    }
}

/// A pending request the UI needs to present to the user.
struct CredentialsUnlockRequest: Identifiable, Equatable {
    let id: UUID
    let reason: String
    /// Durations to offer in the prompt. In seconds. The suggested default
    /// is the user's `credentialsDefaultUnlockDuration` setting.
    let suggestedDurations: [TimeInterval]
    let defaultDuration: TimeInterval

    init(
        id: UUID = UUID(),
        reason: String,
        suggestedDurations: [TimeInterval] = [60, 300, 900, 3600],
        defaultDuration: TimeInterval = 300
    ) {
        self.id = id
        self.reason = reason
        self.suggestedDurations = suggestedDurations
        self.defaultDuration = defaultDuration
    }
}

/// The host app's credentials lock. There is exactly one of these per
/// workspace — owned by `AppCoordinator` and mirrored into
/// `WorkspaceHandle.credentialsLockState`.
@MainActor
final class CredentialsLock: ObservableObject {

    // MARK: - Published state

    @Published private(set) var state: CredentialsLockState = .locked {
        didSet { workspace.updateCredentialsLockState(state) }
    }

    /// The UI binds `sheet(item: $pendingRequest)` against this. Only one
    /// request is outstanding at a time — serialized by `requestUnlock`.
    @Published var pendingRequest: CredentialsUnlockRequest?

    // MARK: - Collaborators

    private let workspace: WorkspaceHandle
    private weak var settingsStore: BiscuitsSettingsStore?

    /// Single-flight continuation for the outstanding `requestUnlock` call.
    /// Filled in when a request enqueues, resumed when the user hits
    /// Allow/Deny or when the request is cancelled because the workspace
    /// goes away.
    private var pendingContinuation: CheckedContinuation<Bool, Never>?

    /// The auto-relock task; cancelled + restarted whenever we extend /
    /// shorten the unlock window.
    private var autoRelockTask: Task<Void, Never>?

    /// Observer token for `NSApplication.didResignActiveNotification`.
    /// Kept so we can remove on deinit if the lock ever outlives the app
    /// cycle.
    private var resignActiveObserver: NSObjectProtocol?

    // MARK: - Init

    init(workspace: WorkspaceHandle, settingsStore: BiscuitsSettingsStore?) {
        self.workspace = workspace
        self.settingsStore = settingsStore

        // Security belt: relock whenever the app resigns active so an
        // unattended machine doesn't leave the vault wide open.
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.relockNow()
            }
        }

        // Publish our initial state so the workspace mirror starts correct.
        workspace.updateCredentialsLockState(state)
    }

    deinit {
        if let token = resignActiveObserver {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Public API

    /// True while an `.unlocked(until:)` window is still valid. Re-checks
    /// the clock so a caller on the boundary of expiration gets the
    /// accurate answer without waiting for the relock task to fire.
    func isUnlocked() -> Bool {
        switch state {
        case .locked: return false
        case .unlocked(let until):
            if until <= Date() {
                // Expired between publisher fires — normalise and lock.
                relockNow()
                return false
            }
            return true
        }
    }

    /// Ask the user to unlock the vault. Returns true on grant, false on
    /// deny / cancel. Serialises requests: a second call while a prompt is
    /// showing awaits the prior prompt's outcome.
    ///
    /// - Parameter reason: One-line human-readable justification shown in
    ///   the prompt. Must already be sanitised — the caller is responsible
    ///   for trimming / length-capping.
    /// - Parameter duration: Requested unlock window in seconds. Capped
    ///   silently to `settings.credentialsDefaultUnlockDuration * 4` so a
    ///   rogue caller can't request an effectively-permanent unlock.
    func requestUnlock(
        reason: String,
        duration: TimeInterval? = nil
    ) async -> Bool {
        if isUnlocked() { return true }

        // If another request is mid-flight, queue. The UI only shows one
        // prompt at a time; the second caller waits on `$pendingRequest`
        // (which publishes on both resolveGrant AND resolveDeny — the old
        // `$state.values` wait missed deny because deny doesn't mutate
        // state, leaking every queued continuation forever).
        //
        // BUG FIX: Use `[weak self]` consistently inside the for-await body
        // to avoid a retain cycle that prevents deallocation. If `self` is
        // deallocated while we're waiting, fail closed.
        if pendingContinuation != nil {
            return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                Task { @MainActor [weak self] in
                    guard let stream = self?.$pendingRequest.values else {
                        cont.resume(returning: false)
                        return
                    }
                    // Capture the publisher stream, not self.
                    for await _ in stream {
                        guard let self else {
                            cont.resume(returning: false)
                            return
                        }
                        if self.pendingContinuation == nil {
                            let result = await self.requestUnlock(reason: reason, duration: duration)
                            cont.resume(returning: result)
                            return
                        }
                    }
                    // Publisher finished (workspace tore down); fail closed.
                    cont.resume(returning: false)
                }
            }
        }

        let defaultDuration = settingsStore?.settings.credentialsDefaultUnlockDuration ?? 300
        let cap = defaultDuration * 4
        let effective = min(duration ?? defaultDuration, cap)

        let request = CredentialsUnlockRequest(
            reason: reason,
            defaultDuration: effective
        )

        return await withCheckedContinuation { cont in
            pendingContinuation = cont
            pendingRequest = request
        }
    }

    /// UI callback: user tapped Allow. Caller passes the chosen duration
    /// from the segmented control. No-op if the request ID doesn't match
    /// the outstanding one (defensive against stale taps).
    func resolveGrant(requestID: UUID, duration: TimeInterval) {
        guard let request = pendingRequest, request.id == requestID else { return }
        let until = Date().addingTimeInterval(duration)
        state = .unlocked(until: until)
        scheduleAutoRelock(at: until)
        pendingRequest = nil
        pendingContinuation?.resume(returning: true)
        pendingContinuation = nil
    }

    /// UI callback: user tapped Deny or hit Escape.
    func resolveDeny(requestID: UUID) {
        guard let request = pendingRequest, request.id == requestID else { return }
        pendingRequest = nil
        pendingContinuation?.resume(returning: false)
        pendingContinuation = nil
    }

    /// Force immediate relock. Cancels any pending auto-relock task
    /// and fails-closed any outstanding unlock request.
    func relockNow() {
        autoRelockTask?.cancel()
        autoRelockTask = nil
        state = .locked
        // Fail-close any pending unlock request so the awaiting
        // continuation doesn't leak (CheckedContinuation runtime warning
        // at process exit) and the SwiftUI overlay dismisses cleanly.
        if let pending = pendingContinuation {
            pending.resume(returning: false)
            pendingContinuation = nil
        }
        pendingRequest = nil
    }

    /// Called by the assistant service at the end of every turn. Only
    /// relocks if the user opted in (default true). Separate from
    /// `relockNow()` so the UI's "keep unlocked" behavior can branch.
    func relockForTurnEnd() {
        guard settingsStore?.settings.credentialsAutoRelockAfterTurn ?? true else { return }
        relockNow()
    }

    // MARK: - Secret I/O
    //
    // The on-disk format is AES-256-GCM via `SettingsEncryption`. Each
    // secret lives at `Credentials/<slug>.enc`; the ciphertext contains
    // the raw bytes the agent supplied. Names are slugified — we control
    // the slug mapping so the agent can't write arbitrary paths through
    // the tool surface.
    //
    // All read/write methods check `isUnlocked()` up-front. That is belt-
    // and-braces: `WorkspaceHandle.resolveSubpath(containment:.credentialsOnly)`
    // already enforces the same invariant. Duplicate guard because the
    // underlying `Data(contentsOf:)` / `Data.write(to:)` calls are such
    // that a bug in one layer shouldn't reach the vault through the
    // other.

    /// List all currently-stored secret names. No unlock required —
    /// listing names leaks the fact that the user has "OpenAI API" but
    /// not the value, and the agent needs this to decide whether to
    /// request a read.
    func listSecretNames() -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: workspace.credentialsURL,
            includingPropertiesForKeys: nil
        ) else { return [] }
        return entries
            .filter { $0.pathExtension == "enc" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
    }

    /// Read a stored secret. Requires the lock to be unlocked. Throws
    /// `FilesystemError.credentialsLocked` otherwise.
    func readSecret(named name: String) async throws -> Data {
        guard isUnlocked() else {
            throw FilesystemError.credentialsLocked(name)
        }
        let url = try workspace.resolveSubpath(
            "Credentials/\(Self.slug(for: name)).enc",
            containment: .credentialsOnly
        )
        let ciphertext = try Data(contentsOf: url)
        // The stored file holds the AES-256-GCM sealed-box bytes directly.
        let box = try AES.GCM.SealedBox(combined: ciphertext)
        return try AES.GCM.open(box, using: credentialsMasterKey())
    }

    /// Write or overwrite a secret. Requires the lock to be unlocked.
    func writeSecret(named name: String, value: Data) async throws {
        guard isUnlocked() else {
            throw FilesystemError.credentialsLocked(name)
        }
        let url = try workspace.resolveSubpath(
            "Credentials/\(Self.slug(for: name)).enc",
            containment: .credentialsOnly
        )
        let sealed = try AES.GCM.seal(value, using: credentialsMasterKey())
        // BUG FIX (misleading error): the previous `throw .credentialsLocked`
        // on a nil `sealed.combined` would surface to the caller as "vault
        // is locked" — completely wrong when the real failure was a crypto
        // error (nonce/tag packing failure, OOM during seal). Surface a
        // distinct error so the user / logs reflect what actually happened.
        guard let combined = sealed.combined else {
            throw CredentialSealFailed(name: name)
        }
        // TOCTOU defense: atomic write creates temp at process umask (0022 ->
        // 0644 world-readable) before we could chmod. For per-secret
        // encrypted vault entries the ciphertext should never be world-
        // readable for any window. Drop umask to 0077 so the temp + renamed
        // file is 0600 from birth. Mirrors fixes #91/#103/#104 on the
        // CredentialStore.writeCategory path.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try combined.write(to: url, options: .atomic)
        // Belt-and-suspenders: ensure 0600 even if a concurrent thread
        // mutated umask between our umask(0o077) and the write, or the
        // rename preserved broader target permissions.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Delete a secret. Requires the lock to be unlocked.
    func deleteSecret(named name: String) async throws {
        guard isUnlocked() else {
            throw FilesystemError.credentialsLocked(name)
        }
        let url = try workspace.resolveSubpath(
            "Credentials/\(Self.slug(for: name)).enc",
            containment: .credentialsOnly
        )
        try FileManager.default.removeItem(at: url)
    }

    // MARK: - Agent-tool secrets (Killer Feature 1 — `self_learn`)
    //
    // Self-learn-built HTTP tools store their auth secrets at
    // `Credentials/AgentTools/<toolID>/<keyName>.enc`. These ciphertexts
    // are AES-256-GCM-sealed under the same master key as the rest of the
    // vault but live in a sibling subdirectory so the existing
    // `credentials_*` tool surface (which walks only top-level `.enc`
    // files in `Credentials/`) cannot see them.
    //
    // The hard guarantee from Killer Feature 1: the value the user types
    // into the capture sheet never reaches the agent's chat context. The
    // bridge reads via `readToolSecret` at HTTP-request time and attaches
    // the bytes as an HTTP header on a per-call basis; the response body
    // returned to the agent is the upstream API's reply, not the header
    // value. Layered defenses are documented in `Killerfeature1.md` §10.

    /// Write a secret intended for use by a self-learn-built HTTP tool.
    /// Lives at `Credentials/AgentTools/<safeID>/<safeKey>.enc`.
    ///
    /// - Important: NOT reachable via the `credentials_*` tool surface.
    ///   `CredentialsApp.listSecretNames` walks only top-level `.enc`
    ///   files in `Credentials/` (non-recursive), so the AgentTools
    ///   subdirectory is invisible. `credentials_read` rejects names
    ///   containing a slash, so an agent that knows the layout still
    ///   cannot construct a path here. `AgentOSFilesystem.containedURL`
    ///   independently denies all `files_*` access under `Credentials/`
    ///   (audit fix #96), which covers this subdirectory too.
    ///
    /// - Note: The bridge reads via `readToolSecret(toolID:keyName:)` at
    ///   HTTP-request time. That read does NOT require unlock — see the
    ///   doc comment on `readToolSecret` for the rationale.
    func writeToolSecret(toolID: String, keyName: String, value: Data) async throws {
        let safeID = Self.slug(for: toolID)
        let safeKey = Self.slug(for: keyName)
        let dir = workspace.credentialsURL
            .appendingPathComponent("AgentTools", isDirectory: true)
            .appendingPathComponent(safeID, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(safeKey).enc")
        let sealed = try AES.GCM.seal(value, using: SettingsEncryption.masterKey())
        guard let combined = sealed.combined else {
            throw CredentialSealFailed(name: safeKey)
        }
        // TOCTOU defense (drift-fix #91 family): atomic write creates the
        // temp file at the process umask (0022 -> 0644 world-readable)
        // before any chmod could narrow it. Drop umask to 0077 so the
        // temp + renamed file is born 0600. Belt-and-suspenders setAttributes
        // afterward covers the overwrite-existing-file case where the prior
        // file might sit at broader perms.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try combined.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    /// Read a self-learn tool secret. Used by `CustomHTTPToolBridge` ONLY.
    ///
    /// - Important: This method does NOT require unlock state. The
    ///   justification (per Killer Feature 1 §5.3, §10): the value is
    ///   consumed inside the bridge as an HTTP header and never reaches
    ///   the agent's chat context. The unlock prompt would be pure UX
    ///   cost with no security benefit — the agent has no API surface
    ///   that returns this value, regardless of unlock state.
    ///
    /// - Important: Returns `nil` (never throws) for missing files,
    ///   missing directories, decrypt failures, or torn writes. This
    ///   matters because a local process (Spotlight, Time Machine, the
    ///   user themselves with `rm`) could legitimately delete the
    ///   ciphertext file out from under the bridge. The HTTP call should
    ///   then proceed without auth and surface the upstream's 401/403
    ///   to the agent — crashing the bridge on a missing file would be
    ///   worse UX.
    func readToolSecret(toolID: String, keyName: String) -> Data? {
        let safeID = Self.slug(for: toolID)
        let safeKey = Self.slug(for: keyName)
        let url = workspace.credentialsURL
            .appendingPathComponent("AgentTools", isDirectory: true)
            .appendingPathComponent(safeID, isDirectory: true)
            .appendingPathComponent("\(safeKey).enc")
        guard let ciphertext = try? Data(contentsOf: url) else { return nil }
        guard let box = try? AES.GCM.SealedBox(combined: ciphertext) else { return nil }
        return try? AES.GCM.open(box, using: SettingsEncryption.masterKey())
    }

    /// Canonical on-disk URL where a tool secret would live. Returns the
    /// path regardless of whether the file actually exists yet — used by
    /// `SelfLearnTool` (Phase E) to populate `CredentialCaptureRequest.storagePath`
    /// so the capture sheet's footer ("this will be saved to <path>")
    /// shows the EXACT destination the next `writeToolSecret` call will
    /// use. Slug rules match `writeToolSecret` / `readToolSecret` byte-
    /// for-byte so the displayed path is the real one, not a guess.
    ///
    /// Not exposed to the agent's tool surface — the path itself isn't
    /// secret (the directory layout is documented in the plan), but
    /// surfacing it via an agent tool would muddy the "secrets are
    /// unreachable from chat" guarantee. This helper is host-side only.
    func pathForToolSecret(toolID: String, keyName: String) -> URL {
        let safeID = Self.slug(for: toolID)
        let safeKey = Self.slug(for: keyName)
        return workspace.credentialsURL
            .appendingPathComponent("AgentTools", isDirectory: true)
            .appendingPathComponent(safeID, isDirectory: true)
            .appendingPathComponent("\(safeKey).enc")
    }

    /// Canonical on-disk directory containing every secret captured for a
    /// single self-learn tool draft. Used by `self_learn_discard_draft`
    /// (Phase E) to recursively delete every captured `.enc` for a draft
    /// that the agent or user has decided to throw away — so a discarded
    /// draft never leaves orphan ciphertext sitting around in
    /// `Credentials/AgentTools/`.
    ///
    /// Returns the URL whether the directory exists or not. Same slug
    /// rules as `pathForToolSecret`; never escapes `Credentials/AgentTools/`.
    func directoryForToolSecrets(toolID: String) -> URL {
        let safeID = Self.slug(for: toolID)
        return workspace.credentialsURL
            .appendingPathComponent("AgentTools", isDirectory: true)
            .appendingPathComponent(safeID, isDirectory: true)
    }

    // MARK: - Private

    private func scheduleAutoRelock(at deadline: Date) {
        autoRelockTask?.cancel()
        autoRelockTask = Task { [weak self] in
            let delay = deadline.timeIntervalSinceNow
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.relockNow()
            }
        }
    }

    /// Slugify a secret name into a safe filename. We deliberately keep
    /// the character class tight — whatever the agent hands in becomes a
    /// path component under the vault, so anything non-trivially-safe
    /// is remapped to `-`.
    ///
    /// LOW fix (L3, 2026-05-18 core-services audit): lowercase the
    /// result. macOS APFS is case-insensitive on default volumes, so two
    /// different names with different case ("My API Key" vs. "MY API KEY")
    /// otherwise collide on the same inode — the second write silently
    /// overwrites the first. Lowercasing makes the on-disk filename
    /// deterministic so a future read with a slightly different cased
    /// name finds the same file. Existing on-disk files written with
    /// mixed-case names continue to open through APFS's case-insensitive
    /// lookup; on the rare case-sensitive APFS install, a one-time
    /// re-write on next save migrates the casing. The 2026-05-18 audit
    /// preferred deterministic-lowercasing over case-collision detection
    /// because the collision-detect path complicates the deterministic
    /// rename-on-write semantics agent-driven tools rely on.
    private static func slug(for name: String) -> String {
        let allowed: Set<Character> = Set("abcdefghijklmnopqrstuvwxyz0123456789-_.")
        var out = ""
        for ch in name.lowercased() {
            out.append(allowed.contains(ch) ? ch : "-")
        }
        // Collapse consecutive dashes and strip leading/trailing dashes.
        while out.contains("--") { out = out.replacingOccurrences(of: "--", with: "-") }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-. "))
        return out.isEmpty ? "unnamed" : out
    }

    /// Derive / retrieve the AES-256 master key used for credentials
    /// encryption. Now shared with `SettingsEncryption` — both roots of
    /// trust were previously in the Keychain; after the migration to
    /// `<workspace>/.biscuits/master.key`, keeping two separate keys would
    /// just mean two plaintext files in the same folder, which buys no
    /// additional safety and complicates backup/restore.
    private func credentialsMasterKey() -> SymmetricKey {
        SettingsEncryption.masterKey()
    }
}
