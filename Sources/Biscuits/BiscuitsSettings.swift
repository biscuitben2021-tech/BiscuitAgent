import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Agent Network Peer Configuration

/// Configures a single network peer that the Biscuits agent can communicate
/// with on behalf of the user. This is SEPARATE from the platform gateway
/// (gateway = user talks to THEIR OWN agent remotely; network = agent talks
/// to OTHER PEOPLE on behalf of the user).
/// BUG FIX (C2-5, CRITICAL): custom `init(from:)` protects against
/// `keyNotFound` when new fields are added to this nested struct.
struct AgentNetworkPeerConfig: Codable, Equatable, Identifiable {
    let id: UUID
    /// Human-readable name for this peer (e.g. "Alice", "Client Corp").
    var displayName: String
    /// Platform to reach this peer: "telegram", "slack", "discord", "whatsapp", "websocket".
    var platform: String
    /// Platform-specific identifier: Telegram chat ID, Slack channel ID,
    /// Discord channel ID, WhatsApp phone number, or WebSocket URL.
    var identifier: String
    /// Peer's role in relation to the user's agent.
    var role: AgentNetworkPeerRole
    /// What the agent is permitted to share with this peer.
    var permissions: AgentNetworkPeerPermissions
    /// Whether this peer is currently active and reachable.
    var isActive: Bool

    init(
        id: UUID = UUID(),
        displayName: String,
        platform: String,
        identifier: String,
        role: AgentNetworkPeerRole = .collaborator,
        permissions: AgentNetworkPeerPermissions = AgentNetworkPeerPermissions(),
        isActive: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.platform = platform
        self.identifier = identifier
        self.role = role
        self.permissions = permissions
        self.isActive = isActive
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? ""
        identifier = try c.decodeIfPresent(String.self, forKey: .identifier) ?? ""
        role = try c.decodeIfPresent(AgentNetworkPeerRole.self, forKey: .role) ?? .collaborator
        permissions = try c.decodeIfPresent(AgentNetworkPeerPermissions.self, forKey: .permissions) ?? AgentNetworkPeerPermissions()
        isActive = try c.decodeIfPresent(Bool.self, forKey: .isActive) ?? true
    }
}

/// Role of a network peer relative to the user's agent.
enum AgentNetworkPeerRole: String, Codable, CaseIterable, Equatable {
    /// A client who sends requirements and receives deliverables.
    case client
    /// A collaborator who works alongside the agent.
    case collaborator
    /// An observer who receives progress updates but doesn't send tasks.
    case observer

    var displayName: String {
        switch self {
        case .client: return "Client"
        case .collaborator: return "Collaborator"
        case .observer: return "Observer"
        }
    }

    var description: String {
        switch self {
        case .client: return "Sends requirements, receives deliverables"
        case .collaborator: return "Works alongside the agent, two-way communication"
        case .observer: return "Receives progress updates (read-only)"
        }
    }
}

/// Controls what the agent is allowed to share with a network peer.
///
/// BUG FIX (C2-5, CRITICAL): custom `init(from:)` with `decodeIfPresent`
/// so adding new fields never throws `keyNotFound` on existing settings
/// files, which would cascade to the corrupt-file salvage path and dump
/// users back into the first-run wizard.
struct AgentNetworkPeerPermissions: Codable, Equatable {
    /// Can the agent send text messages to this peer?
    var canSendMessages: Bool = true
    /// Can the agent send files from the workspace?
    var canSendFiles: Bool = false
    /// Can the agent share code from the workspace?
    var canShareCode: Bool = false
    /// Can the agent share workspace file paths?
    var canSharePaths: Bool = false
    /// Can the agent receive and act on messages from this peer?
    var canReceiveMessages: Bool = true
    /// Can the agent receive files from this peer?
    var canReceiveFiles: Bool = false
    /// Maximum message length the agent can send (0 = platform default).
    var maxMessageLength: Int = 0

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        canSendMessages = try c.decodeIfPresent(Bool.self, forKey: .canSendMessages) ?? true
        canSendFiles = try c.decodeIfPresent(Bool.self, forKey: .canSendFiles) ?? false
        canShareCode = try c.decodeIfPresent(Bool.self, forKey: .canShareCode) ?? false
        canSharePaths = try c.decodeIfPresent(Bool.self, forKey: .canSharePaths) ?? false
        canReceiveMessages = try c.decodeIfPresent(Bool.self, forKey: .canReceiveMessages) ?? true
        canReceiveFiles = try c.decodeIfPresent(Bool.self, forKey: .canReceiveFiles) ?? false
        maxMessageLength = try c.decodeIfPresent(Int.self, forKey: .maxMessageLength) ?? 0
    }

    init() {}
}

// MARK: - Platform Gateway Settings

/// BUG FIX (C2-5, CRITICAL): custom `init(from:)` protects against
/// `keyNotFound` when new fields are added to this nested struct.
struct PlatformGatewaySettings: Codable, Equatable {
    var isEnabled: Bool = false
    var enabledPlatforms: [String] = []
    var tunnelEnabled: Bool = false

    /// Per-platform user allowlists. Keys are platform IDs ("telegram", "slack",
    /// "discord", "whatsapp"). Values are arrays of platform-specific user IDs
    /// that are authorized to interact with the agent. When an allowlist is
    /// present and non-empty for a platform, messages from unlisted users are
    /// rejected. When empty or absent, ALL users are allowed (open access).
    ///
    /// Example:
    /// ```
    /// ["telegram": ["123456789", "987654321"], "slack": ["U01ABC2DEF"]]
    /// ```
    var allowedUserIDs: [String: [String]] = [:]

    /// Check whether a given user is authorized on a platform.
    /// Returns true if no allowlist is configured (empty = open access)
    /// or if the user's ID appears in the allowlist.
    func isUserAuthorized(platform: String, userID: String) -> Bool {
        guard let allowlist = allowedUserIDs[platform], !allowlist.isEmpty else {
            return true  // No allowlist configured = open access
        }
        return allowlist.contains(userID)
    }

    /// Per-platform outbound destination allowlists (tooladd4-22-4:16plan.md §2.3).
    /// Keys are platform IDs ("telegram", "slack", "discord", "whatsapp"). Values
    /// are arrays of platform-specific channel/chat/phone IDs that the AGENT
    /// (via `slack_send`, `discord_send`, `telegram_send`, `whatsapp_send`) is
    /// allowed to send outbound messages to. Unlike `allowedUserIDs` (inbound),
    /// an empty allowlist means NO outbound destinations — the agent cannot
    /// send anywhere it wasn't explicitly authorized to, matching the
    /// "never auto-DM new contacts" design decision.
    var allowedOutboundChannels: [String: [String]] = [:]

    /// Check whether the agent is authorized to send outbound messages to the
    /// given destination on the given platform. Fail-closed: an empty or
    /// absent allowlist means NO outbound sends.
    func isOutboundDestinationAllowed(platform: String, destinationID: String) -> Bool {
        guard let allowlist = allowedOutboundChannels[platform], !allowlist.isEmpty else {
            return false
        }
        return allowlist.contains(destinationID)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        enabledPlatforms = try c.decodeIfPresent([String].self, forKey: .enabledPlatforms) ?? []
        tunnelEnabled = try c.decodeIfPresent(Bool.self, forKey: .tunnelEnabled) ?? false
        allowedUserIDs = try c.decodeIfPresent([String: [String]].self, forKey: .allowedUserIDs) ?? [:]
        allowedOutboundChannels = try c.decodeIfPresent([String: [String]].self, forKey: .allowedOutboundChannels) ?? [:]
    }

    init() {}
}

// MARK: - SSH Host Config (tooladd4-22-4:16plan.md §2.4)

/// A single pre-registered SSH host alias. The agent's `ssh_*` tools only
/// accept ALIAS strings (validated as `^[a-z0-9_-]{1,32}$`); raw hostnames
/// are never accepted. This gives the user a single authoritative list of
/// SSH destinations, all stored in the encrypted settings file rather than
/// in `~/.ssh/config` (which a malicious prompt could try to modify).
/// BUG FIX (C2-5, CRITICAL): custom `init(from:)` protects against
/// `keyNotFound` when new fields are added to this nested struct.
struct SSHHostConfig: Codable, Equatable {
    /// DNS name or IP of the target host.
    var host: String
    /// SSH port (default 22).
    var port: Int = 22
    /// Remote username.
    var user: String
    /// Workspace-relative path to the private key file, under
    /// `<workspace>/Credentials/ssh/`. The tool enforces containment and
    /// sets 0600 on the file before use.
    var identityFile: String

    init(host: String = "", port: Int = 22, user: String = "", identityFile: String = "") {
        self.host = host
        self.port = port
        self.user = user
        self.identityFile = identityFile
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        user = try c.decodeIfPresent(String.self, forKey: .user) ?? ""
        identityFile = try c.decodeIfPresent(String.self, forKey: .identityFile) ?? ""
    }
}

// MARK: - Context Compaction Mode

/// Controls how aggressively `ContextCompactor` rolls older turns into a
/// `[Compacted summary of earlier conversation]` block. Trade-off between
/// keeping verbatim context (more tokens) and continuing past long sessions.
enum CompactionMode: String, Codable, CaseIterable, Identifiable {
    /// Never compact. The agent will throw a "token budget exceeded" error
    /// when the budget runs out. Useful for debugging.
    case off
    /// Compact at the configured threshold. Conservative — keeps more
    /// recent verbatim turns and waits longer to fire. Default.
    case conservative
    /// Compact earlier (at ~70% of the configured threshold) and keep
    /// fewer recent turns verbatim. Best for long, multi-hour sessions
    /// where you'd rather pay for fresh summaries than for replaying
    /// every old tool call.
    case aggressive

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off:          return "Off"
        case .conservative: return "Conservative"
        case .aggressive:   return "Aggressive"
        }
    }

    var helpText: String {
        switch self {
        case .off:
            return "Never compact old turns. The agent will stop with a token budget error on long conversations."
        case .conservative:
            return "Compact at the threshold and keep ~10 recent turns verbatim. Default."
        case .aggressive:
            return "Compact earlier and keep ~6 recent turns verbatim. Best for very long sessions."
        }
    }
}

// MARK: - Grounding Mode

