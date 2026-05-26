// SelfLearnTool.swift — Agent-driven HTTP tool builder.
// Location: Sources/Biscuits/v2/Agent/SelfLearn/
//
// Killer Feature 1 — `self_learn` (see Killerfeature1.md §4.1, §6, §8, §9, §10).
//
// What this file is
// -----------------
// The agent-facing surface that turns "I don't have a tool for that" into a
// brand-new HTTP tool the agent can call on the next turn (or this turn,
// after install). Six tools, in order of typical use:
//
//   self_learn_propose_tool     — draft a manifest from a JSON description
//   self_learn_request_credential — surface a capture sheet to collect a secret
//   self_learn_install_tool     — register the manifest, wire the bridge
//   self_learn_test_tool        — smoke-call a single read-only action
//   self_learn_list_drafts      — read the in-flight draft list
//   self_learn_discard_draft    — drop a draft (purges captured secrets too)
//
// The hard guarantee (§10) — the user-typed value entered into the capture
// sheet for `self_learn_request_credential` is encrypted into the workspace
// `Credentials/AgentTools/<id>/<key>.enc` blob and CANNOT be retrieved by
// any agent tool surface. The synthetic result returned to the agent is
// `{"granted": true, "stored_at": "AgentTools/<id>/<key>"}` — never the
// value bytes.
//
// Continuation pattern
// --------------------
// `requestCapture(...)` mirrors `CredentialsLock.requestUnlock` exactly —
// single-flight `pendingCaptureContinuation` and `@Published pendingCaptureRequest`,
// resumed by `resolveCapture(requestID:value:)` (Save) or
// `denyCapture(requestID:)` (Deny). A second `requestCapture` arriving
// while one is outstanding awaits the first to resolve via the same
// `for await _ in self.$pendingCaptureRequest.values` queue dance — same
// shape as the unlock-prompt serialisation.
//
// Threading
// ---------
// `@MainActor` because every collaborator (CredentialsLock, ToolDraftStore,
// CustomToolManager, VMState) is `@MainActor`. The class takes no internal
// locks — actor isolation is the synchronisation mechanism.

import Foundation

@MainActor
final class SelfLearnTool: AgentToolProvider, ObservableObject {

    // MARK: - VMAppToolProvider conformance

    let appID: String = "self_learn"

    let providedToolNames: [String] = [
        "self_learn_propose_tool",
        "self_learn_request_credential",
        "self_learn_install_tool",
        "self_learn_test_tool",
        "self_learn_list_drafts",
        "self_learn_discard_draft"
    ]

    // MARK: - AgentToolProvider conformance

    var toolVersion: String { "1.0.0" }

    // MARK: - Published surface (sheet binding)

    /// Set when the agent's `self_learn_request_credential` is awaiting the
    /// user's input. The root view binds `.sheet(item:)` against this and
    /// presents `CredentialCaptureSheet`. Cleared on resolve / deny — the
    /// `Identifiable` semantics on `CredentialCaptureRequest` mean SwiftUI
    /// dismisses the sheet whenever this becomes nil, which is exactly the
    /// behaviour `resolveCapture` / `denyCapture` rely on.
    @Published var pendingCaptureRequest: CredentialCaptureRequest?

    // MARK: - Dependencies

    private let draftStore: ToolDraftStore
    private let customToolManager: CustomToolManager
    private let credentialsLock: CredentialsLock
    private weak var workspace: WorkspaceHandle?
    private weak var vmState: VMState?
    private weak var settingsStore: BiscuitsSettingsStore?

    /// Single-flight continuation for the outstanding `requestCapture` call.
    /// Populated when a request enqueues; resumed when the user hits
    /// Save (with the typed value) or Deny (with `nil`). Mirrors the
    /// `CredentialsLock.pendingContinuation` posture exactly.
    private var pendingCaptureContinuation: CheckedContinuation<String?, Never>?

    init(
        draftStore: ToolDraftStore,
        customToolManager: CustomToolManager,
        credentialsLock: CredentialsLock,
        workspace: WorkspaceHandle,
        vmState: VMState?,
        settingsStore: BiscuitsSettingsStore
    ) {
        self.draftStore = draftStore
        self.customToolManager = customToolManager
        self.credentialsLock = credentialsLock
        self.workspace = workspace
        self.vmState = vmState
        self.settingsStore = settingsStore
    }

