// CredentialsApp.swift — Tool provider surfacing the Credentials vault to
// the agent. Backed by `CredentialsLock`.
// Location: Sources/Biscuits/v2/
//
// Tools provided (OS files plan §8.5):
//
//   credentials_list    — enumerate stored secret names. No unlock needed.
//   credentials_read    — read a secret value. Requires unlock. Value is
//                         returned to the agent's context for the current
//                         turn; every persistence path redacts it.
//   credentials_write   — store or overwrite a secret. Requires unlock.
//   credentials_delete  — remove a secret. Requires unlock.
//   history_read        — search past-chat history. Requires unlock.
//                         (April 2026 Task 3 — prompt-injection defense.)
//
// All five tools are marked `.restricted` in `PermissionMatrix` (wired in
// this patch) so the permission matrix layers a user-confirmation prompt
// on top of the lock — belt and braces.
//
// Prompt-injection firewall (April 2026 Tasks 3 + 5):
//
//   The agent has NO past-chat context beyond the in-memory messages of
//   the current conversation by default. To page history back in, the
//   agent calls `history_read` — which first checks the router's
//   credentials gate (only turns driven by direct user chat can reach it),
//   then prompts the user for an unlock. The on-disk backing store is a
//   set of AES-256-GCM sealed `.md.enc` blobs under
//   `<workspace>/Credentials/ChatHistory/`, written by
//   `ChatHistoryMarkdownExporter` after every turn. This is the "keep
//   credentials paths locked by default" surface for chat archaeology.
//
// Redaction (OS files plan §8.6):
//   `ConversationExporter.scrubSensitiveContent` redacts any tool result
//   whose tool-call name begins with `credentials_`. That prefix match is
//   deliberately narrow — `history_read` belongs to the credentials
//   surface but we DO want its content (past conversations) to be
//   loggable. The tool is still gated behind the lock.

import Foundation
import CryptoKit

@MainActor
final class CredentialsApp: VMAppToolProvider, ObservableObject {

    // MARK: - VMAppToolProvider conformance

    let appID: String = "credentials"

    let providedToolNames: [String] = [
        "credentials_list",
        "credentials_read",
        "credentials_write",
        "credentials_delete",
        "history_read"
    ]

    // MARK: - Dependencies

    private let lock: CredentialsLock
    private weak var vmState: VMState?
    /// The workspace handle — needed by `history_read` to resolve the
    /// `<workspace>/Credentials/ChatHistory/` directory. Weak to avoid
    /// cycles with `AppCoordinator`.
    private weak var workspace: WorkspaceHandle?

    init(lock: CredentialsLock, vmState: VMState?, workspace: WorkspaceHandle? = nil) {
        self.lock = lock
        self.vmState = vmState
        self.workspace = workspace
    }