/// Anti-hallucination grounding policy. After the agent emits its final
/// assistant message, `GroundingChecker` extracts factual claims and runs
/// cheap deterministic checks against the VM and recent agent events. The
/// mode controls what happens to a message when one of those claims fails.
enum GroundingMode: String, Codable, CaseIterable, Identifiable {
    /// No grounding checks. Fastest, but the agent can fabricate details.
    case off
    /// Run the checks after the message is shown; failed claims appear as
    /// a correction note appended to the bubble. Default.
    case postCheck = "post_check"
    /// Run the checks before the message is shown; failed claims rewrite the
    /// message text in place so the user only ever sees the corrected version.
    case preSend = "pre_send"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "Off"
        case .postCheck: return "Post-check"
        case .preSend: return "Pre-send"
        }
    }

    var helpText: String {
        switch self {
        case .off:
            return "No grounding checks. Fastest, but the agent can fabricate file paths, line numbers, command outputs, and URLs."
        case .postCheck:
            return "After each reply, extract factual claims and verify them. Failed claims are appended as a correction note. Verified replies show a green ✓ pill."
        case .preSend:
            return "Same as post-check, but the message text is rewritten with the correction before showing it. Adds latency for one extra LLM call per turn."
        }
    }
}

// MARK: - Memory Update Mode

/// Controls how the user-memories file (memories.md) is updated after each
/// conversation turn. Trade-off between quality and tokens spent.
enum MemoryUpdateMode: String, Codable, CaseIterable, Identifiable {
    /// Run a small LLM extraction call after every turn. Best quality, costs extra tokens.
    case llmExtract
    /// Run the LLM extractor every 3rd turn AND honor explicit `user_profile_remember` calls.
    case hybrid
    /// Never auto-extract. Only the agent's explicit `user_profile_remember` tool updates memories.
    case toolOnly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .llmExtract: return "Best quality (LLM extract)"
        case .hybrid: return "Hybrid (every 3 turns)"
        case .toolOnly: return "Token saver (tool only)"
        }
    }

    var helpText: String {
        switch self {
        case .llmExtract: return "Runs a small LLM call after every turn to extract new facts. Best quality, costs extra tokens."
        case .hybrid: return "Runs the extractor every 3 turns plus on-demand when the agent decides. Middle ground."
        case .toolOnly: return "Never auto-extracts. Only updates when the agent explicitly remembers something. Cheapest."
        }
    }
}

// MARK: - Model Provider

enum ModelProvider: String, Codable, CaseIterable, Identifiable {
    case none, deepseek, anthropic, openAI, google, ollama, lmStudio, openRouter, custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "Not Set Up"
        case .deepseek: return "DeepSeek"
        case .anthropic: return "Anthropic (Claude)"
        case .openAI: return "OpenAI (GPT)"
        case .google: return "Google (Gemini)"
        case .ollama: return "Ollama"
        case .lmStudio: return "LM Studio"
        case .openRouter: return "OpenRouter"
        case .custom: return "Custom API"
        }
    }

    var subtitle: String {
        switch self {
        case .none: return "Choose a provider to get started"
        case .deepseek: return "Fast, affordable & powerful — API key"
        case .anthropic: return "Claude models — API key"
        case .openAI: return "GPT models — API key or OAuth login"
        case .google: return "Gemini models — API key or OAuth login"
        case .ollama: return "Free — runs on your Mac"
        case .lmStudio: return "Free — runs on your Mac"
        case .openRouter: return "Many models, one key"
        case .custom: return "Any OpenAI-compatible endpoint"
        }
    }

    var systemImage: String {
        switch self {
        case .none: return "questionmark.circle"
        case .deepseek: return "bolt.fill"
        case .anthropic: return "brain.head.profile"
        case .openAI: return "sparkles"
        case .google: return "globe.americas"
        case .ollama, .lmStudio: return "desktopcomputer"
        case .openRouter: return "arrow.triangle.branch"
        case .custom: return "server.rack"
        }
    }

    var requiresAPIKey: Bool {
        switch self {
        case .deepseek, .anthropic, .openAI, .google, .openRouter, .custom: return true
        case .none, .ollama, .lmStudio: return false
        }
    }

    /// Whether this provider is the recommended choice shown at the top of the list.
    var isRecommended: Bool { self == .deepseek }

    /// Whether this provider supports OAuth login as an alternative to API keys.
    var supportsOAuth: Bool {
        switch self {
        case .openAI, .google: return true
        default: return false
        }
    }

    /// The corresponding OAuthProvider, if OAuth is supported.
    var oauthProvider: OAuthProvider? {
        switch self {
        case .openAI: return .openAI
        case .google: return .google
        default: return nil
        }
    }

    var isLocal: Bool { self == .ollama || self == .lmStudio }
    var usesAnthropicAPI: Bool { self == .anthropic }
    var usesGoogleAPI: Bool { self == .google }

    var defaultBaseURL: String {
        switch self {
        case .deepseek: return "https://api.deepseek.com"
        case .anthropic: return "https://api.anthropic.com"
        case .openAI: return "https://api.openai.com"
        case .google: return "https://generativelanguage.googleapis.com"
        case .ollama: return "http://localhost:11434"
        case .lmStudio: return "http://localhost:1234"
        case .openRouter: return "https://openrouter.ai/api"
        case .custom, .none: return ""
        }
    }

    var defaultModelName: String {
        switch self {
        case .deepseek: return "deepseek-chat"
        case .anthropic: return "claude-sonnet-4-5-20250929"
        case .openAI: return "gpt-4o"
        case .google: return "gemini-2.5-flash"
        case .ollama: return "llama3.1"
        case .openRouter: return "anthropic/claude-sonnet-4-5-20250929"
        case .lmStudio, .custom, .none: return ""
        }
    }

    var apiKeyPlaceholder: String {
        switch self {
        case .deepseek: return "sk-..."
        case .anthropic: return "sk-ant-..."
        case .openAI: return "sk-... (or use OAuth login)"
        case .google: return "AIza... (or use OAuth login)"
        case .openRouter: return "sk-or-..."
        case .custom: return "API key"
        default: return ""
        }
    }
}

// MARK: - Auth Method

enum AuthMethod: String, Codable, CaseIterable {
    case apiKey = "api_key"
    case oauth
    case none

    var title: String {
        switch self {
        case .apiKey: return "API Key"
        case .oauth: return "OAuth Login"
        case .none: return "None"
        }
    }
}

// MARK: - Automation Mode

enum AutomationMode: String, Codable, CaseIterable, Identifiable {
    case askFirst = "ask_first"
    case automate

    var id: String { rawValue }
    var title: String {
        switch self {
        case .askFirst: return "Ask me first"
        case .automate: return "Just do it"
        }
    }
    var description: String {
        switch self {
        case .askFirst: return "Biscuits pauses before taking actions."
        case .automate: return "Biscuits acts on its own for most tasks."
        }
    }
}

// MARK: - Independence Level
//
// Used by `UncertaintyCalibrator` to bias the necessary/preferable/unnecessary
// verdict on agent-emitted clarifying questions. The bolder the level, the more
// aggressively borderline questions get dropped (and replaced by an assumption
// logged to plan.md).

enum IndependenceLevel: String, Codable, CaseIterable, Identifiable {
    case cautious
    case balanced
    case bold

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cautious: return "Cautious"
        case .balanced: return "Balanced"
        case .bold:     return "Bold"
        }
    }

    var description: String {
        switch self {
        case .cautious: return "Ask whenever there's a meaningful choice."
        case .balanced: return "Ask only when the answer changes the outcome."
        case .bold:     return "Make assumptions and proceed; only ask if blocked."
        }
    }

    /// Slider position in `0...2`. Used by `SettingsView` so the
    /// three-position picker can render as a discrete slider.
    var sliderValue: Double {
        switch self {
        case .cautious: return 0
        case .balanced: return 1
        case .bold:     return 2
        }
    }

    static func from(sliderValue: Double) -> IndependenceLevel {
        let rounded = Int(sliderValue.rounded())
        switch rounded {
        case 0:  return .cautious
        case 1:  return .balanced
        default: return .bold
        }
    }
}

// MARK: - Self-Critique Mode

enum SelfCritiqueMode: String, Codable, CaseIterable, Identifiable {
    case off
    case askToContinue = "ask_to_continue"
    case autoContinue = "auto_continue"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return "Off"
        case .askToContinue: return "Ask me before refining"
        case .autoContinue: return "Refine automatically"
        }
    }
    var description: String {
        switch self {
        case .off: return "Don't self-rate responses."
        case .askToContinue: return "Rate each response; if it's weak, ask whether to keep improving."
        case .autoContinue: return "Rate each response; quietly keep improving until it's good."
        }
    }
}

// MARK: - Appearance Mode
//
// Lets the user force Light or Dark regardless of the macOS system appearance,
// or follow the system (the default). Applied at the root scene via
// `.preferredColorScheme(...)`; `AnthropicTheme`'s dynamic colors resolve to
// the matching Light or Dark value automatically once SwiftUI flips the
// `colorScheme` environment.

enum AppearanceMode: String, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "Match System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var description: String {
        switch self {
        case .system: return "Follow your macOS appearance setting."
        case .light: return "Always render the app in Light mode (cream background, black text)."
        case .dark: return "Always render the app in Dark mode (near-black background, white text)."
        }
    }
}

// MARK: - Verification Strictness
//
// Controls how `VerificationGate` behaves when AutonomousAgentLoop reaches the
// completion path. `enforce` blocks completion until the agent calls
// `verify_completion` and every claim passes; `warn` lets the loop finish but
// records a warning event when verification was missing or failed; `off`
// disables the gate entirely.

enum VerificationStrictness: String, Codable, CaseIterable, Identifiable {
    case off = "off"
    case warn = "warn"
    case enforce = "enforce"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .warn: return "Warn only"
        case .enforce: return "Enforce"
        }
    }

    var description: String {
        switch self {
        case .off: return "Don't require pre-completion verification."
        case .warn: return "Run the verification gate but only log warnings on failure."
        case .enforce: return "Block completion until verify_completion returns overallPass=true."
        }
    }
}

// MARK: - Biscuits Settings

