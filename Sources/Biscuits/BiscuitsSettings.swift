import Foundation

// MARK: - Agent Network Peer Configuration

/// Configures a single network peer that the Biscuits agent can communicate
/// with on behalf of the user. This is SEPARATE from the platform gateway
/// (gateway = user talks to THEIR OWN agent remotely; network = agent talks
/// to OTHER PEOPLE on behalf of the user).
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
}

// MARK: - Platform Gateway Settings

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
        case .anthropic: return "claude-sonnet-4-20250514"
        case .openAI: return "gpt-4o"
        case .google: return "gemini-2.0-flash"
        case .ollama: return "llama3.1"
        case .openRouter: return "anthropic/claude-sonnet-4-20250514"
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
    var selfCritiqueMode: SelfCritiqueMode = .askToContinue
    var maxCritiqueIterations: Int = 2
    var critiquePassThreshold: Double = 7.0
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
    var enabledAppIDs: [String] = ["files", "browser", "notes", "code", "terminal", "linux", "preview", "email", "database", "workspace", "packages", "mcp_connections", "host_control"]
    var fallbackModelName: String = ""
    var maxTokensPerMessage: Int = 16_384
    var alwaysRequireApproval: Bool = false
    var clipboardSyncEnabled: Bool = true
    var streamingEnabled: Bool = true
    var emailConfig: EmailAccountConfig = EmailAccountConfig()
    var calendarEnabled: Bool = false
    var hasCompletedSetup: Bool = false
    var setupCompletedAt: Date? = nil
    var localServerEnabled: Bool = false
    var localServerPort: UInt16 = 0  // 0 = auto-assign
    var platformGateway: PlatformGatewaySettings = PlatformGatewaySettings()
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

    // MARK: - VM credential sharing

    /// When true, the user's Anthropic API key is exported as
    /// `ANTHROPIC_API_KEY` in the VM's `~/.bashrc` on boot. This lets
    /// Claude Code and other AI tools inside the VM authenticate without
    /// the user manually entering the key. Opt-in only due to the security
    /// implications of exposing an API key inside the VM sandbox.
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

    /// Master switch for Fast Mode. When enabled, the `fast_mode` tool is
    /// available and the agent can decompose complex tasks into parallel
    /// subtasks executed by a coordinated team of sub-agents sharing the
    /// VM workspace. Default off — opt-in because each sub-agent consumes
    /// tokens and costs money.
    var fastModeEnabled: Bool = false
    /// Default number of sub-agents in a fast-mode team. Range 1-5.
    /// Higher values increase parallelism but also cost. The agent can
    /// override this on a per-call basis via the `team_size` parameter.
    var fastModeDefaultTeamSize: Int = 3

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
        // Deduplicate enabledAppIDs to prevent accumulation from repeated
        // normalization calls. Preserves the first occurrence order.
        var seen = Set<String>()
        c.enabledAppIDs = c.enabledAppIDs.filter { seen.insert($0).inserted }
        return c
    }
}

// MARK: - Profile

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
    @Published var activeProfileID: UUID?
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
        settingsForDisk.emailConfig = settings.emailConfig.encrypted()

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
        do {
            try BiscuitsStorage.makeEncoder().encode(settingsForDisk).write(to: fileURL, options: .atomic)
        } catch {
            BiscuitsLog.storage.error("Failed to save settings.json: \(error.localizedDescription)")
            failures.append("settings (\(error.localizedDescription))")
        }
        do {
            try BiscuitsStorage.makeEncoder().encode(profilesForDisk).write(to: profilesURL, options: .atomic)
        } catch {
            BiscuitsLog.storage.error("Failed to save profiles.json: \(error.localizedDescription)")
            failures.append("profiles (\(error.localizedDescription))")
        }

        // Only persist keys to Keychain if the file writes succeeded,
        // to keep Keychain and disk in sync.
        if failures.isEmpty {
            if !liveKey.isEmpty {
                KeychainHelper.shared.saveAPIKey(liveKey, for: settings.modelProvider.rawValue)
            }
            for entry in profileKeys {
                KeychainHelper.shared.saveAPIKey(entry.key, for: entry.identifier)
            }
            lastSaveError = nil
        } else {
            lastSaveError = "Could not save \(failures.joined(separator: " and "))"
        }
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
        if !apiKey.trimmedBiscuitsValue.isEmpty {
            KeychainHelper.shared.saveAPIKey(apiKey.trimmedBiscuitsValue, for: provider.rawValue)
        }
        save()
    }

    private func load() {
        if let d = try? Data(contentsOf: fileURL),
           let s = try? BiscuitsStorage.makeDecoder().decode(BiscuitsSettings.self, from: d) {
            var loaded = s.normalized()
            // SECURITY: Decrypt fields that were encrypted at rest.
            loaded.specialInstructions = SettingsEncryption.decrypt(loaded.specialInstructions)
            loaded.apiBaseURL = SettingsEncryption.decrypt(loaded.apiBaseURL)
            loaded.googleClientID = SettingsEncryption.decrypt(loaded.googleClientID)
            loaded.openAIClientID = SettingsEncryption.decrypt(loaded.openAIClientID)
            loaded.emailConfig = loaded.emailConfig.decrypted()
            settings = loaded
        }
        if let d = try? Data(contentsOf: profilesURL),
           var p = try? BiscuitsStorage.makeDecoder().decode([BiscuitsProfile].self, from: d) {
            // Decrypt sensitive profile fields
            for i in p.indices {
                p[i].specialInstructions = SettingsEncryption.decrypt(p[i].specialInstructions)
                p[i].apiBaseURL = SettingsEncryption.decrypt(p[i].apiBaseURL)
            }
            profiles = p
        }

        // SECURITY MIGRATION: if settings.json still holds an API key from a pre-
        // migration installation, move it to the Keychain and clear the JSON field.
        // The next save() will write the empty-key version to disk.
        if !settings.apiKey.trimmedBiscuitsValue.isEmpty && settings.modelProvider != .none {
            KeychainHelper.shared.saveAPIKey(settings.apiKey.trimmedBiscuitsValue, for: settings.modelProvider.rawValue)
            // Don't clear yet — `settings.apiKey` serves as the runtime cache until save() runs.
        }

        // Hydrate API key from Keychain if settings has an empty key but a provider is configured
        if settings.apiKey.trimmedBiscuitsValue.isEmpty && settings.modelProvider != .none && settings.authMethod == .apiKey {
            if let keychainKey = KeychainHelper.shared.loadAPIKey(for: settings.modelProvider.rawValue),
               !keychainKey.trimmedBiscuitsValue.isEmpty {
                settings.apiKey = keychainKey
            }
        }

        // Hydrate profile API keys from Keychain (same migration pattern).
        for i in profiles.indices {
            let provider = profiles[i].modelProvider
            // If the JSON still holds a plaintext key, migrate it.
            if !profiles[i].apiKey.trimmedBiscuitsValue.isEmpty {
                KeychainHelper.shared.saveAPIKey(profiles[i].apiKey.trimmedBiscuitsValue, for: "profile_\(profiles[i].id.uuidString)")
            }
            // Always hydrate from Keychain for the runtime cache.
            if profiles[i].apiKey.trimmedBiscuitsValue.isEmpty && provider != .none && profiles[i].authMethod == .apiKey {
                if let keychainKey = KeychainHelper.shared.loadAPIKey(for: "profile_\(profiles[i].id.uuidString)"),
                   !keychainKey.trimmedBiscuitsValue.isEmpty {
                    profiles[i].apiKey = keychainKey
                }
            }
        }
    }
}