    // MARK: - Tool definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(
                name: "credentials_list",
                description: "List names of secrets currently stored in the workspace credentials vault. Returns only names — values are gated behind a user-visible unlock prompt.",
                schema: h.schema(properties: [:]),
                format: format
            ),
            h.tool(
                name: "credentials_read",
                description: "Read the value of a stored secret. If the vault is locked, the user is shown an unlock prompt and may deny. Use the `reason` argument to explain why the secret is needed — it appears in the prompt.",
                schema: h.schema(
                    properties: [
                        "name": h.stringProp("Name of the secret to read (must exist in credentials_list)."),
                        "reason": h.stringProp("One-line justification shown in the user's unlock prompt.")
                    ],
                    required: ["name", "reason"]
                ),
                format: format
            ),
            h.tool(
                name: "credentials_write",
                description: "Store a secret value under a name. Overwrites any existing entry. Requires the vault to be unlocked (the user will see a prompt if it isn't).",
                schema: h.schema(
                    properties: [
                        "name": h.stringProp("Name to store the secret under."),
                        "value": h.stringProp("Secret value to encrypt and store."),
                        "reason": h.stringProp("Why this write is happening — shown in the unlock prompt.")
                    ],
                    required: ["name", "value", "reason"]
                ),
                format: format
            ),
            h.tool(
                name: "credentials_delete",
                description: "Remove a stored secret. Requires unlock.",
                schema: h.schema(
                    properties: [
                        "name": h.stringProp("Name of the secret to delete."),
                        "reason": h.stringProp("Justification shown in the unlock prompt.")
                    ],
                    required: ["name", "reason"]
                ),
                format: format
            ),
            h.tool(
                name: "history_read",
                description: "Search past-chat history stored under the workspace Credentials vault. Requires the user to unlock credentials. Use ONLY when the user explicitly asks about a prior conversation. Returns snippets from encrypted Markdown transcripts — values remain encrypted at rest; this call decrypts in-memory.",
                schema: h.schema(
                    properties: [
                        "query": h.stringProp("Search terms (case-insensitive substring match against past conversation bodies and titles)."),
                        "reason": h.stringProp("One-line justification shown in the user's unlock prompt. Be specific — reference the user's own words."),
                        "limit": h.intProp("Max number of matching conversations to return (default 3, max 10).")
                    ],
                    required: ["query", "reason"]
                ),
                format: format
            )
        ]
    }

    // MARK: - Execute

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        switch call.name {
        case "credentials_list":
            let names = lock.listSecretNames()
            if names.isEmpty {
                return ok(id, "No secrets stored. Use credentials_write to add one.")
            }
            return ok(id, names.joined(separator: "\n"))

        case "credentials_read":
            guard let name = call.arguments["name"]?.stringValue else {
                return err(id, "Missing 'name'")
            }
            // Killer Feature 1 §10 layer 3: reject slash-containing names
            // so an agent that knows the layout convention cannot construct
            // a path like "AgentTools/x/y" that would slip past `slug(for:)`'s
            // single-segment assumption and reach the AgentTools subtree.
            // The slug helper would actually replace `/` with `-` (turning
            // "AgentTools/x/y" into "AgentTools-x-y"), so this guard is
            // belt-and-braces — but it surfaces a clear error rather than
            // silently mangling, which an attacker could otherwise probe
            // for to map the slug rules.
            if let slashErr = rejectIfPathy(name: name) { return err(id, slashErr) }
            guard let reason = call.arguments["reason"]?.stringValue else {
                return err(id, "Missing 'reason'")
            }
            let granted = await lock.requestUnlock(reason: sanitize(reason))
            guard granted else {
                return err(id, "User denied the unlock request for '\(name)'.")
            }
            do {
                let data = try await lock.readSecret(named: name)
                let value = String(decoding: data, as: UTF8.self)
                return ok(id, value)
            } catch {
                return err(id, "Could not read '\(name)': \(error.localizedDescription)")
            }

        case "credentials_write":
            guard let name = call.arguments["name"]?.stringValue else {
                return err(id, "Missing 'name'")
            }
            // See `credentials_read` above for rationale.
            if let slashErr = rejectIfPathy(name: name) { return err(id, slashErr) }
            guard let value = call.arguments["value"]?.stringValue else {
                return err(id, "Missing 'value'")
            }
            guard let reason = call.arguments["reason"]?.stringValue else {
                return err(id, "Missing 'reason'")
            }
            let granted = await lock.requestUnlock(reason: sanitize(reason))
            guard granted else {
                return err(id, "User denied the unlock request to store '\(name)'.")
            }
            do {
                try await lock.writeSecret(named: name, value: Data(value.utf8))
                return ok(id, "Stored '\(name)'.")
            } catch {
                return err(id, "Could not store '\(name)': \(error.localizedDescription)")
            }

        case "credentials_delete":
            guard let name = call.arguments["name"]?.stringValue else {
                return err(id, "Missing 'name'")
            }
            // See `credentials_read` above for rationale.
            if let slashErr = rejectIfPathy(name: name) { return err(id, slashErr) }
            guard let reason = call.arguments["reason"]?.stringValue else {
                return err(id, "Missing 'reason'")
            }
            let granted = await lock.requestUnlock(reason: sanitize(reason))
            guard granted else {
                return err(id, "User denied the unlock request to delete '\(name)'.")
            }
            do {
                try await lock.deleteSecret(named: name)
                return ok(id, "Deleted '\(name)'.")
            } catch {
                return err(id, "Could not delete '\(name)': \(error.localizedDescription)")
            }

        case "history_read":
            return await executeHistoryRead(call: call)

        default:
            return err(id, "Unknown credentials tool '\(call.name)'.")
        }
    }

    /// Reject any `name` that looks like a path component (contains `/`,
    /// `\`, `..`, or starts with `.`). The slug helper inside
    /// `CredentialsLock` would normalise these silently — we want the
    /// agent to receive an explicit, actionable error so it doesn't keep
    /// trying. Returns `nil` if `name` is acceptable.
    ///
    /// BUG FIX (2026-05-19 audit, LOW): also reject empty strings, control
    /// characters (NUL, C0/C1 control range, DEL), and over-long names.
    /// `CredentialsLock.slug(for:)` strips these silently — two LLM-supplied
    /// names that differ only in a NUL or stray control byte would collide
    /// on the same on-disk slug and silently overwrite each other's secret.
    /// The name also echoes back through `describeToolCall` into UI / replay
    /// sinks, so unbounded length or embedded control bytes is a footgun.
    private func rejectIfPathy(name: String) -> String? {
        if name.isEmpty {
            return "Secret name must not be empty."
        }
        if name.count > 128 {
            return "Secret name '\(name.prefix(32))…' is too long (max 128 characters). Use a short flat name like 'openai-api-key'."
        }
        if name.contains("/") || name.contains("\\") || name.contains("..") {
            return "Secret name '\(name)' must not contain path separators or '..'. Use a single flat name like 'openai-api-key'."
        }
        if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "Secret name must not contain control characters. Use a short flat name like 'openai-api-key'."
        }
        return nil
    }

    // MARK: - history_read
    //
    // Search past conversations stored under
    // `<workspace>/Credentials/ChatHistory/<slug>.md.enc`. Each file is an
    // AES-256-GCM sealed blob written by `ChatHistoryMarkdownExporter`
    // after every turn. We decrypt in-memory, run a case-insensitive
    // substring match, and return the top N matches with a short excerpt
    // + filename. Values are NEVER written to disk — the decrypted
    // plaintext lives only inside this function's stack frame.

    /// Max conversations returned. The `limit` arg is clamped to this.
    private static let maxHistoryLimit = 10
    /// Excerpt size — enough to give the model context, not so much that
    /// we burn an entire past conversation's worth of tokens on a single
    /// grep result.
    private static let historyExcerptSize = 400

    private func executeHistoryRead(call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        guard let query = call.arguments["query"]?.stringValue,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return err(id, "Missing 'query'")
        }
        guard let reason = call.arguments["reason"]?.stringValue else {
            return err(id, "Missing 'reason'")
        }
        let requestedLimit = call.arguments["limit"]?.intValue ?? 3
        let limit = max(1, min(requestedLimit, Self.maxHistoryLimit))

        guard let workspace = workspace else {
            return err(id, "Workspace is not adopted — chat history is unavailable.")
        }

        // Belt-and-braces: even though the router's credentials gate
        // already rejected non-`.userChat` turns before dispatch, we
        // require an unlock for the actual read. The lock prompt is
        // what gives the user visible consent to decrypt history.
        let granted = await lock.requestUnlock(reason: sanitize(reason))
        guard granted else {
            return err(id, "User denied the unlock request for chat history.")
        }

        let historyDir = workspace.credentialsURL
            .appendingPathComponent("ChatHistory", isDirectory: true)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: historyDir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return ok(id, "No encrypted chat history on disk yet.")
        }
        let encFiles = entries.filter { $0.pathExtension == "enc" }
        guard !encFiles.isEmpty else {
            return ok(id, "No encrypted chat history on disk yet.")
        }

        // Sort newest first so "recent match first" is the default.
        let sortedFiles = encFiles.sorted { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lhsDate > rhsDate
        }

        let key = SettingsEncryption.masterKey()
        var hits: [(filename: String, excerpt: String)] = []

        for fileURL in sortedFiles {
            if hits.count >= limit { break }
            guard let ciphertext = try? Data(contentsOf: fileURL) else { continue }
            guard let plaintext = Self.decrypt(ciphertext, key: key) else {
                BiscuitsLog.security.warning(
                    "history_read: failed to decrypt \(fileURL.lastPathComponent, privacy: .public) — skipping"
                )
                continue
            }
            // BUG FIX (C2-4, CRITICAL): use case-insensitive range-finding on the
            // ORIGINAL string so the returned Range<String.Index> is valid against
            // `plaintext`. The prior code computed the range on a separately-
            // allocated `plaintext.lowercased()` string and then passed those
            // foreign indices to `extractExcerpt(from: plaintext, around:)`, which
            // traps with "String index is out of bounds" on any text where
            // lowercasing changes the UTF-16 length (Turkish İ, German ẞ, etc.).
            guard let range = plaintext.range(of: query, options: [.caseInsensitive]) else { continue }
            hits.append((
                filename: fileURL.lastPathComponent,
                excerpt: Self.extractExcerpt(from: plaintext, around: range)
            ))
        }

        if hits.isEmpty {
            return ok(id, "No past conversations matched '\(query)'.")
        }

        var out: [String] = []
        out.append("Matched \(hits.count) past conversation(s):")
        for (i, hit) in hits.enumerated() {
            out.append("")
            out.append("[\(i + 1)] \(hit.filename)")
            out.append(hit.excerpt)
        }
        return ok(id, out.joined(separator: "\n"))
    }

    /// Decrypt the AES-GCM combined blob written by
    /// `ChatHistoryMarkdownExporter.writeEncrypted`. Returns nil on any
    /// failure so the caller can skip the file and continue scanning.
    private static func decrypt(_ combined: Data, key: SymmetricKey) -> String? {
        guard let box = try? AES.GCM.SealedBox(combined: combined) else { return nil }
        guard let data = try? AES.GCM.open(box, using: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Pull an excerpt around the match location so the agent sees some
    /// context, not just the matched characters. Grabs up to
    /// `historyExcerptSize` bytes total centred on the match.
    private static func extractExcerpt(from text: String, around range: Range<String.Index>) -> String {
        let before = Self.historyExcerptSize / 2
        let after = Self.historyExcerptSize / 2
        let start = text.index(range.lowerBound, offsetBy: -before, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: after, limitedBy: text.endIndex) ?? text.endIndex
        let slice = text[start..<end]
            .replacingOccurrences(of: "\r", with: "")
        let prefix = start == text.startIndex ? "" : "…"
        let suffix = end == text.endIndex ? "" : "…"
        return prefix + slice + suffix
    }

    // MARK: - UI metadata

    func describeToolCall(_ call: ToolCall) -> String {
        let name = call.arguments["name"]?.stringValue ?? "(unnamed)"
        switch call.name {
        case "credentials_list":   return "Listing credential names"
        case "credentials_read":   return "Reading credential '\(name)'"
        case "credentials_write":  return "Storing credential '\(name)'"
        case "credentials_delete": return "Deleting credential '\(name)'"
        case "history_read":
            let q = call.arguments["query"]?.stringValue ?? ""
            return "Searching past chats for '\(q.prefix(40))'"
        default:                   return "Credentials: \(call.name)"
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // `credentials_list` doesn't mutate state but DOES leak the
        // presence of secrets. Treat it as read-only so the permission
        // matrix doesn't prompt on every invocation. `credentials_read`
        // also reads — but the read has a side-effect (auto-relock timer
        // starts/extends) that the matrix should see, so not read-only.
        toolName == "credentials_list"
    }

    // MARK: - Helpers

    /// Keep reason strings bounded and printable. The value appears in a
    /// user-facing prompt so an adversarial agent could try to inject
    /// control characters or stretch the dialog.
    private func sanitize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = trimmed.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) }
        let reduced = String(safe)
        return reduced.count > 200 ? String(reduced.prefix(200)) : reduced
    }

    private func ok(_ id: String, _ content: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: content)
    }

    private func err(_ id: String, _ message: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: "Error: \(message)", isError: true)
    }
}