struct BiscuitsSettings: Codable, Equatable {
    var assistantName: String = "Biscuits"
    var specialInstructions: String = ""
    var modelProvider: ModelProvider = .none
    var authMethod: AuthMethod = .apiKey
    var apiKey: String = ""
    var googleClientID: String = ""   // Required for Google OAuth
    /// OpenAI OAuth client ID. When non-empty, overrides the compiled-in
    /// default so the binary cannot be used as a phishing vector without
    /// modification. Loaded by `OAuthManager` at login time.
    var openAIClientID: String = ""
    var modelName: String = ""
    var apiBaseURL: String = ""
    var automationMode: AutomationMode = .automate
    /// Agent Workspace Freedom — when on, the permission matrix collapses
    /// workspace-scoped mutating tools (files_*, code_*, notes_*, terminal_run,
    /// python_act, db_exec, archive_*, pdf_* writers, document_create_*,
    /// viz_*, ide_git_commit/branch/stash, mcp__*__*, custom__*__*) from
    /// `.confirm` to `.auto`. The seatbelt sandbox profile is still doing the
    /// real containment — the agent is confined to the workspace root and
    /// cannot reach `<workspace>/Credentials/`, host files, or the macOS
    /// system. This setting just stops the matrix from interrupting every
    /// in-workspace write with a confirmation. External-action tools
    /// (email_send, place_order, host_*, credentials_*, ssh_*, gateway sends,
    /// payment_*, share_credentials) keep their stricter levels — those reach
    /// outside the workspace and stay gated.
    var agentWorkspaceFreedomMode: Bool = true
    /// Global default autonomy level. Three tiers shipping in Phase 1:
    ///   `.assisted`       — read-only auto, every mutation/send asks first
    ///   `.workspaceAuto`  — workspace-bounded mutations auto, externals ask
    ///   `.agentAuto`      — Phase 2 placeholder (disabled in picker)
    /// Per-project overrides live in `Project.autonomyOverride`; per-conversation
    /// snapshots live in `Conversation.recordedAutonomyLevel`. The effective
    /// level for any one tool call is resolved by `AutonomyResolver.resolve`.
    var autonomyLevel: AutonomyLevel = .assisted
    /// Phase 2: one-time confirmation flag set when the user has acknowledged
    /// the Agent Auto first-use warning sheet. The picker shows the sheet
    /// the first time the user picks `.agentAuto`; once they accept, this
    /// stays `true` forever (per-device).
    var hasAcknowledgedAgentAuto: Bool = false
    /// Phase 2: global Agent Auto allowlists. Per-project lists live on
    /// `Project.agentAutoAllowlists` and are unioned with this one before
    /// the policy evaluates. Empty by default — a fresh Level 3 task with
    /// no allowlist still requires approval for every external action.
    var agentAutoAllowlists: AgentAutoAllowlists = .empty
    /// Phase 2: per-task caps applied at Level 3. Defaults are conservative
    /// — see `AgentAutoCaps.default`.
    var agentAutoCaps: AgentAutoCaps = .default
    /// Draft Mode toggle state. Persisted so the toggle survives an app
    /// restart — the user shouldn't have to flip it back on every launch.
    /// Mutually exclusive with `planMode` (lives on `VMState`, not here).
    ///
    /// BUG FIX (foundation audit): a non-optional `Bool = false` would
    /// `keyNotFound`-throw on every existing user's settings.json (which
    /// pre-dates this field) — see the milestone-1 audit note further down
    /// for the same pattern used by `multiSessionModeEnabledStorage`.
    /// Synthesized `init(from:)` ignores the property default unless the
    /// type is Optional, so we use Optional storage + a computed
    /// accessor that returns the documented default.
    private var draftModeEnabledStorage: Bool? = nil
    var draftModeEnabled: Bool {
        get { draftModeEnabledStorage ?? false }
        set { draftModeEnabledStorage = newValue }
    }
    var selfCritiqueMode: SelfCritiqueMode = .askToContinue
    var maxCritiqueIterations: Int = 2
    var critiquePassThreshold: Double = 7.0
    /// When true (default), the per-turn self-critique LLM call is suppressed.
    /// `IdleLearningScheduler` runs critique audits separately when the app is
    /// idle. Flip false to restore the legacy per-turn critique behavior.
    var deferCritiqueToIdle: Bool = true
    /// How often (in days) the SLL idle cycle runs. The scheduler waits for the
    /// app to be idle for 30+ minutes AND for at least this many days to have
    /// elapsed since the last cycle. Default is 7 days. Range 1-30.
    var sllIdleIntervalDays: Int = 7
    /// Pre-completion verification gate. Default `.enforce` for autonomous runs;
    /// chat-turn paths read this directly and effectively treat any non-`.off`
    /// value as `.warn` (the chat path doesn't loop, it just records the gate
    /// outcome). Disable globally with `.off`.
    var verificationStrictness: VerificationStrictness = .enforce
    /// Maximum number of times AutonomousAgentLoop will inject a "you must
    /// call verify_completion" reminder before giving up and either failing
    /// the run (enforce) or completing with a warning (warn).
    var maxVerificationReminders: Int = 3
    /// Bias for `UncertaintyCalibrator`. Drives whether borderline clarifying
    /// questions get auto-suppressed (with the assumption logged to plan.md),
    /// downgraded to a "Skip & assume" yellow card, or surfaced as a blocking
    /// red question. Default is balanced — Anthropic's research showed agents
    /// over-ask at ~16% vs the human-baseline ~7%, so even the default biases
    /// slightly toward proceeding.
    var independenceLevel: IndependenceLevel = .balanced
    /// Persistent counter: total assistant turns processed by the calibrator.
    /// Used together with `clarificationAsksTotal` to compute the live ask-rate
    /// shown in the streaming metrics pill. Persisted so the metric survives
    /// app restarts (otherwise the first few turns would dominate the average).
    var clarificationTurnsTotal: Int = 0
    /// Persistent counter: total clarifying questions the calibrator allowed
    /// through (after `unnecessary` suppressions are removed).
    var clarificationAsksTotal: Int = 0
    /// Persistent counter: questions the user actually answered (vs dismissed
    /// via Skip & assume). Used to compute the answer-rate.
    var clarificationAnswersTotal: Int = 0
    var enabledAppIDs: [String] = [
        "files", "browser", "browseruse", "notes", "code", "terminal", "linux",
        "preview", "email", "database", "workspace", "packages",
        "mcp_connections", "host_control", "documents", "pdf"
    ]
    var fallbackModelName: String = ""
    var maxTokensPerMessage: Int = 16_384
    var alwaysRequireApproval: Bool = false
    var clipboardSyncEnabled: Bool = true
    var streamingEnabled: Bool = true
    /// User-facing override for the app's color appearance. Default `.system`
    /// follows the macOS Appearance setting; `.light` and `.dark` pin the
    /// app to that mode regardless of the OS. Applied at the root scene via
    /// `.preferredColorScheme(_:)`; `AnthropicTheme`'s dynamic tokens
    /// resolve to the matching Light/Dark values automatically.
    var appearanceMode: AppearanceMode = .system
    var emailConfig: EmailAccountConfig = EmailAccountConfig()
    var calendarEnabled: Bool = false
    var hasCompletedSetup: Bool = false
    var setupCompletedAt: Date? = nil

    /// BUG FIX (C2-7, CRITICAL): the active profile ID must be persisted so
    /// it survives app restarts. Previously it was only stored as a transient
    /// `@Published` on `BiscuitsSettingsStore` and reset to `nil` on every
    /// launch, breaking per-profile conversation scoping and cost reporting.
    /// Using Optional storage so a missing key in existing settings files
    /// decodes as `nil` (no active profile) rather than throwing.
    var activeProfileID: UUID? = nil

    var localServerEnabled: Bool = false
    var localServerPort: UInt16 = 0  // 0 = auto-assign
    var platformGateway: PlatformGatewaySettings = PlatformGatewaySettings()
    /// Registered SSH host aliases (tooladd4-22-4:16plan.md §2.4). Keys are
    /// alias strings (`^[a-z0-9_-]{1,32}$`), values are connection configs.
    /// Encrypted at rest via `SettingsEncryption` in `save()`/`load()`; the
    /// full map is JSON-serialised then run through the standard
    /// AES-256-GCM envelope just like the other sensitive fields.
    var sshHosts: [String: SSHHostConfig] = [:]
    /// Controls how `memories.md` (the user-profile memory file) is auto-updated.
    /// Default is `.llmExtract` (best quality). Switch to `.toolOnly` to save tokens.
    var memoryUpdateMode: MemoryUpdateMode = .llmExtract
    /// Anti-hallucination grounding policy. `.postCheck` runs the verifier
    /// after each turn and shows corrections inline; `.preSend` rewrites the
    /// message before display; `.off` disables the check entirely.
    var groundingMode: GroundingMode = .postCheck
    /// How aggressively `ContextCompactor` rolls older turns into a summary
    /// when the running session token total approaches `maxTokensPerConversation`.
    var compactionMode: CompactionMode = .conservative
    /// Fraction of `maxTokensPerConversation` at which compaction fires under
    /// `.conservative` mode. Range 0.3 ... 0.95. Default 0.6 (= 60% of budget).
    /// `.aggressive` mode fires at 0.7 × this value; `.off` ignores it.
    var compactionThreshold: Double = 0.6
    /// Whisper model variant. "small" is the sweet spot for M1 Macs:
    /// ~500 MB, runs fast on Neural Engine, decent multilingual accuracy.
    var whisperModel: String = "small"
    /// ISO language code for speech-to-text. Empty string = auto-detect.
    /// Only English ("en") and Chinese ("zh") are supported. Other language
    /// codes are rejected and reset to auto-detect at validation time.
    var whisperLanguage: String = ""

    // MARK: - Terminal settings

    /// Terminal font size in points (8-24). Persisted so the user's preference
    /// survives across sessions. Default 12.
    var terminalFontSize: Int = 12
    /// Terminal color scheme name. Currently only "default" is supported.
    /// Future: "solarized", "monokai", "dracula", etc.
    var terminalColorScheme: String = "default"

    // MARK: - Language Server Protocol (LSP)

    /// Master switch for the LSP subsystem. When true, opening a source file
    /// in the IDE spawns the appropriate language server (pyright / vtsls /
    /// rust-analyzer / gopls / clangd / sourcekit-lsp) and the agent gains
    /// access to the `lsp_*` MCP tools. When false, no language server is
    /// ever spawned and the agent's `lsp_*` tools return an empty /
    /// disabled response — the IDE text editor keeps working but without
    /// diagnostics or hover. Defaults to true.
    var enableLSP: Bool = true

    // MARK: - Appearance