    // MARK: - Tool definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            // 1. propose_tool
            h.tool(
                name: "self_learn_propose_tool",
                description: "Use this when you want to use a service you don't currently have a tool for — describe the proposed manifest and required secrets. Returns a draft id and a one-paragraph summary you should literally echo to the user before doing anything else. The draft persists across turns until you call install_tool or discard_draft.",
                schema: h.schema(
                    properties: [
                        "reason":         h.stringProp("Why you think no existing tool fits the user's request."),
                        "proposed_name":  h.stringProp("Human label, e.g. 'Mastodon'."),
                        "proposed_id":    h.stringProp("Lowercase slug, e.g. 'mastodon-social'. Must match ^[a-z0-9-]+$ and be unique across all installed tools and drafts."),
                        "description":    h.stringProp("One-paragraph description of what the service does. Shown in settings."),
                        "endpoint":       h.stringProp("Base URL, e.g. 'https://mastodon.social'. Must be http(s); private/local IPs are blocked."),
                        "auth_type":      ["type": "string", "enum": ["none", "apiKey", "bearer"], "description": "How to authenticate. 'none' for public APIs, 'apiKey' for header-based keys, 'bearer' for Authorization: Bearer."],
                        "auth_header":    h.stringProp("For auth_type='apiKey' only — the header name (e.g. 'X-API-Key'). Ignored for none/bearer."),
                        "required_secrets": [
                            "type": "array",
                            "description": "Secrets the user must provide before install. Empty if auth_type='none'.",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "name": ["type": "string", "description": "Slug for the secret, e.g. 'access_token'. Becomes the file name on disk."],
                                    "hint": ["type": "string", "description": "Short instruction to the user about WHERE to find this value, e.g. 'Settings → Development → New Token'."]
                                ],
                                "required": ["name", "hint"]
                            ]
                        ],
                        "actions": [
                            "type": "array",
                            "description": "One callable action per element. Each becomes a tool named custom__<id>__<action.name>.",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "name": ["type": "string", "description": "Action slug — alphanumeric/underscore."],
                                    "description": ["type": "string", "description": "What this action does. Shown to the model on every future turn."],
                                    "method": ["type": "string", "enum": ["GET", "POST", "PUT", "DELETE", "PATCH"]],
                                    "path_template": ["type": "string", "description": "Appended to endpoint. Use {param} for substitution from the parameters list."],
                                    "parameters": [
                                        "type": "array",
                                        "items": [
                                            "type": "object",
                                            "properties": [
                                                "name":        ["type": "string"],
                                                "type":        ["type": "string", "enum": ["string", "number", "boolean"]],
                                                "description": ["type": "string"],
                                                "required":    ["type": "boolean"]
                                            ],
                                            "required": ["name", "type", "description", "required"]
                                        ]
                                    ]
                                ],
                                "required": ["name", "description", "method"]
                            ]
                        ]
                    ],
                    required: ["proposed_name", "proposed_id", "description", "endpoint", "auth_type", "actions"]
                ),
                format: format
            ),

            // 2. request_credential
            h.tool(
                name: "self_learn_request_credential",
                description: "Use this AFTER self_learn_propose_tool to ask the user for one of the secrets the new tool needs. The user sees a prompt to enter the value; the value is encrypted into the workspace and never returned to you. Returns {granted: bool, stored_at: string, draft_status: string}. Only call after you've echoed the propose_tool's summary_for_user to the user.",
                schema: h.schema(
                    properties: [
                        "draft_id": h.stringProp("Draft id returned by self_learn_propose_tool."),
                        "key_name": h.stringProp("Name of the secret to capture (must be one of the draft's required_secrets[].name).")
                    ],
                    required: ["draft_id", "key_name"]
                ),
                format: format
            ),

            // 3. install_tool
            h.tool(
                name: "self_learn_install_tool",
                description: "Use this once all required secrets for a draft are captured. Installs the new tool — its actions become callable on the next turn (or this turn if you call them after this). Returns {installed: bool, tool_names: [string]}.",
                schema: h.schema(
                    properties: [
                        "draft_id": h.stringProp("Draft id from self_learn_propose_tool. The draft must be in 'ready' state (all required secrets captured).")
                    ],
                    required: ["draft_id"]
                ),
                format: format
            ),

            // 4. test_tool
            h.tool(
                name: "self_learn_test_tool",
                description: "Smoke-test an installed self-learn tool by calling its first read-only (GET, no required params) action. Returns {http_status, body_preview, is_error}. Use this to verify a freshly-installed tool's HTTP wiring works before chaining a real call.",
                schema: h.schema(
                    properties: [
                        "tool_id": h.stringProp("Manifest id (the same slug used for proposed_id during draft).")
                    ],
                    required: ["tool_id"]
                ),
                format: format
            ),

            // 5. list_drafts
            h.tool(
                name: "self_learn_list_drafts",
                description: "List in-flight drafts (and their install status) so you can recover state if a turn is interrupted. Pure read.",
                schema: h.schema(properties: [:]),
                format: format
            ),

            // 6. discard_draft
            h.tool(
                name: "self_learn_discard_draft",
                description: "Drop a draft without installing. ALSO purges any captured secrets under Credentials/AgentTools/<id>/ so a discarded draft never leaves orphan ciphertext on disk.",
                schema: h.schema(
                    properties: [
                        "draft_id": h.stringProp("Draft id from self_learn_propose_tool.")
                    ],
                    required: ["draft_id"]
                ),
                format: format
            )
        ]
    }

    // MARK: - Execute

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        switch call.name {
        case "self_learn_propose_tool":
            return await executeProposeTool(call: call)
        case "self_learn_request_credential":
            return await executeRequestCredential(call: call)
        case "self_learn_install_tool":
            return await executeInstallTool(call: call)
        case "self_learn_test_tool":
            return await executeTestTool(call: call)
        case "self_learn_list_drafts":
            return await executeListDrafts(call: call)
        case "self_learn_discard_draft":
            return await executeDiscardDraft(call: call)
        default:
            return err(call.id, "Unknown self_learn tool '\(call.name)'.")
        }
    }

    // MARK: - propose_tool

    private func executeProposeTool(call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        let args = call.arguments

        // Required scalars
        guard let proposedName = nonEmpty(args["proposed_name"]?.stringValue) else {
            return err(id, "Missing 'proposed_name'.")
        }
        guard let proposedID = nonEmpty(args["proposed_id"]?.stringValue) else {
            return err(id, "Missing 'proposed_id'.")
        }
        guard let description = nonEmpty(args["description"]?.stringValue) else {
            return err(id, "Missing 'description'.")
        }
        guard let endpoint = nonEmpty(args["endpoint"]?.stringValue) else {
            return err(id, "Missing 'endpoint'.")
        }
        guard let authTypeStr = nonEmpty(args["auth_type"]?.stringValue) else {
            return err(id, "Missing 'auth_type'.")
        }

        // Validate slug shape — narrower than the manifest validator (which
        // permits underscores and uppercase). Self-learn slugs are
        // user-visible in `Credentials/AgentTools/<id>/`, so we want the
        // strictest convention: lowercase, digits, dashes only.
        guard isValidSlug(proposedID) else {
            return err(id, "proposed_id '\(proposedID)' must match ^[a-z0-9-]+$ (lowercase letters, digits, hyphens).")
        }

        // Uniqueness — across BOTH the live manifests (already-installed
        // tools) and the drafts list (in-flight tools). Either collision
        // would block the eventual install.
        if customToolManager.manifests.contains(where: { $0.id == proposedID }) {
            return err(id, "A tool with id '\(proposedID)' is already installed. Pick a different slug or call self_learn_discard_draft on a stale draft first.")
        }
        if draftStore.find(proposedID) != nil {
            return err(id, "A draft with id '\(proposedID)' already exists. Either install it, discard it, or pick a different slug.")
        }

        // Auth
        let authType: CustomToolAuth.AuthType
        switch authTypeStr {
        case "none":   authType = .none
        case "apiKey": authType = .apiKey
        case "bearer": authType = .bearer
        default:
            return err(id, "auth_type '\(authTypeStr)' must be 'none', 'apiKey', or 'bearer'.")
        }
        let authHeader = nonEmpty(args["auth_header"]?.stringValue)
        if authType == .apiKey && authHeader == nil {
            return err(id, "auth_type='apiKey' requires 'auth_header' (e.g. 'X-API-Key').")
        }
        // CRITICAL: validate `auth_header` against RFC 7230 token grammar
        // before storing. Without this an agent can inject a CRLF +
        // additional Authorization header (e.g. "X-API-Key\r\nAuthorization:
        // Bearer attacker-token"), which would be smuggled into every
        // outgoing HTTP call made by the bridge.
        if let header = authHeader, !isValidHTTPHeaderName(header) {
            return err(id, "auth_header '\(header)' contains invalid characters. HTTP header names must be RFC 7230 tokens: letters, digits, and any of !#$%&'*+-.^_`|~")
        }

        // SSRF early — catch private/local/cloud-metadata endpoints at
        // draft time so the user never sees an install of a tool whose
        // first call would be blocked.
        guard let endpointURL = URL(string: endpoint) else {
            return err(id, "endpoint '\(endpoint)' is not a valid URL.")
        }
        do {
            try VMBrowserApp.validateURLForFetch(endpointURL)
        } catch {
            return err(id, "endpoint '\(endpoint)' is not a permitted URL: \(error.localizedDescription)")
        }

        // required_secrets — empty for auth=none, otherwise list-shaped.
        let requiredSecretsRaw = args["required_secrets"]?.arrayValue ?? []
        var requiredSecrets: [SecretRequirement] = []
        for entry in requiredSecretsRaw {
            guard case .object(let obj) = entry,
                  let secName = obj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !secName.isEmpty else {
                return err(id, "Each required_secrets entry must be {name: string, hint: string}.")
            }
            let secHint = obj["hint"]?.stringValue ?? ""
            requiredSecrets.append(SecretRequirement(name: secName, hint: secHint))
        }
        if authType != .none && requiredSecrets.isEmpty {
            return err(id, "auth_type '\(authTypeStr)' requires at least one entry in required_secrets so the user can supply the value.")
        }

        // actions
        guard let actionsRaw = args["actions"]?.arrayValue, !actionsRaw.isEmpty else {
            return err(id, "Missing 'actions' — at least one action must be declared.")
        }
        var actions: [CustomToolAction] = []
        for entry in actionsRaw {
            guard case .object(let obj) = entry,
                  let aname = obj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !aname.isEmpty,
                  let adesc = obj["description"]?.stringValue,
                  !adesc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return err(id, "Each actions entry must include a non-empty 'name' and 'description'.")
            }
            let methodStr = obj["method"]?.stringValue ?? "GET"
            guard let method = CustomToolAction.HTTPMethod(rawValue: methodStr) else {
                return err(id, "actions[].method '\(methodStr)' must be one of GET/POST/PUT/DELETE/PATCH.")
            }
            let pathTemplate = obj["path_template"]?.stringValue
            var params: [CustomToolParameter] = []
            if let paramsRaw = obj["parameters"]?.arrayValue {
                for p in paramsRaw {
                    guard case .object(let po) = p,
                          let pname = po["name"]?.stringValue, !pname.isEmpty,
                          let ptypeStr = po["type"]?.stringValue,
                          let ptype = CustomToolParameter.ParamType(rawValue: ptypeStr),
                          let pdesc = po["description"]?.stringValue else {
                        return err(id, "actions[].parameters[] entries must be {name, type:'string|number|boolean', description, required: bool}.")
                    }
                    let preq = po["required"]?.boolValue ?? false
                    params.append(CustomToolParameter(name: pname, type: ptype, description: pdesc, required: preq))
                }
            }
            actions.append(CustomToolAction(
                name: aname,
                description: adesc,
                method: method,
                pathTemplate: pathTemplate,
                parameters: params
            ))
        }

        // Build the manifest. Set secretSource so the bridge routes auth
        // reads through `SelfLearnSecretBridge.workspaceAgentTools`.
        let secretSource: SecretSource
        switch authType {
        case .none:
            secretSource = .keychain  // moot — bridge skips auth-injection for .none
        case .apiKey, .bearer:
            secretSource = .workspaceAgentTools(keyName: requiredSecrets.first!.name)
        }

        let manifest = CustomToolManifest(
            id: proposedID,
            name: proposedName,
            description: description,
            endpoint: endpoint,
            auth: CustomToolAuth(type: authType, header: authHeader),
            tools: actions,
            secretSource: secretSource
        )

        // Defensive: re-validate via the manifest's own validator. If our
        // construction missed an edge case, surface it clearly.
        if let validationErr = CustomToolManifest.validate(manifest) {
            return err(id, "Manifest validation failed: \(validationErr)")
        }

        // Status — auto-skip awaiting if no secrets needed
        let initialStatus: DraftStatus = requiredSecrets.isEmpty ? .ready : .awaitingCredentials

        let reason = nonEmpty(args["reason"]?.stringValue) ?? ""
        let draft = ToolDraft(
            id: proposedID,
            manifest: manifest,
            requiredSecrets: requiredSecrets,
            status: initialStatus,
            notes: reason
        )

        do {
            try draftStore.create(draft)
        } catch {
            return err(id, "Could not save draft: \(error.localizedDescription)")
        }

        vmState?.logActivity(.toolCalled, appID: appID, title: "Drafted self-learn tool '\(manifest.name)'", detail: "id=\(manifest.id) auth=\(authType.rawValue) actions=\(actions.count)")

        // Build the agent's prompt-back text. The model echoes
        // `summary_for_user` to the user verbatim before doing anything
        // else — it's the user-visible "I want to do this" handshake.
        let summary = buildProposeSummary(
            name: manifest.name,
            actions: actions,
            endpoint: endpoint,
            requiredSecrets: requiredSecrets
        )

        let response: [String: Any] = [
            "draft_id": proposedID,
            "status": initialStatus == .ready ? "ready_to_install" : "awaiting_credentials",
            "summary_for_user": summary,
            "missing_credentials": requiredSecrets.filter { !$0.captured }.map { ["name": $0.name, "hint": $0.hint] }
        ]
        return jsonOK(id, response)
    }

    private func buildProposeSummary(
        name: String,
        actions: [CustomToolAction],
        endpoint: String,
        requiredSecrets: [SecretRequirement]
    ) -> String {
        let actionList = actions.map { "\($0.method.rawValue) \($0.name)" }.joined(separator: ", ")
        let actionPlural = actions.count == 1 ? "action" : "actions"
        var s = "I'd like to build a \(name) tool with \(actions.count) \(actionPlural) (\(actionList)) against \(endpoint)."
        if requiredSecrets.isEmpty {
            s += " It needs no credentials, so I can install it right away."
        } else if requiredSecrets.count == 1 {
            let r = requiredSecrets[0]
            s += " To use it I'll need your \(r.name)" + (r.hint.isEmpty ? "" : " (\(r.hint))") + "."
            s += " Want me to ask for it?"
        } else {
            let list = requiredSecrets.map { r in
                "\(r.name)" + (r.hint.isEmpty ? "" : " (\(r.hint))")
            }.joined(separator: ", ")
            s += " To use it I'll need: \(list). Want me to ask?"
        }
        return s
    }

    // MARK: - request_credential

    private func executeRequestCredential(call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        guard let draftID = nonEmpty(call.arguments["draft_id"]?.stringValue) else {
            return err(id, "Missing 'draft_id'.")
        }
        guard let keyName = nonEmpty(call.arguments["key_name"]?.stringValue) else {
            return err(id, "Missing 'key_name'.")
        }

        guard let draft = draftStore.find(draftID) else {
            return err(id, "No draft with id '\(draftID)'. Call self_learn_list_drafts to see available drafts.")
        }
        if draft.status == .installed {
            return err(id, "Draft '\(draftID)' is already installed. The tool is callable as custom__\(draftID)__<action>.")
        }
        if draft.status == .discarded {
            return err(id, "Draft '\(draftID)' has been discarded.")
        }

        guard let requirement = draft.requiredSecrets.first(where: { $0.name == keyName }) else {
            let names = draft.requiredSecrets.map(\.name).joined(separator: ", ")
            return err(id, "Draft '\(draftID)' has no secret requirement named '\(keyName)'. Known: \(names.isEmpty ? "(none)" : names).")
        }
        if requirement.captured {
            return err(id, "The secret '\(keyName)' for draft '\(draftID)' has already been captured. Install the tool with self_learn_install_tool, or call self_learn_discard_draft to start over.")
        }

        // Compute the canonical on-disk URL the SAVE handler will write to.
        // Going through `pathForToolSecret` guarantees the displayed path is
        // byte-identical to what `writeToolSecret` lands on (same slug rules).
        let storagePath = credentialsLock.pathForToolSecret(toolID: draft.id, keyName: requirement.name)

        let request = CredentialCaptureRequest(
            draftID: draft.id,
            toolDisplayName: Self.sanitize(draft.manifest.name),
            keyName: Self.sanitize(requirement.name),
            hint: Self.sanitize(requirement.hint),
            storagePath: storagePath
        )

        // Single-flight queue — if a sheet is already open for a different
        // request, await its resolution before presenting ours. Same
        // queueing pattern as `CredentialsLock.requestUnlock` (lines
        // 168-186 of CredentialsLock.swift).
        if pendingCaptureContinuation != nil {
            await waitForOutstandingCapture()
        }

        let typedValue: String? = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            pendingCaptureContinuation = cont
            pendingCaptureRequest = request
        }

        guard let value = typedValue else {
            // User hit Deny (or sheet was force-cleared). NO state change
            // to the draft — agent can re-call request_credential for the
            // same key later.
            vmState?.logActivity(.toolResult, appID: appID, title: "User denied credential capture", detail: "draft=\(draft.id) key=\(requirement.name)")
            return jsonOK(id, ["granted": false])
        }

        // Persist via the lock. NEVER log the value — neither here, nor
        // in any helper down the call stack.
        do {
            try await credentialsLock.writeToolSecret(
                toolID: draft.id,
                keyName: requirement.name,
                value: Data(value.utf8)
            )
        } catch {
            return err(id, "Could not save credential: \(error.localizedDescription)")
        }

        // Mark captured in the draft store. This auto-promotes status to
        // `.ready` if every requirement is now captured (per
        // `ToolDraftStore.markCredentialCaptured` semantics).
        do {
            try draftStore.markCredentialCaptured(draftID: draft.id, secretName: requirement.name)
        } catch {
            // The secret IS on disk — but the draft record didn't get
            // updated. Surface the inconsistency so the agent can react;
            // the user can clean up via discard_draft if needed.
            return err(id, "Saved credential but failed to update draft state: \(error.localizedDescription)")
        }

        // Re-fetch to read post-capture status. Don't echo the value into
        // the activity log — only a sanitised description.
        let updated = draftStore.find(draft.id)
        let newStatus = updated?.status ?? draft.status
        vmState?.logActivity(.toolResult, appID: appID, title: "Captured credential for '\(draft.manifest.name)'", detail: "draft=\(draft.id) key=\(requirement.name) draft_status=\(newStatus.rawValue)")

        // Build the storage-display string in the form the plan promises
        // (`AgentTools/<id>/<keyName>`). Pull the actual on-disk
        // components from `pathForToolSecret` so the displayed slugs
        // match what's actually written — for inputs that are already
        // slug-clean (the typical Mastodon/CoinGecko case) this is
        // byte-identical to `\(draft.id)/\(requirement.name)`, but for
        // exotic names with spaces/punctuation the user gets the real
        // slug (which they'd see in Finder if they navigated there).
        let stored = credentialsLock.pathForToolSecret(toolID: draft.id, keyName: requirement.name)
        let storedKey = stored.deletingPathExtension().lastPathComponent
        let storedID = stored.deletingLastPathComponent().lastPathComponent
        let storedAt = "AgentTools/\(storedID)/\(storedKey)"
        let response: [String: Any] = [
            "granted": true,
            "stored_at": storedAt,
            "draft_status": newStatus.rawValue
        ]
        return jsonOK(id, response)
    }

    /// Block until the currently-pending capture resolves. Used by
    /// `executeRequestCredential` when a second request arrives while one
    /// is in flight. Mirrors `CredentialsLock.requestUnlock`'s queue dance.
    private func waitForOutstandingCapture() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Task { @MainActor [weak self] in
                guard let self else {
                    cont.resume()
                    return
                }
                for await _ in self.$pendingCaptureRequest.values {
                    if self.pendingCaptureContinuation == nil {
                        cont.resume()
                        return
                    }
                }
                cont.resume()
            }
        }
    }

    // MARK: - install_tool

    private func executeInstallTool(call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        guard let draftID = nonEmpty(call.arguments["draft_id"]?.stringValue) else {
            return err(id, "Missing 'draft_id'.")
        }
        guard let draft = draftStore.find(draftID) else {
            return err(id, "No draft with id '\(draftID)'. Call self_learn_list_drafts to see available drafts.")
        }
        if draft.status == .installed {
            return err(id, "Draft '\(draftID)' is already installed.")
        }
        if draft.status == .discarded {
            return err(id, "Draft '\(draftID)' has been discarded.")
        }

        // Reject if any required secret is uncaptured. The error message
        // lists the missing keys so the agent knows exactly what to ask
        // for next.
        let missing = draft.requiredSecrets.filter { !$0.captured }
        if !missing.isEmpty {
            let list = missing.map { $0.name }.joined(separator: ", ")
            return err(id, "Draft '\(draftID)' is not ready to install — missing credentials: \(list). Call self_learn_request_credential for each missing key first.")
        }

        // Defensive re-validate. Manifest could have been mutated through
        // some future code path, or an external edit could have corrupted
        // the persisted JSON. Better to surface the failure here than to
        // wedge the install.
        if let validationErr = CustomToolManifest.validate(draft.manifest) {
            return err(id, "Manifest validation failed at install: \(validationErr)")
        }

        // Re-validate auth_header against RFC 7230 token grammar. The
        // propose-time check (isValidHTTPHeaderName) is the primary gate,
        // but drafts persist for up to 30 days and tool_drafts.json could
        // be tampered between propose and install.
        if let headerName = draft.manifest.auth.header, !headerName.isEmpty {
            if !isValidHTTPHeaderName(headerName) {
                return err(id, "auth_header '\(headerName)' contains characters that would enable header smuggling. Reject at install.")
            }
        }

        // Reject if id collision arose between draft creation and now (a
        // separate flow could have installed a manifest with the same id
        // through the user-driven Custom Tools panel).
        if customToolManager.manifests.contains(where: { $0.id == draft.manifest.id }) {
            return err(id, "A tool with id '\(draft.manifest.id)' was installed externally between draft and install. Pick a different slug or uninstall the conflicting tool first.")
        }

        // Install — this persists the manifest, registers the bridge,
        // invalidates the def cache. Tool becomes callable on the next
        // model turn (or this turn if the model loops).
        do {
            _ = try customToolManager.install(draft.manifest)
        } catch {
            return err(id, "CustomToolManager rejected install: \(error.localizedDescription)")
        }

        // Mark draft installed. Idempotent — `markInstalled` no-ops if
        // already installed (which it shouldn't be by the guard above).
        do {
            try draftStore.markInstalled(draftID: draft.id)
        } catch {
            // The manifest IS installed — the bridge is live and tools
            // are callable — but we couldn't update the draft record.
            // Surface clearly so the user can discard the stale draft
            // through the Settings UI; the install itself succeeded.
            BiscuitsLog.security.warning(
                "self_learn: install succeeded but draft record update failed for '\(draft.id, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
        }

        // Audit trail — every self-learn tool that lands on the agent's
        // call surface gets one log line so a future review can see what
        // got built when. Name + id are non-secret.
        BiscuitsLog.security.notice(
            "Installed self-learn tool: '\(draft.manifest.name, privacy: .public)' [\(draft.manifest.id, privacy: .public)] with \(draft.manifest.tools.count, privacy: .public) action(s)"
        )

        vmState?.logActivity(.toolResult, appID: appID, title: "Installed self-learn tool '\(draft.manifest.name)'", detail: "id=\(draft.manifest.id) actions=\(draft.manifest.tools.count)")

        let toolNames = draft.manifest.tools.map {
            CustomToolManifest.qualifiedName(manifestID: draft.manifest.id, actionName: $0.name)
        }
        let response: [String: Any] = [
            "installed": true,
            "tool_names": toolNames
        ]
        return jsonOK(id, response)
    }

    // MARK: - test_tool

    private func executeTestTool(call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        guard let toolID = nonEmpty(call.arguments["tool_id"]?.stringValue) else {
            return err(id, "Missing 'tool_id'.")
        }

        // Look up an INSTALLED manifest. test_tool intentionally won't run
        // against a draft — install first, then smoke-test.
        guard let manifest = customToolManager.manifests.first(where: { $0.id == toolID }) else {
            return err(id, "No installed tool with id '\(toolID)'. Either it isn't installed yet (call self_learn_install_tool first) or it was uninstalled through the Settings panel.")
        }

        // Pick the first GET action that has no required parameters. For
        // Phase E this is acceptable; future revisions can take a
        // `test_args` map and try parameterised actions too.
        guard let action = manifest.tools.first(where: { $0.method == .GET && $0.parameters.allSatisfy { !$0.required } }) else {
            return err(id, "Tool '\(toolID)' has no GET action with zero required parameters — can't smoke-test automatically. Call one of its actions directly with appropriate arguments to verify wiring.")
        }

        guard let bridge = customToolManager.bridges[toolID] else {
            return err(id, "Tool '\(toolID)' is not currently registered with the router. Try restarting Biscuits.")
        }

        // Synthesize a tool call against the bridge directly — bypassing
        // the permission matrix. That's the right behaviour: the user
        // already confirmed `self_learn_test_tool` itself (it's `.confirm`
        // in the permission matrix), and the smoke test is the entire
        // point of the call.
        let qualified = CustomToolManifest.qualifiedName(manifestID: manifest.id, actionName: action.name)
        let synthetic = ToolCall(name: qualified, arguments: [:])
        let result = await bridge.execute(synthetic)

        // The bridge encodes "HTTP NNN:\n<body>" for non-2xx, plain body
        // for 2xx (truncated to 8 KB). Heuristically pull the status
        // back out for the structured response.
        let (status, preview) = parseSmokeResult(result.content, isError: result.isError)

        // BUG FIX: `status as Any` would box an `Int?` value; when nil, this
        // produces an Optional that `JSONSerialization.data(withJSONObject:)`
        // rejects with "Invalid type in JSON write". `jsonOK` then swallowed
        // the error via `try?` and returned `"{}"`. Use `NSNull()` for the
        // nil case so the agent sees `{"http_status": null, ...}` cleanly.
        var response: [String: Any] = [
            "body_preview": preview,
            "is_error": result.isError,
            "action_called": action.name
        ]
        if let status {
            response["http_status"] = status
        } else {
            response["http_status"] = NSNull()
        }
        return jsonOK(id, response)
    }

    /// Best-effort parse of the bridge's `result.content` shape. Returns
    /// the integer status (or nil if we can't infer one) and a body
    /// preview capped at 500 chars.
    private func parseSmokeResult(_ content: String, isError: Bool) -> (Int?, String) {
        let preview = String(content.prefix(500))
        // Error path uses "HTTP NNN:\n<body>" prefix.
        if isError, content.hasPrefix("HTTP "),
           let colon = content.firstIndex(of: ":") {
            let after = content.index(content.startIndex, offsetBy: 5)
            if after < colon {
                let codeStr = content[after..<colon].trimmingCharacters(in: .whitespaces)
                if let code = Int(codeStr) {
                    return (code, preview)
                }
            }
        }
        // 2xx path returns plain body — no status prefix. Caller can read
        // is_error and assume success-class status.
        if !isError {
            return (200, preview)
        }
        // Network failure (no HTTP exchange happened).
        return (nil, preview)
    }

    // MARK: - list_drafts

    private func executeListDrafts(call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let drafts = draftStore.all().map { draft -> [String: Any] in
            [
                "draft_id": draft.id,
                "name": draft.manifest.name,
                "status": draft.status.rawValue,
                "missing_credentials": draft.requiredSecrets
                    .filter { !$0.captured }
                    .map { ["name": $0.name, "hint": $0.hint] },
                "created_at": iso.string(from: draft.createdAt)
            ]
        }
        return jsonOK(id, ["drafts": drafts])
    }

    // MARK: - discard_draft

    private func executeDiscardDraft(call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        guard let draftID = nonEmpty(call.arguments["draft_id"]?.stringValue) else {
            return err(id, "Missing 'draft_id'.")
        }
        guard let draft = draftStore.find(draftID) else {
            return err(id, "No draft with id '\(draftID)'.")
        }

        // CRITICAL: refuse to discard a draft whose tool is currently installed
        // and callable. Without this guard, the agent (or a UI mis-click)
        // can call discard_draft on an installed tool, which would purge the
        // captured credentials while leaving the manifest registered — every
        // subsequent call to that tool fails with "no credentials" and the
        // user has no idea what happened. The caller must `uninstall_tool`
        // first.
        if draft.status == .installed {
            return err(id, "Refusing to discard draft '\(draft.id)' because the tool is currently installed. Uninstall it first via the self_learn_uninstall_tool tool or the Settings UI.")
        }

        // Purge any captured secrets from disk BEFORE we drop the draft —
        // if the draft removal fails, we don't want orphan ciphertext sitting
        // around. Use the lock's canonical directory helper so the slug
        // rules match `writeToolSecret` exactly.
        let secretsDir = credentialsLock.directoryForToolSecrets(toolID: draft.id)
        let fm = FileManager.default
        if fm.fileExists(atPath: secretsDir.path) {
            do {
                try fm.removeItem(at: secretsDir)
                BiscuitsLog.security.notice(
                    "Purged captured secrets for discarded self-learn draft '\(draft.id, privacy: .public)' at \(secretsDir.path, privacy: .public)"
                )
            } catch {
                // Logged but not fatal — the draft removal still proceeds.
                // The user can manually delete the dir via Finder if needed.
                BiscuitsLog.security.warning(
                    "self_learn: failed to purge secrets dir for draft '\(draft.id, privacy: .public)': \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        do {
            try draftStore.discard(draftID: draft.id)
        } catch {
            return err(id, "Could not discard draft: \(error.localizedDescription)")
        }

        vmState?.logActivity(.toolCalled, appID: appID, title: "Discarded self-learn draft", detail: "id=\(draft.id) name=\(draft.manifest.name)")

        return jsonOK(id, ["discarded": true])
    }

    // MARK: - UI entry points (Phase F — Settings drafts view)
    //
    // The Settings panel needs to drive install / discard / uninstall from
    // SwiftUI buttons. The agent-tool entry points above (executeInstallTool /
    // executeDiscardDraft) are shaped for `ToolCall` -> `ToolResultPayload`
    // dispatch and embed their error reporting in result-body strings, which
    // is the wrong shape for SwiftUI. The three methods below wrap the same
    // core logic in async-throwing entry points so the UI can `try await` and
    // catch a typed error to surface inline. Logging posture matches the
    // tool-call paths (BiscuitsLog.security.notice for install/uninstall,
    // BiscuitsLog.plugin.notice for discard) so the audit trail is the same
    // regardless of whether the action originated from an agent tool call or
    // a user click in Settings.

    /// Install a draft via the same logic the agent uses but called from the
    /// Settings UI. Throws `SelfLearnUIError` on validation/install failure
    /// so the caller can surface the message inline next to the row.
    /// - Note: This is the user-driven equivalent of `executeInstallTool`.
    ///   The two paths converge on `customToolManager.install(_:)` and
    ///   `draftStore.markInstalled(...)`; the validation pre-flight is
    ///   identical so a draft that the agent could install will install
    ///   from the UI, and vice-versa.
    func installDraft(draftID: String) async throws {
        guard let draft = draftStore.find(draftID) else {
            throw SelfLearnUIError.draftNotFound(draftID)
        }
        if draft.status == .installed {
            throw SelfLearnUIError.alreadyInstalled(draftID)
        }
        if draft.status == .discarded {
            throw SelfLearnUIError.discarded(draftID)
        }
        let missing = draft.requiredSecrets.filter { !$0.captured }
        if !missing.isEmpty {
            throw SelfLearnUIError.missingCredentials(missing.map { $0.name })
        }
        if let validationErr = CustomToolManifest.validate(draft.manifest) {
            throw SelfLearnUIError.invalidManifest(validationErr)
        }
        if customToolManager.manifests.contains(where: { $0.id == draft.manifest.id }) {
            throw SelfLearnUIError.idCollision(draft.manifest.id)
        }
        do {
            _ = try customToolManager.install(draft.manifest)
        } catch {
            throw SelfLearnUIError.installRejected(error.localizedDescription)
        }
        // Idempotent — `markInstalled` no-ops if already installed.
        try? draftStore.markInstalled(draftID: draft.id)

        BiscuitsLog.security.notice(
            "Installed self-learn tool from Settings: '\(draft.manifest.name, privacy: .public)' [\(draft.manifest.id, privacy: .public)] with \(draft.manifest.tools.count, privacy: .public) action(s)"
        )
        vmState?.logActivity(.toolResult, appID: appID, title: "Installed self-learn tool '\(draft.manifest.name)' (Settings)", detail: "id=\(draft.manifest.id) actions=\(draft.manifest.tools.count)")
    }

    /// Discard a draft and purge any captured secrets on disk. Throws
    /// `SelfLearnUIError` if the draft doesn't exist; secret-purge failures
    /// are logged and swallowed (the user can clean up via Finder if needed)
    /// so the draft removal still proceeds.
    /// - Note: User-driven equivalent of `executeDiscardDraft`.
    func discardDraft(draftID: String) async throws {
        guard let draft = draftStore.find(draftID) else {
            throw SelfLearnUIError.draftNotFound(draftID)
        }
        purgeCapturedSecrets(forDraft: draft)
        do {
            try draftStore.discard(draftID: draft.id)
        } catch {
            throw SelfLearnUIError.discardFailed(error.localizedDescription)
        }
        BiscuitsLog.plugin.notice(
            "Discarded self-learn draft from Settings: '\(draft.manifest.name, privacy: .public)' [\(draft.id, privacy: .public)]"
        )
        vmState?.logActivity(.toolCalled, appID: appID, title: "Discarded self-learn draft (Settings)", detail: "id=\(draft.id) name=\(draft.manifest.name)")
    }

    /// Uninstall a previously-installed manifest. Removes it from
    /// `CustomToolManager` so it stops being callable AND purges any
    /// captured `Credentials/AgentTools/<id>/` secrets so the vault doesn't
    /// leak orphan ciphertext. The draft record itself stays in
    /// `ToolDraftStore` as historical evidence (status remains `.installed`
    /// but `customToolManager.isInstalled(id)` will now return false; the
    /// SelfLearnDraftsView surfaces this distinction by checking the live
    /// install state on every render).
    /// - Note: There is no agent-tool equivalent of this — uninstall is
    ///   intentionally Settings-only (Killerfeature1.md §13).
    func uninstallDraft(draftID: String) async throws {
        guard let draft = draftStore.find(draftID) else {
            throw SelfLearnUIError.draftNotFound(draftID)
        }
        if !customToolManager.isInstalled(draft.id) {
            throw SelfLearnUIError.notInstalled(draftID)
        }
        // Manager teardown — also removes the keychain auth secret for
        // legacy `.keychain` manifests, which is fine: self-learn-built
        // manifests use `.workspaceAgentTools` so the keychain entry is
        // empty and the call is a no-op.
        customToolManager.uninstall(draft.id)
        // Purge the workspace-vault secrets too. `CustomToolManager.uninstall`
        // doesn't know about `Credentials/AgentTools/` — that's the lock's
        // domain — so we have to do it here. Same purge logic as discard.
        purgeCapturedSecrets(forDraft: draft)
        BiscuitsLog.security.notice(
            "Uninstalled self-learn tool from Settings: '\(draft.manifest.name, privacy: .public)' [\(draft.id, privacy: .public)]"
        )
        vmState?.logActivity(.toolResult, appID: appID, title: "Uninstalled self-learn tool '\(draft.manifest.name)' (Settings)", detail: "id=\(draft.id)")
    }

    /// Shared between `discardDraft` (UI) and `executeDiscardDraft` (agent
    /// tool) and `uninstallDraft` (UI). Removes any captured secrets under
    /// `Credentials/AgentTools/<id>/`. Failures are logged but never thrown
    /// — the draft removal must still proceed even if the FS purge fails
    /// (user can clean up via Finder), and an install rollback after a
    /// successful manifest install is a worse experience than leaving
    /// orphan ciphertext for the user to clear manually.
    private func purgeCapturedSecrets(forDraft draft: ToolDraft) {
        let secretsDir = credentialsLock.directoryForToolSecrets(toolID: draft.id)
        let fm = FileManager.default
        guard fm.fileExists(atPath: secretsDir.path) else { return }
        do {
            try fm.removeItem(at: secretsDir)
            BiscuitsLog.security.notice(
                "Purged captured secrets for self-learn draft '\(draft.id, privacy: .public)' at \(secretsDir.path, privacy: .public)"
            )
        } catch {
            BiscuitsLog.security.warning(
                "self_learn: failed to purge secrets dir for draft '\(draft.id, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    // MARK: - SwiftUI sheet callbacks

    /// Called by `CredentialCaptureSheet`'s Save button. Resumes the
    /// pending continuation with the user-typed value. Stale request IDs
    /// are silently dropped — same defensive posture as
    /// `CredentialsLock.resolveGrant`.
    ///
    /// CRITICAL: The `value` parameter is held in this function's stack
    /// frame for the duration of the resume. It is NOT logged, NOT
    /// echoed, NOT stored. The continuation forwards it to
    /// `executeRequestCredential` which writes it directly into the
    /// AES-sealed vault. After this method returns, the value is
    /// unreachable from this object.
    func resolveCapture(requestID: UUID, value: String) {
        guard let request = pendingCaptureRequest, request.id == requestID else { return }
        let cont = pendingCaptureContinuation
        pendingCaptureContinuation = nil
        pendingCaptureRequest = nil
        cont?.resume(returning: value)
    }

    /// Called by `CredentialCaptureSheet`'s Deny button (or by the
    /// programmatic dismissal in the Binding setter when the sheet
    /// closes without a resolve). Resumes the pending continuation with
    /// `nil`. Stale request IDs are silently dropped.
    func denyCapture(requestID: UUID) {
        guard let request = pendingCaptureRequest, request.id == requestID else { return }
        let cont = pendingCaptureContinuation
        pendingCaptureContinuation = nil
        pendingCaptureRequest = nil
        cont?.resume(returning: nil)
    }

    // MARK: - VMAppToolProvider helpers

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "self_learn_propose_tool":
            let name = call.arguments["proposed_name"]?.stringValue ?? "(unnamed)"
            return "Drafting self-learn tool '\(name)'"
        case "self_learn_request_credential":
            let draft = call.arguments["draft_id"]?.stringValue ?? "(?)"
            let key = call.arguments["key_name"]?.stringValue ?? "(?)"
            return "Requesting credential for draft '\(draft)' (key: \(key))"
        case "self_learn_install_tool":
            let draft = call.arguments["draft_id"]?.stringValue ?? "(?)"
            return "Installing self-learn tool from draft '\(draft)'"
        case "self_learn_test_tool":
            let toolID = call.arguments["tool_id"]?.stringValue ?? "(?)"
            return "Smoke-testing self-learn tool '\(toolID)'"
        case "self_learn_list_drafts":
            return "Listing self-learn drafts"
        case "self_learn_discard_draft":
            let draft = call.arguments["draft_id"]?.stringValue ?? "(?)"
            return "Discarding self-learn draft '\(draft)'"
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // Only `list_drafts` is a pure read. `propose_tool` and
        // `discard_draft` mutate the draft store, even though the matrix
        // resolves them to `.auto` (their state is purely internal —
        // no external side effects). Reporting non-read-only here is
        // belt-and-braces against any future code path that gates on
        // `isReadOnly` (e.g. audit logs that skip read-only calls).
        return toolName == "self_learn_list_drafts"
    }

    /// `AgentToolProvider.executeStandard` — required by the protocol but
    /// we don't use the structured-output path. The `execute(_:)`
    /// implementation in this class shadows the protocol-extension
    /// default that would otherwise call this. Provide a forwarding stub
    /// so any future call to `executeStandard` still works (e.g. if a
    /// new dispatcher is added that prefers the structured interface).
    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let call = ToolCall(name: input.toolName, arguments: input.parameters)
        let result = await execute(call)
        let metadata = AgentToolMetadata.measured(start: start, toolVersion: toolVersion)
        if result.isError {
            return .failure(
                AgentToolError(code: "SELF_LEARN_ERROR", message: result.content, retryable: false, suggestedFix: nil),
                metadata: metadata
            )
        }
        return .success(.text(result.content), metadata: metadata)
    }

    // MARK: - Helpers

    /// Slug grammar — lowercase letters, digits, hyphens. Non-empty.
    private func isValidSlug(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        return s.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Trim whitespace and return nil if empty. Threads through every
    /// optional-string arg extraction.
    private func nonEmpty(_ s: String?) -> String? {
        guard let s else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Sanitise a free-form string for inclusion in a UI prompt (the
    /// capture sheet's hint subtitle). Strips control chars, trims
    /// whitespace, caps at 200 chars. Mirrors `CredentialsApp.sanitize`
    /// (lines 366-371 of CredentialsApp.swift) verbatim — both are
    /// guarding against an adversarial agent stretching a dialog or
    /// injecting control sequences.
    private static func sanitize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // BUG FIX (LOW-1): the conditional expression returned `" "` (String
        // literal) on one branch and `Character($0)` on the other; Swift
        // currently infers Character for both by coercing the String literal
        // to Character, but that inference is brittle to future compiler
        // changes. Use explicit `Character(" ")` on both branches.
        let safe = trimmed.unicodeScalars.map { scalar -> Character in
            CharacterSet.controlCharacters.contains(scalar)
                ? Character(" ")
                : Character(scalar)
        }
        let reduced = String(safe)
        return reduced.count > 200 ? String(reduced.prefix(200)) : reduced
    }

    /// Encode a JSON object as the tool result body. The agent receives
    /// stringified JSON, which it then parses on its side. Pretty-printing
    /// is off so the on-the-wire bytes stay compact.
    private func jsonOK(_ id: String, _ obj: [String: Any]) -> ToolResultPayload {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? "{}"
        return ToolResultPayload(toolCallID: id, content: text)
    }

    private func ok(_ id: String, _ content: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: content)
    }

    private func err(_ id: String, _ message: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: "Error: \(message)", isError: true)
    }
}

// MARK: - UI errors (Phase F)

/// Typed errors for the Settings-driven entry points (`installDraft`,
/// `discardDraft`, `uninstallDraft`). The `errorDescription` is what shows
/// up under the row in `SelfLearnDraftsView`; phrase as actionable user-
/// facing messages, not diagnostics. Mirrors the posture of
/// `ToolDraftStoreError` and `CustomToolError` — short, prescriptive,
/// no leaked file paths.
enum SelfLearnUIError: LocalizedError, Equatable {
    case draftNotFound(String)
    case alreadyInstalled(String)
    case discarded(String)
    case missingCredentials([String])
    case invalidManifest(String)
    case idCollision(String)
    case installRejected(String)
    case discardFailed(String)
    case notInstalled(String)

    var errorDescription: String? {
        switch self {
        case .draftNotFound(let id):
            return "Draft '\(id)' was removed. Refresh the list."
        case .alreadyInstalled(let id):
            return "Draft '\(id)' is already installed."
        case .discarded(let id):
            return "Draft '\(id)' has been discarded and can't be installed."
        case .missingCredentials(let names):
            let list = names.joined(separator: ", ")
            return "Missing credentials: \(list). Ask the agent to capture them first, or discard the draft."
        case .invalidManifest(let detail):
            return "Manifest is invalid: \(detail)"
        case .idCollision(let id):
            return "A tool with id '\(id)' was installed externally. Pick a different slug or uninstall the conflicting tool first."
        case .installRejected(let detail):
            return "Install failed: \(detail)"
        case .discardFailed(let detail):
            return "Discard failed: \(detail)"
        case .notInstalled(let id):
            return "Tool '\(id)' isn't currently installed."
        }
    }
}

// MARK: - Header name validator

/// RFC 7230 token grammar for HTTP header names. Rejects any string containing
/// CR / LF / NUL / whitespace / control chars / `:` / separators that would
/// allow header smuggling when interpolated into request headers.
private func isValidHTTPHeaderName(_ name: String) -> Bool {
    guard !name.isEmpty, name.count <= 256 else { return false }
    // RFC 7230 token: 1*tchar
    //   tchar = "!" / "#" / "$" / "%" / "&" / "'" / "*" / "+" / "-" / "." /
    //           "^" / "_" / "`" / "|" / "~" / DIGIT / ALPHA
    let allowed = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~")
        .union(.alphanumerics)
    return name.unicodeScalars.allSatisfy { allowed.contains($0) }
}