    /// Master switch for the animated golden orb wallpaper on the virtual
    /// desktop. When true (default), `AmbientGoldenWallpaperView` mounts six
    /// drifting orbs with a 30 FPS `TimelineView`. When false, the desktop
    /// renders only the static wallpaper color. Per the project guardrails SwiftUI anti-
    /// pattern #3, the wallpaper view is also auto-disabled when the system
    /// "Reduce Motion" accessibility setting is on, regardless of this flag.
    var enableAmbientWallpaper: Bool = true

    // MARK: - Multi-Session Mode (parallel sessions in one chat pane)

    // BUG FIX (milestone-1 audit): Swift's auto-synthesized
    // `init(from decoder:)` does NOT use property defaults for missing
    // keys — a Bool/Int property with `= false`/`= 4` on the type still
    // requires the JSON key to be present, otherwise decode throws
    // `keyNotFound`. That throw in `BiscuitsSettingsStore.load` triggers
    // the corrupt-file salvage path and dumps every existing user back
    // into the first-run wizard, losing every customised setting.
    //
    // The fix used elsewhere in this codebase (see `Conversation`,
    // `AssistantMessage`) is a custom `init(from:)` that calls
    // `decodeIfPresent` per field. Doing that across all ~150 fields
    // here is impractical. Instead we make the NEW fields Optional so
    // synthesized decoding treats their absence as `nil`, and expose
    // computed accessors that read with the documented default — every
    // call-site sees a non-optional Bool/Int, and serialized JSON omits
    // `null` cleanly when the optional is unset.
    private var multiSessionModeEnabledStorage: Bool? = nil
    private var multiSessionMaxConcurrentStorage: Int? = nil

    /// Master switch for Multi-Session Mode. When true, the chat composer's
    /// plus-button menu surfaces a "Multitask Mode" toggle that swaps the
    /// active-conversation timeline for a grid of session cards — each card
    /// is its own `AssistantService` + `AssistantToolRouter` pair running in
    /// parallel, coordinating via a shared `progress.md` written under
    /// `<workspace>/.biscuits/multi-session/`. Defaults to **off** because
    /// multi-session sends naturally bump up against the dollar/token caps
    /// faster than `CostGovernor` reads update — opt-in keeps surprise
    /// budget consumption from happening on a fresh install.
    ///
    /// Phase A: the flag exists but no UI toggle is wired and the manager
    /// holds it without reacting to it. The grid-mode UI lands in Phase B.
    var multiSessionModeEnabled: Bool {
        get { multiSessionModeEnabledStorage ?? false }
        set { multiSessionModeEnabledStorage = newValue }
    }

    /// Maximum number of `MultiSession` instances allowed to be in the
    /// `.running` state simultaneously. Multi-session sends share the same
    /// global daily/monthly `CostGovernor` counters, but `CostGovernor`'s
    /// dollar reads update after each provider response — N parallel
    /// sessions can each fire their first model call before the governor
    /// has caught up. This cap is a coarse pre-flight throttle on top of
    /// the dollar governor. Default 4 is generous enough for the typical
    /// 2×2 grid; raise to 6/9 once the user has confidence in their cost
    /// budget. Range enforced upstream is 1...12.
    var multiSessionMaxConcurrent: Int {
        get { multiSessionMaxConcurrentStorage ?? 4 }
        set { multiSessionMaxConcurrentStorage = newValue }
    }

    // MARK: - VM credential sharing

    /// Legacy escape hatch. When true, the user's Anthropic API key is
    /// exported as `ANTHROPIC_API_KEY` in the VM's `~/.bashrc` on boot.
    /// The first-class Claude Code tab/delegate does not need this because
    /// it scopes the key to the Claude subprocess only. Opt-in only due to
    /// the security implications of exposing an API key inside the VM
    /// sandbox.
    var shareAPIKeyWithVM: Bool = false

    // MARK: - Background daemon (multi-day task continuity)

    /// When true, the GUI installs and starts the BiscuitsDaemon background
    /// process so autonomous tasks marked "long-running" continue executing
    /// even after the user closes the app window. The daemon is a separate
    /// process spawned by launchd from
    /// `~/Library/LaunchAgents/com.biscuits.daemon.plist`, listens on a
    /// Unix domain socket under `BiscuitsStorage/v2/daemon.sock`, and
    /// survives sleep/wake cycles. Defaults to **off** because the daemon
    /// adds resident memory and is opt-in for users who actually want
    /// hour/day-scale autonomy. Toggling this on triggers
    /// `DaemonControl.install()`; toggling off triggers
    /// `DaemonControl.uninstall()`. Wired in `AppCoordinator.observeBackgroundDaemonSetting`.
    var runInBackground: Bool = false

    // MARK: - Long-running task notifications

    /// When true, native macOS notifications fire if a chat turn or autonomous
    /// task takes longer than `longRunningNotificationThreshold` seconds. Lets
    /// the user switch away from Biscuits and still get pinged on completion.
    var longRunningNotificationsEnabled: Bool = true
    /// Seconds before the "still working" notification is delivered for a chat
    /// turn. Default 20s — long enough to skip fast turns, short enough to
    /// catch slow ones before the user gives up and switches back manually.
    var longRunningNotificationThreshold: TimeInterval = 20

    // MARK: - Workspace auto-organization (FEATURE 3)

    /// Root directory inside the Linux VM where the organized workspace lives.
    /// Every category folder (Chats/Charts/Code/Documents/Images/Exports) is a
    /// subdirectory of this path.
    var workspaceRoot: String = "/root/Workspace"
    /// Auto-save the active conversation to a Markdown file under
    /// `<workspaceRoot>/Chats/` as the user chats. Throttled to once every 2s.
    var autoSaveChatsEnabled: Bool = true
    /// When true, tools that produce files (viz_*, image_*, files_*) route
    /// through WorkspaceOrganizer so output lands in the right category folder
    /// instead of a flat `/root/` dump.
    var autoOrganizeEnabled: Bool = true

    // MARK: - Workspace folders (git-like branching)

    /// Security-scoped bookmarks for user-selected Mac folders, each encoded as
    /// a JSON `WorkspaceFolderBookmark`. These folders are mounted into the VM
    /// at `/mnt/workspace/<name>/` and the agent works on branch copies.
    var workspaceFolderBookmarks: [Data] = []

    /// When true, the first write to a workspace file automatically starts a
    /// branch session. When false, workspace files are read-only until the
    /// agent explicitly requests branch mode.
    var autoBranchOnWrite: Bool = true

    // MARK: - Training data mining

    /// When true, `TrainingDataMiner` passively scans every finished assistant
    /// turn and writes the high-quality ones (critique score >= 8, no tool
    /// errors, no follow-up frustration markers) to JSONL files under
    /// `~/Library/Application Support/Biscuits/v2/TrainingData/` in OpenAI
    /// fine-tuning format. Default off — opt-in. Nothing leaves the device.
    var collectTrainingData: Bool = false

    // MARK: - Skill auto-testing

    /// When true, newly created or promoted skills are automatically run through
    /// the benchmark harness right after deployment. Power users (5+ skills,
    /// 50+ conversations) get this toggled on automatically by `PowerUserDetector`.
    var autoTestNewSkills: Bool = false

    // MARK: - Self-Learning Loop

    /// Master switch for the Self-Learning Loop. When enabled, the agent autonomously
    /// discovers, validates, and evolves reusable skills from task execution.
    var selfLearningEnabled: Bool = true
    /// Minimum number of tool calls in a single task to trigger the `complexToolSequence`
    /// signal. Range 3-10.
    var selfLearningTriggerThreshold: Int = 5
    /// Maximum total skills in the library. Prevents unbounded growth.
    var selfLearningMaxSkills: Int = 200
    /// When true, degraded skills are automatically repaired via `SkillEvolver.fix()`.
    var selfLearningAutoEvolve: Bool = true
    /// When true, candidate skills must pass the full `SkillValidator` pipeline before
    /// entering the library. Disable for speed at the cost of quality.
    var selfLearningRequireValidation: Bool = true

    // MARK: - Fast Mode (parallel sub-agent team)

    /// Master switch for Fast Mode. When enabled, the lightning-bolt button
    /// in the chat input bar dispatches a fixed roster of subagents (Coder +
    /// Bug Hunter by default) on the user's task in parallel. The roster is
    /// defined in `FastModeRunner.defaultRoster` and is intended to be
    /// extended with additional specialist agents over time.
    /// Default on — the button is the entry point; if disabled, the chat
    /// input still shows the icon but routes to a "Fast Mode is disabled"
    /// inline error so the user can enable it from Settings.
    var fastModeEnabled: Bool = true
    /// Reserved for future use. The active roster is currently fixed in
    /// `FastModeRunner.defaultRoster`; this knob is kept so the team size
    /// can be exposed in Settings later without a schema migration.
    var fastModeDefaultTeamSize: Int = 2

    // MARK: - Agent Network (cross-device collaboration)

    /// Master switch for Agent Network. When enabled, the agent can
    /// communicate with external peers (clients, collaborators) on
    /// behalf of the user via configured platform adapters.
    var agentNetworkEnabled: Bool = false
    /// Configured network peers. Each peer represents a person or agent
    /// the Biscuits agent can communicate with.
    var agentNetworkPeers: [AgentNetworkPeerConfig] = []

    // MARK: - Host control (native macOS bridge)

    /// Bundle IDs that are persistently approved for `HostControlToolProvider`.
    /// The synthetic ID `applescript` covers AppleScript execution. Per-session
    /// approvals live in memory only and are not persisted here.
    var hostControlAllowedBundleIDs: [String] = []

    // MARK: - Egress chokepoint (Phase 3)

    /// Destinations the user has pre-approved for external-write tools. Empty
    /// = policy off (no escalation, no auto-approval). Each entry is one of:
    ///   - `github.com`       exact host (also covers subdomains)
    ///   - `*.github.com`     explicit subdomain wildcard
    ///   - `@company.com`     email domain (recipients)
    ///
    /// Consulted by `DomainAllowlist.shared`, which is kept in sync by the
    /// settings store on save/load.
    var domainAllowlist: [String] = []

    // MARK: - Security policy (Phase 5)

    /// When true, outbound network events are persisted to the egress log.
    /// Turning this off disables observability — the agent still works, but
    /// the Network Activity view shows nothing. Default on.
    var egressLoggingEnabled: Bool = true

    /// Days of egress log history to retain. On app launch the log purges
    /// entries older than this threshold. `0` = keep forever.
    var egressLogRetentionDays: Int = 30

    /// Prompt-injection scanner sensitivity. Raw values map to `ScannerSensitivity`.
    ///   - `off`     scanner disabled (not recommended)
    ///   - `lenient` only HIGH-confidence matches flag content
    ///   - `normal`  default — balanced recall vs false positives
    ///   - `strict`  any match flags content (more false positives)
    var injectionScannerSensitivity: String = "normal"

    /// When true, the app surfaces an in-UI alert the first time the agent
    /// contacts a destination that is not on the domain allowlist. Subsequent
    /// contacts to the same host are silent.
    var anomalyAlertsEnabled: Bool = true

    // MARK: - Workspace model (OS files plan)
    //
    // The workspace is the single folder that houses every agent-touchable file.
    // Stored as an absolute path string, encrypted at rest (added to the
    // `SettingsEncryption` allowlist in `save()` / `load()`), and validated by
    // `WorkspaceProvisioner` on first-run and every subsequent boot.
    //
    // Empty string = no workspace yet = FirstRunSetupView is the ONLY thing the
    // app may render. Every subsystem that needs a workspace takes a non-optional
    // `WorkspaceHandle` parameter so the "unusable until chosen" invariant is
    // enforced by the type system rather than runtime guards scattered around.

    /// Absolute path to the user's workspace root. Empty string = the user
    /// hasn't completed the first-run picker yet. Encrypted at rest.
    var workspaceRootPath: String = ""

    /// When true, the credentials lock re-engages at the end of every
    /// assistant turn. Default true — the safer behaviour; users who want a
    /// single unlock to carry across many turns can flip this off.
    var credentialsAutoRelockAfterTurn: Bool = true

    /// Default unlock duration (in seconds) shown in the unlock prompt's
    /// segmented control. 300s = 5 minutes.
    var credentialsDefaultUnlockDuration: TimeInterval = 300

    /// Version of the workspace on-disk schema the running app expects.
    /// Bumped alongside `WorkspaceProvisioner.currentSchemaVersion` when the
    /// layout changes. `load(from:)` uses this to decide whether to run a
    /// migration pass before surfacing the workspace to the rest of the app.
    var workspaceSchemaVersion: Int = 1

    // MARK: - Cost governor / budget caps

    /// Hard cap on dollar spend within a single conversation. 0 = unlimited.
    /// Cost is computed per assistant turn from the active provider's pricing
    /// table — see `CostGovernor`. Defaults to 0 ("off") so existing users don't
    /// see surprise pauses; the dashboard nudges them to set one.
    var perConversationBudgetUSD: Double = 0
    /// Hard cap on dollar spend within a calendar day (local time). 0 = unlimited.
    var dailyBudgetUSD: Double = 0
    /// Hard cap on dollar spend within a calendar month. 0 = unlimited.
    var monthlyBudgetUSD: Double = 0
    /// What `CostGovernor` does when one of the caps is hit.
    /// `.warn` keeps running and only colours the metrics pill, `.pause` stops
    /// the autonomous loop with a "Resume anyway?" prompt, `.block` fails fast.
    var onBudgetExceeded: BudgetExceededAction = .pause

    /// User-visible Thinking Mode toggle (chat bar's `+` menu). When ON and
    /// the active provider+model supports thinking, the request builder
    /// switches into thinking mode:
    ///   - DeepSeek: wire model name is overridden to `deepseek-reasoner`
    ///     so the thinking-capable endpoint runs. The user's configured
    ///     model name in settings is left untouched — toggling off
    ///     restores it.
    ///   - OpenRouter: no model swap (the user picks the route). The
    ///     OpenAI-format parser captures `reasoning_content` from the
    ///     response and the request builder echoes it back on subsequent
    ///     turns so DeepSeek-via-OpenRouter and other reasoning routes
    ///     don't trip "reasoning_content must be passed back" 400s.
    /// Defaults off so existing behaviour for users on non-thinking
    /// models is unchanged.
    var thinkingModeEnabled: Bool = false

    var isModelConfigured: Bool {
        guard modelProvider != .none else { return false }
        switch authMethod {
        // API key auth: always require a non-empty key regardless of whether the provider
        // technically mandates one — if the user chose API key auth, they must supply one.
        case .apiKey: return !apiKey.trimmedBiscuitsValue.isEmpty
        case .oauth: return modelProvider.supportsOAuth
        case .none: return modelProvider.isLocal
        }
    }

    var usesOAuth: Bool { authMethod == .oauth && modelProvider.supportsOAuth }
    var resolvedBaseURL: String {
        apiBaseURL.nilIfBiscuitsEmpty ?? modelProvider.defaultBaseURL
    }
    var resolvedModelName: String {
        modelName.nilIfBiscuitsEmpty ?? modelProvider.defaultModelName
    }
    var needsApprovalForActions: Bool {
        automationMode == .askFirst || alwaysRequireApproval
    }
    var supportsStreaming: Bool {
        streamingEnabled && modelProvider != .none
    }
    /// Real OpenAI Chat Completions prefers `max_completion_tokens`; most
    /// compatible providers still expect `max_tokens`.
    var openAIChatTokenParameterName: String {
        modelProvider == .openAI ? "max_completion_tokens" : "max_tokens"
    }

    /// Whether the active provider+model exposes a thinking mode the user
    /// can toggle from the chat bar. We surface the toggle whenever the
    /// active config plausibly supports thinking — DeepSeek's stock API,
    /// OpenRouter / custom / OpenAI-compatible endpoints whose model name
    /// looks like a thinking model (`deepseek-r*`, `deepseek-v3*`,
    /// `deepseek-v4*`, `*-reasoner`, `*-thinking`, `r1*`, `o1*`, `o3*`,
    /// `o4*`).
    ///
    /// **Anthropic extended thinking is intentionally excluded for now.**
    /// Anthropic returns `thinking` content blocks with cryptographic
    /// `signature` fields that must be preserved verbatim across tool-call
    /// turns; since this app always runs with tools, enabling Anthropic
    /// thinking without that round-trip would break on the second turn.
    /// Tracked as a follow-up.
    var supportsThinkingMode: Bool {
        switch modelProvider {
        case .deepseek:
            // DeepSeek's stock API exposes `deepseek-reasoner` (R1, always
            // thinks) and `deepseek-chat` plus newer V3.x/V4 variants that
            // accept a `thinking` request flag. Always surface the toggle.
            return true
        case .openRouter, .custom, .openAI, .lmStudio:
            // OpenAI-compatible endpoints — heuristic match the model name.
            // Catches DeepSeek-via-OpenRouter, DeepSeek-via-custom-proxy
            // (siliconflow, volcengine, fireworks, together…), and
            // OpenAI's o-series.
            return Self.modelLooksThinkingCapable(resolvedModelName)
        case .anthropic, .google, .ollama, .none:
            // Anthropic: see doc comment above.
            // Google Gemini's thinking is implicit (no toggle needed).
            // Ollama: thinking models exist but the runner doesn't surface
            //   a generic flag we can reliably set.
            return false
        }
    }

    /// Lower-cased model-name keyword check shared by every OpenAI-format
    /// provider. Centralised so adding a new keyword is one edit.
    private static func modelLooksThinkingCapable(_ rawModel: String) -> Bool {
        let model = rawModel.lowercased()
        // DeepSeek: V3.x / V4 / reasoner all run thinking.
        if model.contains("deepseek-r") { return true }
        if model.contains("deepseek-v3") { return true }
        if model.contains("deepseek-v4") { return true }
        if model.contains("deepseek/v3") { return true }
        if model.contains("deepseek/v4") { return true }
        if model.contains("reasoner") { return true }
        // Common naming conventions across providers.
        if model.contains("thinking") { return true }
        if model.contains(":r1") { return true }
        if model.contains("/r1") { return true }
        if model.hasSuffix("-r1") || model.hasSuffix("/r1") { return true }
        // OpenAI o-series (o1 / o3 / o4 prefixes).
        if model.hasPrefix("o1") || model.hasPrefix("o3") || model.hasPrefix("o4") { return true }
        if model.contains("/o1") || model.contains("/o3") || model.contains("/o4") { return true }
        return false
    }

    /// `thinkingModeEnabled` AND the active provider supports it. Request
    /// builders read this — toggling on while configured to a non-thinking
    /// model shouldn't change request shape.
    var effectiveThinkingMode: Bool { thinkingModeEnabled && supportsThinkingMode }

    /// Wire-format model name sent to the provider. Equals
    /// `resolvedModelName` for everything except the stock DeepSeek API
    /// when the user's configured model is `deepseek-chat` and thinking
    /// is on — in that one case we silently swap to `deepseek-reasoner`
    /// so the endpoint actually thinks. For any other configured DeepSeek
    /// model name (e.g. `deepseek-v4-pro` on a forked proxy), we leave it
    /// alone and rely on the `thinking: {type: "enabled"}` body flag
    /// added by `ModelRequestBuilder` to negotiate thinking instead.
    var wireModelName: String {
        if modelProvider == .deepseek && effectiveThinkingMode {
            let configured = resolvedModelName.lowercased()
            if configured == "deepseek-chat" || configured.isEmpty {
                return "deepseek-reasoner"
            }
        }
        return resolvedModelName
    }

    func normalized() -> BiscuitsSettings {
        var c = self
        c.assistantName = c.assistantName.trimmedBiscuitsValue.isEmpty ? "Biscuits" : c.assistantName.trimmedBiscuitsValue
        c.apiKey = c.apiKey.trimmedBiscuitsValue
        c.modelName = c.modelName.trimmedBiscuitsValue
        c.apiBaseURL = c.apiBaseURL.trimmedBiscuitsValue
        c.maxTokensPerMessage = max(1_024, min(c.maxTokensPerMessage, 128_000))
        c.maxCritiqueIterations = max(0, min(c.maxCritiqueIterations, 5))
        c.critiquePassThreshold = max(0.0, min(c.critiquePassThreshold, 10.0))
        c.maxVerificationReminders = max(0, min(c.maxVerificationReminders, 6))
        // Migration: bump tiny/base whisper models to "small" for usable multilingual accuracy on M1+
        if c.whisperModel == "tiny" || c.whisperModel == "base" || c.whisperModel.trimmedBiscuitsValue.isEmpty {
            c.whisperModel = "small"
        }
        // Restrict whisperLanguage to EN/ZH only — clear unsupported codes.
        if !SpeechToTextService.isSupportedLanguage(c.whisperLanguage) {
            c.whisperLanguage = ""
        }
        // Migration: rename the legacy "images" app to the universal "preview" app
        if let idx = c.enabledAppIDs.firstIndex(of: "images") {
            c.enabledAppIDs[idx] = "preview"
        }
        // Phase 23: ensure the new Workspace app is enabled for upgrading users.
        if !c.enabledAppIDs.contains("workspace") {
            c.enabledAppIDs.append("workspace")
        }
        // Phase: native macOS host control tool provider — opt-in via the
        // per-bundle allowlist anyway, but the provider must be in
        // `enabledAppIDs` for `AssistantToolRouter` to surface its tools.
        if !c.enabledAppIDs.contains("host_control") {
            c.enabledAppIDs.append("host_control")
        }
        // Tier 1 document/PDF tool providers must be enabled by default
        // or the agent can see file tools but not the first-class PDF
        // creation/manipulation tools.
        for appID in ["documents", "pdf"] where !c.enabledAppIDs.contains(appID) {
            c.enabledAppIDs.append(appID)
        }
        // BrowserUse companion app — second browser ported from browser-use.
        // Must be in `enabledAppIDs` for `AssistantToolRouter` to surface
        // its `browseruse_*` tool catalog. Existing users get this on first
        // launch after the port lands.
        if !c.enabledAppIDs.contains("browseruse") {
            c.enabledAppIDs.append("browseruse")
        }
        // Deduplicate enabledAppIDs to prevent accumulation from repeated
        // normalization calls. Preserves the first occurrence order.
        var seen = Set<String>()
        c.enabledAppIDs = c.enabledAppIDs.filter { seen.insert($0).inserted }

        // BUG FIX (HIGH): validate platform keys in allowedUserIDs and
        // allowedOutboundChannels. A typo (e.g. "Telegram" vs "telegram")
        // silently disables the allowlist, failing OPEN and letting all users
        // through. Drop unrecognized keys so the typo is corrected on save.
        let validPlatforms: Set<String> = ["telegram", "slack", "discord", "whatsapp", "wecom"]
        let invalidInbound = c.platformGateway.allowedUserIDs.keys.filter { !validPlatforms.contains($0) }
        let invalidOutbound = c.platformGateway.allowedOutboundChannels.keys.filter { !validPlatforms.contains($0) }
        for key in invalidInbound {
            BiscuitsLog.storage.warning("BiscuitsSettings.normalized: dropping unrecognized allowedUserIDs key '\(key)' — typo?")
            c.platformGateway.allowedUserIDs.removeValue(forKey: key)
        }
        for key in invalidOutbound {
            BiscuitsLog.storage.warning("BiscuitsSettings.normalized: dropping unrecognized allowedOutboundChannels key '\(key)' — typo?")
            c.platformGateway.allowedOutboundChannels.removeValue(forKey: key)
        }
        return c
    }
}

// MARK: - Profile

/// BUG FIX (C2-5, CRITICAL): custom `init(from:)` protects against
/// `keyNotFound` when new fields are added to this nested struct.
struct BiscuitsProfile: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var colorHex: String
    var modelProvider: ModelProvider
    var authMethod: AuthMethod
    var apiKey: String
    var modelName: String
    var apiBaseURL: String
    var automationMode: AutomationMode
    var selfCritiqueMode: SelfCritiqueMode
    var specialInstructions: String
    var createdAt: Date
    var lastUsedAt: Date?

    init(
        id: UUID = UUID(),
        name: String = "Default",
        colorHex: String = "#C89B3C",
        modelProvider: ModelProvider = .none,
        authMethod: AuthMethod = .apiKey,
        apiKey: String = "",
        modelName: String = "",
        apiBaseURL: String = "",
        automationMode: AutomationMode = .askFirst,
        selfCritiqueMode: SelfCritiqueMode = .askToContinue,
        specialInstructions: String = "",
        createdAt: Date = Date(),
        lastUsedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
        self.modelProvider = modelProvider
        self.authMethod = authMethod
        self.apiKey = apiKey
        self.modelName = modelName
        self.apiBaseURL = apiBaseURL
        self.automationMode = automationMode
        self.selfCritiqueMode = selfCritiqueMode
        self.specialInstructions = specialInstructions
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Default"
        colorHex = try c.decodeIfPresent(String.self, forKey: .colorHex) ?? "#C89B3C"
        modelProvider = try c.decodeIfPresent(ModelProvider.self, forKey: .modelProvider) ?? .none
        authMethod = try c.decodeIfPresent(AuthMethod.self, forKey: .authMethod) ?? .apiKey
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        modelName = try c.decodeIfPresent(String.self, forKey: .modelName) ?? ""
        apiBaseURL = try c.decodeIfPresent(String.self, forKey: .apiBaseURL) ?? ""
        automationMode = try c.decodeIfPresent(AutomationMode.self, forKey: .automationMode) ?? .askFirst
        selfCritiqueMode = try c.decodeIfPresent(SelfCritiqueMode.self, forKey: .selfCritiqueMode) ?? .askToContinue
        specialInstructions = try c.decodeIfPresent(String.self, forKey: .specialInstructions) ?? ""
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
    }

    func asSettings() -> BiscuitsSettings {
        var s = BiscuitsSettings()
        s.modelProvider = modelProvider
        s.authMethod = authMethod
        s.apiKey = apiKey
        s.modelName = modelName
        s.apiBaseURL = apiBaseURL
        s.automationMode = automationMode
        s.selfCritiqueMode = selfCritiqueMode
        s.specialInstructions = specialInstructions
        s.hasCompletedSetup = true
        return s
    }
}

// MARK: - Settings Store

@MainActor
final class BiscuitsSettingsStore: ObservableObject {
    @Published var settings: BiscuitsSettings
    @Published var profiles: [BiscuitsProfile] = []
    /// BUG FIX (C2-7, CRITICAL): `activeProfileID` is now persisted via
    /// `settings.activeProfileID` so it survives app restarts. This computed
    /// property delegates to the settings struct to maintain the existing
    /// `@Published` observation semantics (any mutation of `settings`
    /// triggers a SwiftUI redraw).
    var activeProfileID: UUID? {
        get { settings.activeProfileID }
        set { settings.activeProfileID = newValue }
    }
    /// Set to a non-empty string when the most recent save() failed. Surfaced via SettingsView.
    @Published var lastSaveError: String?

    private let fileURL: URL
    private let profilesURL: URL

    init(baseDirectory: URL = BiscuitsStorage.directory(named: "v2")) {
        self.fileURL = baseDirectory.appendingPathComponent("settings.json")
        self.profilesURL = baseDirectory.appendingPathComponent("profiles.json")
        self.settings = BiscuitsSettings()
        load()
    }

    var activeProfile: BiscuitsProfile? {
        guard let id = activeProfileID else { return nil }
        return profiles.first { $0.id == id }
    }

    func save() {
        settings = settings.normalized()

        // Prepare disk-safe copies with secrets removed/encrypted.
        let liveKey = settings.apiKey.trimmedBiscuitsValue
        var settingsForDisk = settings
        settingsForDisk.apiKey = ""  // never write the API key to disk

        // SECURITY: Encrypt sensitive fields at rest. The in-memory `settings`
        // struct keeps plaintext for runtime use; only the on-disk copy is
        // encrypted. Decryption happens in `load()` using the AES-256 key
        // stored in the Keychain.
        settingsForDisk.specialInstructions = SettingsEncryption.encrypt(settings.specialInstructions)
        settingsForDisk.apiBaseURL = SettingsEncryption.encrypt(settings.apiBaseURL)
        settingsForDisk.googleClientID = SettingsEncryption.encrypt(settings.googleClientID)
        settingsForDisk.openAIClientID = SettingsEncryption.encrypt(settings.openAIClientID)
        // Workspace root path: encrypt so the on-disk settings file doesn't
        // leak where the user keeps their agent data. The path string itself
        // isn't a secret per se, but knowing which folder to target makes
        // any local-malware data-stealing attack cheaper.
        settingsForDisk.workspaceRootPath = SettingsEncryption.encrypt(settings.workspaceRootPath)
        settingsForDisk.emailConfig = settings.emailConfig.encrypted()

        // Tier 2 §2.4: SSH host aliases. Encrypt each config's sensitive
        // fields (host / user / identityFile). Port is non-sensitive, the
        // alias key is not secret (it's a user-facing label).
        settingsForDisk.sshHosts = settings.sshHosts.mapValues { $0.encrypted() }

        // Prepare profile copies with secrets removed/encrypted.
        var profilesForDisk = profiles
        var profileKeys: [(index: Int, key: String, identifier: String)] = []
        for i in profilesForDisk.indices {
            let profileKey = profilesForDisk[i].apiKey.trimmedBiscuitsValue
            if !profileKey.isEmpty {
                profileKeys.append((i, profileKey, "profile_\(profilesForDisk[i].id.uuidString)"))
            }
            profilesForDisk[i].apiKey = ""
            // Encrypt sensitive profile fields
            profilesForDisk[i].specialInstructions = SettingsEncryption.encrypt(profilesForDisk[i].specialInstructions)
            profilesForDisk[i].apiBaseURL = SettingsEncryption.encrypt(profilesForDisk[i].apiBaseURL)
        }

        // Write files FIRST, then persist to Keychain. This ordering ensures
        // that if the file write fails (disk full, permissions), the Keychain
        // still reflects the PREVIOUS state and the app won't end up with a
        // key mismatch on next launch.
        var failures: [String] = []
        // TOCTOU guard (matches fixes #91/#103/#104/#110/#111/#112/#113): narrow
        // birth mode of settings/profiles to 0600. Sensitive fields are
        // AES-256-GCM encrypted in-memory before write, but the files still hold
        // the OAuth client ID, API base URL, email config host/username fields,
        // and profile credential ciphertext — should never be world-readable.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        do {
            try BiscuitsStorage.makeEncoder().encode(settingsForDisk).write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            BiscuitsLog.storage.error("Failed to save settings.json: \(error.localizedDescription)")
            failures.append("settings (\(error.localizedDescription))")
        }
        do {
            try BiscuitsStorage.makeEncoder().encode(profilesForDisk).write(to: profilesURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profilesURL.path)
        } catch {
            BiscuitsLog.storage.error("Failed to save profiles.json: \(error.localizedDescription)")
            failures.append("profiles (\(error.localizedDescription))")
        }

        // Only persist keys to Keychain if the file writes succeeded,
        // to keep Keychain and disk in sync.
        if failures.isEmpty {
            // BUG FIX (HIGH): skip Keychain write when provider is .none to
            // avoid writing an orphan api_key_none entry to the vault.
            if settings.modelProvider != .none && !liveKey.isEmpty {
                CredentialStore.shared.saveAPIKey(liveKey, for: settings.modelProvider.rawValue)
            }
            for entry in profileKeys {
                CredentialStore.shared.saveAPIKey(entry.key, for: entry.identifier)
            }
            lastSaveError = nil
        } else {
            lastSaveError = "Could not save \(failures.joined(separator: " and "))"
        }

        // Sync the egress chokepoint singleton with the persisted allowlist so
        // the destination policy stays consistent with the settings file.
        DomainAllowlist.shared.setPatterns(settings.domainAllowlist)
        SecurityPolicy.shared.update(
            egressLoggingEnabled: settings.egressLoggingEnabled,
            egressLogRetentionDays: settings.egressLogRetentionDays,
            injectionScannerSensitivity: settings.injectionScannerSensitivity,
            anomalyAlertsEnabled: settings.anomalyAlertsEnabled
        )
    }

    func activateProfile(_ profile: BiscuitsProfile) {
        activeProfileID = profile.id
        // Merge only profile-specific fields onto the existing settings
        // instead of replacing the entire settings object. This preserves
        // emailConfig, enabledAppIDs, workspaceFolderBookmarks, budget caps,
        // localServerEnabled, platformGateway, and all other non-profile fields.
        settings.modelProvider = profile.modelProvider
        settings.authMethod = profile.authMethod
        settings.apiKey = profile.apiKey
        settings.modelName = profile.modelName
        settings.apiBaseURL = profile.apiBaseURL
        settings.automationMode = profile.automationMode
        settings.selfCritiqueMode = profile.selfCritiqueMode
        settings.specialInstructions = profile.specialInstructions
        settings.hasCompletedSetup = true
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx].lastUsedAt = Date()
        }
        save()
    }

    func completeSetup(provider: ModelProvider, apiKey: String, modelName: String) {
        settings.modelProvider = provider
        settings.apiKey = apiKey  // runtime cache; save() below persists to Keychain
        settings.modelName = modelName.isEmpty ? provider.defaultModelName : modelName
        settings.apiBaseURL = provider.defaultBaseURL
        settings.hasCompletedSetup = true
        settings.setupCompletedAt = Date()
        // Eagerly persist to Keychain so the key is secure even if save() partially fails.
        // BUG FIX (HIGH): guard against provider == .none to avoid writing an
        // orphan api_key_none entry to the credential vault.
        if provider != .none && !apiKey.trimmedBiscuitsValue.isEmpty {
            CredentialStore.shared.saveAPIKey(apiKey.trimmedBiscuitsValue, for: provider.rawValue)
        }
        save()
    }

    private func load() {
        // the project guardrails anti-pattern #10: never `try?` JSONDecoder().decode for paths
        // that gate the app's UI. A silent decode failure here forces the user
        // back into the first-run wizard with no indication why their workspace
        // "disappeared." Log the failure with the file path so a maintainer can
        // diagnose, and preserve the broken file so the user (or support) can
        // recover the underlying JSON.
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                let d = try Data(contentsOf: fileURL)
                let s = try BiscuitsStorage.makeDecoder().decode(BiscuitsSettings.self, from: d)
                // BUG FIX (HIGH): decrypt FIRST, then normalize. The old order
                // ran normalized() on still-encrypted ENC:-prefixed ciphertext.
                // If normalized() ever trims or canonicalizes apiBaseURL,
                // specialInstructions, etc., it would mangle the ciphertext
                // and permanently corrupt the field on decrypt.
                var loaded = s
                loaded.specialInstructions = SettingsEncryption.decrypt(loaded.specialInstructions)
                loaded.apiBaseURL = SettingsEncryption.decrypt(loaded.apiBaseURL)
                loaded.googleClientID = SettingsEncryption.decrypt(loaded.googleClientID)
                loaded.openAIClientID = SettingsEncryption.decrypt(loaded.openAIClientID)
                loaded.workspaceRootPath = SettingsEncryption.decrypt(loaded.workspaceRootPath)
                loaded.emailConfig = loaded.emailConfig.decrypted()
                loaded.sshHosts = loaded.sshHosts.mapValues { $0.decrypted() }
                // BUG FIX (HIGH): detect decrypt failures. If a field is still
                // ENC:-prefixed after decrypt, the master key is missing or
                // corrupt. Clear the field so downstream consumers (OAuth
                // manager, email tool, system-prompt builder) don't use raw
                // ciphertext as a live config value.
                if SettingsEncryption.isEncrypted(loaded.googleClientID) {
                    loaded.googleClientID = ""
                }
                if SettingsEncryption.isEncrypted(loaded.openAIClientID) {
                    loaded.openAIClientID = ""
                }
                if SettingsEncryption.isEncrypted(loaded.apiBaseURL) {
                    loaded.apiBaseURL = ""
                }
                loaded = loaded.normalized()
                settings = loaded
            } catch {
                BiscuitsLog.storage.error("BiscuitsSettings.load: failed to decode \(self.fileURL.path, privacy: .public): \(String(describing: error), privacy: .public)")
                // Preserve the broken file so the user can recover it. Renaming
                // to a `.corrupt-<timestamp>` sibling keeps the original bytes
                // around for support to inspect; the live `settings.json` slot
                // is left untouched (so a transient I/O error doesn't destroy
                // the file). Only rename when the decode definitely failed,
                // not when Data(contentsOf:) failed.
                if (error as? DecodingError) != nil {
                    let stamp = ISO8601DateFormatter().string(from: Date())
                        .replacingOccurrences(of: ":", with: "-")
                    let salvage = self.fileURL.deletingLastPathComponent()
                        .appendingPathComponent("\(self.fileURL.lastPathComponent).corrupt-\(stamp)")
                    try? FileManager.default.copyItem(at: self.fileURL, to: salvage)
                    BiscuitsLog.storage.error("BiscuitsSettings.load: copied corrupt settings to \(salvage.path, privacy: .public) for recovery")
                }
            }
        }
        // Propagate the saved allowlist (possibly empty) to the egress chokepoint.
        DomainAllowlist.shared.setPatterns(settings.domainAllowlist)
        SecurityPolicy.shared.update(
            egressLoggingEnabled: settings.egressLoggingEnabled,
            egressLogRetentionDays: settings.egressLogRetentionDays,
            injectionScannerSensitivity: settings.injectionScannerSensitivity,
            anomalyAlertsEnabled: settings.anomalyAlertsEnabled
        )
        // HIGH fix (H8, 2026-05-18 core-services audit): mirror the
        // settings-file decode-error handling for profiles.json. A silent
        // `try?` here on a corrupt file produces an empty `profiles` array;
        // the next `save()` then writes the empty version back to disk,
        // permanently destroying every saved provider profile. the project guardrails
        // anti-pattern #10 — preserve the broken file as
        // `profiles.json.corrupt-<timestamp>` so the user can recover.
        if FileManager.default.fileExists(atPath: profilesURL.path) {
            do {
                let d = try Data(contentsOf: profilesURL)
                var p = try BiscuitsStorage.makeDecoder().decode([BiscuitsProfile].self, from: d)
                // Decrypt sensitive profile fields
                for i in p.indices {
                    p[i].specialInstructions = SettingsEncryption.decrypt(p[i].specialInstructions)
                    p[i].apiBaseURL = SettingsEncryption.decrypt(p[i].apiBaseURL)
                }
                profiles = p
            } catch {
                BiscuitsLog.storage.error(
                    "BiscuitsSettings.load: failed to decode profiles file \(self.profilesURL.path, privacy: .public): \(String(describing: error), privacy: .public)"
                )
                if (error as? DecodingError) != nil {
                    let stamp = ISO8601DateFormatter().string(from: Date())
                        .replacingOccurrences(of: ":", with: "-")
                    let salvage = self.profilesURL.deletingLastPathComponent()
                        .appendingPathComponent("\(self.profilesURL.lastPathComponent).corrupt-\(stamp)")
                    try? FileManager.default.copyItem(at: self.profilesURL, to: salvage)
                    BiscuitsLog.storage.error(
                        "BiscuitsSettings.load: copied corrupt profiles file to \(salvage.path, privacy: .public) for recovery"
                    )
                }
                // Leave `profiles` at its default (empty) so the wizard can
                // help the user re-add their provider configs. The corrupt
                // file is preserved alongside for support to inspect.
            }
        }

        // SECURITY MIGRATION: if settings.json still holds an API key from a pre-
        // migration installation, move it to the Keychain and clear the JSON field.
        // The next save() will write the empty-key version to disk.
        if !settings.apiKey.trimmedBiscuitsValue.isEmpty && settings.modelProvider != .none {
            CredentialStore.shared.saveAPIKey(settings.apiKey.trimmedBiscuitsValue, for: settings.modelProvider.rawValue)
            // Don't clear yet — `settings.apiKey` serves as the runtime cache until save() runs.
        }

        // Hydrate API key from Keychain if settings has an empty key but a provider is configured
        if settings.apiKey.trimmedBiscuitsValue.isEmpty && settings.modelProvider != .none && settings.authMethod == .apiKey {
            if let keychainKey = CredentialStore.shared.loadAPIKey(for: settings.modelProvider.rawValue),
               !keychainKey.trimmedBiscuitsValue.isEmpty {
                settings.apiKey = keychainKey
            }
        }

        // Hydrate profile API keys from Keychain (same migration pattern).
        for i in profiles.indices {
            let provider = profiles[i].modelProvider
            // If the JSON still holds a plaintext key, migrate it.
            if !profiles[i].apiKey.trimmedBiscuitsValue.isEmpty {
                CredentialStore.shared.saveAPIKey(profiles[i].apiKey.trimmedBiscuitsValue, for: "profile_\(profiles[i].id.uuidString)")
            }
            // Always hydrate from Keychain for the runtime cache.
            if profiles[i].apiKey.trimmedBiscuitsValue.isEmpty && provider != .none && profiles[i].authMethod == .apiKey {
                if let keychainKey = CredentialStore.shared.loadAPIKey(for: "profile_\(profiles[i].id.uuidString)"),
                   !keychainKey.trimmedBiscuitsValue.isEmpty {
                    profiles[i].apiKey = keychainKey
                }
            }
        }
    }

    // MARK: - Restore-previous-workspace flow
    //
    // Used by `FirstRunSetupView` after the user picks an existing Biscuits
    // workspace folder and opts to restore the previous setup. We expect
    // the canonical `<workspace>/.biscuits/v2/settings.json` to exist (from
    // a prior install on this or another machine). This method reads it,
    // decrypts the at-rest fields, and merges identity-defining fields
    // into the live `settings` value — but only when the live field is
    // empty. We never overwrite a non-empty live value silently because
    // the user might be intentionally setting fresh credentials on this
    // machine (e.g. they just typed a new API key into the wizard).
    //
    // The Keychain / credentials vault hydration is left to a follow-up
    // `save()` cycle: once the workspace is adopted via
    // `AppCoordinator.adoptWorkspace`, `AgentOSPaths.isConfigured` flips
    // to true and `CredentialStore` resolves to the workspace vault. That
    // means the API key for `modelProvider` is already on disk and gets
    // pulled in by the standard `loadAPIKey` flow on the next launch (or
    // we explicitly hydrate it here when found).

    /// Read a previously-persisted settings.json from the workspace's
    /// `.biscuits/v2/` directory, decrypt it, and merge identity-defining
    /// fields into the live settings. Returns `true` if any field was
    /// successfully restored, `false` if the file was missing or could
    /// not be decoded — both are non-fatal (caller falls back to the
    /// regular API-setup path).
    ///
    /// MUST be called AFTER `AppCoordinator.adoptWorkspace(_:)` has
    /// flipped `AgentOSPaths.setRoot` to the workspace, so the master
    /// key resolver returns the workspace's `.biscuits/master.key` and
    /// the at-rest decryption succeeds.
    @discardableResult
    func restoreFromWorkspaceBackup(workspace: WorkspaceHandle) -> Bool {
        let backupURL = workspace.metadataURL
            .appendingPathComponent("v2", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)

        let fm = FileManager.default
        guard fm.fileExists(atPath: backupURL.path) else { return false }

        // BUG FIX (HIGH): replace try? with explicit error handling so corrupt
        // backups get a .corrupt-<timestamp> copy (matching load()'s salvage
        // path) and the user has a chance to recover. The old try? silently
        // swallowed decode errors and returned false with no diagnostic.
        let data: Data
        let decoded: BiscuitsSettings
        do {
            data = try Data(contentsOf: backupURL)
            decoded = try BiscuitsStorage.makeDecoder().decode(BiscuitsSettings.self, from: data)
        } catch {
            BiscuitsLog.storage.error("BiscuitsSettingsStore.restoreFromWorkspaceBackup: backup at \(backupURL.path, privacy: .public) could not be decoded: \(String(describing: error), privacy: .public)")
            if (error as? DecodingError) != nil {
                let stamp = ISO8601DateFormatter().string(from: Date())
                    .replacingOccurrences(of: ":", with: "-")
                let salvage = backupURL.deletingLastPathComponent()
                    .appendingPathComponent("\(backupURL.lastPathComponent).corrupt-\(stamp)")
                try? fm.copyItem(at: backupURL, to: salvage)
                BiscuitsLog.storage.error("BiscuitsSettingsStore.restoreFromWorkspaceBackup: copied corrupt backup to \(salvage.path, privacy: .public)")
            }
            lastSaveError = "Workspace backup could not be read: \(error.localizedDescription)"
            return false
        }

        // BUG FIX (HIGH): decrypt BEFORE normalizing, matching the load() fix.
        // normalized() touches apiBaseURL and other encrypted fields — running
        // it on still-encrypted ciphertext would silently mangle the values.
        var restored = decoded
        // (`SettingsEncryption.masterKey()`) reads from
        // `<workspace>/.biscuits/master.key`, which means this only works
        // AFTER `adoptWorkspace` has called `AgentOSPaths.setRoot`. If the
        // master key file is absent (e.g. the user transferred the
        // workspace from another machine without the key), the `decrypt`
        // calls return the original ciphertext as-is — best-effort.
        restored.specialInstructions = SettingsEncryption.decrypt(restored.specialInstructions)
        restored.apiBaseURL = SettingsEncryption.decrypt(restored.apiBaseURL)
        restored.googleClientID = SettingsEncryption.decrypt(restored.googleClientID)
        restored.openAIClientID = SettingsEncryption.decrypt(restored.openAIClientID)
        restored.workspaceRootPath = SettingsEncryption.decrypt(restored.workspaceRootPath)
        restored.emailConfig = restored.emailConfig.decrypted()
        restored.sshHosts = restored.sshHosts.mapValues { $0.decrypted() }

        restored = restored.normalized()

        // BUG FIX (C2-6, CRITICAL): detect decrypt failure per field. When the
        // workspace master key is absent (cross-machine restore), `decrypt`
        // returns the original "ENC:..." ciphertext as-is. Merging those
        // ciphertext strings into the live settings produces garbage UI text
        // and, on the next `save()`, re-encrypts the already-encrypted value
        // (double-wrap). Skip any field that is still "ENC:"-prefixed after
        // decryption — it means decrypt failed for that field.
        let decryptFailed = SettingsEncryption.isEncrypted(restored.specialInstructions)
            || SettingsEncryption.isEncrypted(restored.apiBaseURL)
            || SettingsEncryption.isEncrypted(restored.googleClientID)
            || SettingsEncryption.isEncrypted(restored.openAIClientID)
            || SettingsEncryption.isEncrypted(restored.workspaceRootPath)
        if decryptFailed {
            BiscuitsLog.storage.warning(
                "BiscuitsSettingsStore.restoreFromWorkspaceBackup: one or more encrypted fields could not be decrypted (master key likely missing). Skipping encrypted fields — the user will need to re-enter API setup."
            )
            lastSaveError = "Workspace was created on a different device; encrypted fields could not be read. Please re-enter your API credentials."
            // Clear the still-encrypted fields so they don't pollute the live
            // settings or get double-wrapped on the next save().
            restored.specialInstructions = SettingsEncryption.isEncrypted(restored.specialInstructions) ? "" : restored.specialInstructions
            restored.apiBaseURL = SettingsEncryption.isEncrypted(restored.apiBaseURL) ? "" : restored.apiBaseURL
            restored.googleClientID = SettingsEncryption.isEncrypted(restored.googleClientID) ? "" : restored.googleClientID
            restored.openAIClientID = SettingsEncryption.isEncrypted(restored.openAIClientID) ? "" : restored.openAIClientID
            restored.workspaceRootPath = SettingsEncryption.isEncrypted(restored.workspaceRootPath) ? "" : restored.workspaceRootPath
        }

        // Merge identity-defining fields when the live setting is empty
        // / default. Anything the user has already typed on this fresh
        // run wins — never silently overwrite live state. Each branch
        // tracks whether it actually changed something so the return
        // value reflects "did we restore anything useful".
        var anyChanged = false

        if settings.modelProvider == .none, restored.modelProvider != .none {
            settings.modelProvider = restored.modelProvider
            anyChanged = true
        }
        if settings.modelName.trimmedBiscuitsValue.isEmpty,
           !restored.modelName.trimmedBiscuitsValue.isEmpty {
            settings.modelName = restored.modelName
            anyChanged = true
        }
        if settings.apiBaseURL.trimmedBiscuitsValue.isEmpty,
           !restored.apiBaseURL.trimmedBiscuitsValue.isEmpty {
            settings.apiBaseURL = restored.apiBaseURL
            anyChanged = true
        }
        if settings.specialInstructions.trimmedBiscuitsValue.isEmpty,
           !restored.specialInstructions.trimmedBiscuitsValue.isEmpty {
            settings.specialInstructions = restored.specialInstructions
            anyChanged = true
        }
        if settings.assistantName == "Biscuits", restored.assistantName != "Biscuits",
           !restored.assistantName.trimmedBiscuitsValue.isEmpty {
            settings.assistantName = restored.assistantName
            anyChanged = true
        }
        if settings.googleClientID.trimmedBiscuitsValue.isEmpty,
           !restored.googleClientID.trimmedBiscuitsValue.isEmpty {
            settings.googleClientID = restored.googleClientID
            anyChanged = true
        }
        if settings.openAIClientID.trimmedBiscuitsValue.isEmpty,
           !restored.openAIClientID.trimmedBiscuitsValue.isEmpty {
            settings.openAIClientID = restored.openAIClientID
            anyChanged = true
        }
        // automationMode / selfCritiqueMode default to enums, not "empty"
        // string sentinels. Restore only when the live value is at the
        // initial default AND the restored value differs.
        if settings.automationMode == .automate, restored.automationMode != .automate {
            settings.automationMode = restored.automationMode
            anyChanged = true
        }

        // hasCompletedSetup: if the restore brought back a configured
        // provider, mark setup as complete so the wizard doesn't drop the
        // user back into the API-setup step.
        if restored.hasCompletedSetup, settings.modelProvider != .none {
            settings.hasCompletedSetup = true
            settings.setupCompletedAt = restored.setupCompletedAt ?? settings.setupCompletedAt ?? Date()
            anyChanged = true
        }

        // Pull the API key from the workspace's CredentialStore vault if
        // the live key is empty. The vault is now resolved against
        // `<workspace>/Credentials/` (post-adoptWorkspace), so any prior
        // API key written from the previous machine/install is already
        // on disk and decryptable with the workspace's master key.
        if settings.apiKey.trimmedBiscuitsValue.isEmpty, settings.modelProvider != .none {
            if let stored = CredentialStore.shared.loadAPIKey(for: settings.modelProvider.rawValue),
               !stored.trimmedBiscuitsValue.isEmpty {
                settings.apiKey = stored
                anyChanged = true
            }
        }

        if anyChanged {
            BiscuitsLog.storage.info("BiscuitsSettingsStore.restoreFromWorkspaceBackup: restored prior workspace settings (provider=\(self.settings.modelProvider.rawValue, privacy: .public))")
            // Persist the merged state so the regular settings.json on
            // this machine reflects the restored values immediately.
            // `save()` re-encrypts and writes to whatever path the store
            // was constructed against — that's now the workspace path
            // because `AgentOSPaths.isConfigured` is true.
            //
            // NOTE: a freshly-constructed store may have its `fileURL`
            // captured against the legacy Application Support path. The
            // next launch picks up the workspace path correctly because
            // `BiscuitsSettingsStore.init` runs after `AppCoordinator`
            // sees `AgentOSPaths.isConfigured == true`. For this run, the
            // legacy file gets a copy of the restored state, which is
            // harmless.
            save()
        }
        return anyChanged
    }
}
