import Foundation
import Combine

/// Single source of truth for the entire VM. Both the GUI and the MCP agent layer
/// read and write to this. Changes publish to SwiftUI views automatically.
@MainActor
final class VMState: ObservableObject {
    @Published var session: VMSession
    @Published var installedApps: [VMAppDescriptor]
    @Published var fileTree: VMFileNode?

    /// The Linux bridge — single source of truth for all file/shell operations.
    var linuxBridge: LinuxBridge?

    // MARK: - Fullscreen Terminal (Phase 2)

    /// When true, the entire ContentView shows the fullscreen terminal overlay
    /// instead of the normal DesktopView. Toggled via dock double-click,
    /// window chrome button, or keyboard shortcut.
    @Published var isTerminalFullscreen: Bool = false

    /// Window states saved before entering fullscreen terminal so they can be
    /// restored on exit.
    private var preFullscreenWindowStates: [(id: UUID, state: VMWindowState)]?

    /// Toggle fullscreen terminal mode. On entry, stores the current window
    /// states and minimizes all windows. On exit, restores the previous state.
    func toggleTerminalFullscreen() {
        if isTerminalFullscreen {
            exitTerminalFullscreen()
        } else {
            enterTerminalFullscreen()
        }
    }

    private func enterTerminalFullscreen() {
        preFullscreenWindowStates = session.openWindows.map { ($0.id, $0.state) }
        isTerminalFullscreen = true
        logActivity(.appOpened, appID: "terminal", title: "Terminal entered fullscreen")
    }

    private func exitTerminalFullscreen() {
        isTerminalFullscreen = false
        // Restore previous window states
        if let saved = preFullscreenWindowStates {
            for entry in saved {
                if let idx = session.openWindows.firstIndex(where: { $0.id == entry.id }) {
                    session.openWindows[idx].state = entry.state
                }
            }
        }
        preFullscreenWindowStates = nil
        logActivity(.appClosed, appID: "terminal", title: "Terminal exited fullscreen")
    }

    // MARK: - Shadow Mode (Feature 15)

    /// When true, every write/exec tool returns a synthetic "[SHADOW] would have…"
    /// response without touching the real filesystem, network, or VM. The
    /// permission matrix collapses to `.auto` and every emitted event is tagged
    /// with `shadow=true` so the user can dry-run a destructive-looking task and
    /// see exactly what the agent would do before approving it for real.
    @Published var shadowMode: Bool = false

    /// The most recently completed shadow run, if any. Set when the user toggles
    /// shadow mode OFF after at least one tool call was recorded. Drives the
    /// "Replay for real" banner in chat.
    @Published var lastShadowRun: ShadowRunRecord?

    /// The conversation currently being processed by `AssistantService.send(...)`.
    /// Set at the top of every turn and cleared in the `defer`. Lets tools that
    /// don't otherwise see conversation context (e.g. `CodeActTool`) key their
    /// per-conversation state without threading IDs through the tool router.
    /// Mirrors the existing `weak var vmState` access pattern used by
    /// `LinuxBridge` and `PermissionMatrix`.
    @Published var currentConversationID: UUID?

    /// Tool calls captured during the in-progress shadow run. Cleared when shadow
    /// mode toggles on; promoted to `lastShadowRun` when shadow mode toggles off.
    private var pendingShadowCalls: [ShadowToolCallRecord] = []
    /// User prompts entered while shadow mode was active — used by
    /// "Replay for real" to re-send the same prompts with shadow disabled.
    private var pendingShadowPrompts: [String] = []
    private var shadowRunStartedAt: Date?
    private var shadowRunConversationID: UUID?

    /// Legacy filesystem for internal storage (settings, sessions — NOT user content).
    let fileSystem: VMFileSystem

    private let sessionStore: VMSessionStore
    private var autoSaveTimer: Timer?

    init(fileSystem: VMFileSystem = VMFileSystem(),
         sessionStore: VMSessionStore = .shared) {
        self.fileSystem = fileSystem
        self.sessionStore = sessionStore
        self.session = VMSession()
        self.installedApps = VMAppRegistry.builtInApps
        startAutoSave()
    }

    deinit { autoSaveTimer?.invalidate() }

    // MARK: - Window Management

    func openWindow(appID: String, title: String? = nil) {
        guard let app = installedApps.first(where: { $0.id == appID }) else { return }
        let maxZ = session.openWindows.map(\.zIndex).max() ?? 0
        let window = VMWindow(appID: appID, title: title ?? app.name,
                              frame: app.defaultWindowSize, zIndex: maxZ + 1)
        deactivateAllWindows()
        session.openWindows.append(window)
        logActivity(.appOpened, appID: appID, title: "Opened \(app.name)")
    }

    func closeWindow(id: UUID) {
        guard let window = session.openWindows.first(where: { $0.id == id }) else { return }
        session.openWindows.removeAll { $0.id == id }
        logActivity(.appClosed, appID: window.appID, title: "Closed \(window.title)")
    }

    func focusWindow(id: UUID) {
        let maxZ = session.openWindows.map(\.zIndex).max() ?? 0
        deactivateAllWindows()
        if let idx = session.openWindows.firstIndex(where: { $0.id == id }) {
            session.openWindows[idx].isActive = true
            session.openWindows[idx].zIndex = maxZ + 1
            session.openWindows[idx].state = .normal
        }
    }

    func minimizeWindow(id: UUID) {
        if let idx = session.openWindows.firstIndex(where: { $0.id == id }) {
            session.openWindows[idx].state = .minimized
            session.openWindows[idx].isActive = false
        }
    }

    func maximizeWindow(id: UUID) {
        if let idx = session.openWindows.firstIndex(where: { $0.id == id }) {
            session.openWindows[idx].state = .maximized
            session.openWindows[idx].isActive = true
        }
    }

    func moveWindow(id: UUID, to frame: VMWindowFrame) {
        if let idx = session.openWindows.firstIndex(where: { $0.id == id }) {
            session.openWindows[idx].frame = frame
        }
    }

    func updateWindowTitle(id: UUID, title: String) {
        if let idx = session.openWindows.firstIndex(where: { $0.id == id }) {
            session.openWindows[idx].title = title
        }
    }

    var activeWindow: VMWindow? { session.openWindows.first(where: \.isActive) }

    func windowsForApp(_ appID: String) -> [VMWindow] {
        session.openWindows.filter { $0.appID == appID }
    }

    // MARK: - Agent State

    func updateAgentStatus(_ status: VMAgentStatus, task: String = "",
                           appID: String? = nil, file: String? = nil, progress: Double = 0) {
        session.agentState.update(status: status, task: task, appID: appID, file: file, progress: progress)
    }

    // MARK: - Shadow Mode controls

    /// Turn shadow mode ON. Clears any in-progress recording so the new run
    /// starts fresh. Does NOT clear `lastShadowRun` — that stays available
    /// until the next "Replay for real" or explicit dismissal.
    func enableShadowMode() {
        pendingShadowCalls.removeAll()
        pendingShadowPrompts.removeAll()
        shadowRunStartedAt = Date()
        shadowRunConversationID = nil
        shadowMode = true
        logActivity(.appOpened, title: "Shadow mode enabled",
                    detail: "Tool calls will be simulated until shadow mode is disabled.")
    }

    /// Turn shadow mode OFF. If the run captured any tool calls or prompts,
    /// promote them to `lastShadowRun` so the chat banner can offer a
    /// "Replay for real" button.
    func disableShadowMode() {
        if !pendingShadowCalls.isEmpty || !pendingShadowPrompts.isEmpty {
            lastShadowRun = ShadowRunRecord(
                id: UUID(),
                startedAt: shadowRunStartedAt ?? Date(),
                endedAt: Date(),
                userPrompts: pendingShadowPrompts,
                recordedCalls: pendingShadowCalls,
                conversationID: shadowRunConversationID
            )
        }
        pendingShadowCalls.removeAll()
        pendingShadowPrompts.removeAll()
        shadowRunStartedAt = nil
        shadowRunConversationID = nil
        shadowMode = false
        logActivity(.appClosed, title: "Shadow mode disabled",
                    detail: lastShadowRun.map { "Captured \($0.recordedCalls.count) simulated tool call(s)." } ?? "")
    }

    /// Toggle entry point for the dock button.
    func toggleShadowMode() {
        if shadowMode { disableShadowMode() } else { enableShadowMode() }
    }

    /// Append a tool call to the in-progress shadow recording. Called by
    /// `AssistantToolRouter` whenever it intercepts execution while shadow
    /// mode is active.
    func recordShadowCall(_ call: ToolCall, describedAs description: String) {
        guard shadowMode else { return }
        pendingShadowCalls.append(
            ShadowToolCallRecord(
                id: UUID(),
                toolCall: call,
                description: description,
                timestamp: Date()
            )
        )
    }

    /// Note a user prompt that was sent while shadow mode was active.
    func recordShadowPrompt(_ prompt: String, conversationID: UUID) {
        guard shadowMode else { return }
        pendingShadowPrompts.append(prompt)
        if shadowRunConversationID == nil {
            shadowRunConversationID = conversationID
        }
    }

    /// Dismiss the post-run "Replay for real" banner without re-running.
    func clearLastShadowRun() {
        lastShadowRun = nil
    }

    // MARK: - Clipboard

    func copyToClipboard(_ text: String, from source: String = "user") {
        session.clipboard.copy(text, from: source)
    }

    var clipboardText: String { session.clipboard.text }

    // MARK: - Notifications

    func postNotification(appID: String, title: String, body: String) {
        session.notifications.insert(
            VMNotification(appID: appID, title: title, body: body), at: 0)
        if session.notifications.count > 50 { session.notifications = Array(session.notifications.prefix(50)) }
    }

    func markNotificationRead(id: UUID) {
        if let idx = session.notifications.firstIndex(where: { $0.id == id }) {
            session.notifications[idx].isRead = true
        }
    }

    var unreadNotificationCount: Int { session.notifications.filter { !$0.isRead }.count }

    // MARK: - Activity Log

    func logActivity(_ kind: VMActivityKind, appID: String? = nil, title: String, detail: String = "") {
        session.activityLog.append(VMActivityEntry(kind: kind, appID: appID, title: title, detail: detail))
        if session.activityLog.count > 500 { session.activityLog = Array(session.activityLog.suffix(500)) }
        session.updatedAt = Date()
    }

    var recentActivity: [VMActivityEntry] { Array(session.activityLog.suffix(50)) }

    // MARK: - File Tree

    func refreshFileTree() {
        Task {
            if let bridge = linuxBridge, bridge.isReady {
                await bridge.refreshFileTree()
                fileTree = bridge.fileTree
            } else {
                // Fallback to legacy VMFileSystem
                fileTree = try? await fileSystem.fileTree()
            }
        }
    }

    // MARK: - Dock Apps

    var dockApps: [VMAppDescriptor] {
        installedApps.filter(\.isInstalled).sorted { $0.name < $1.name }
    }

    // MARK: - Context for Agent

    /// Cached context string and its generation time. The context is rebuilt
    /// at most once every 2 seconds to avoid redundant string work when
    /// `contextForAgent()` is called on every model iteration.
    private var cachedContext: String?
    private var cachedContextTime: Date?

    /// Text snapshot of the VM state for the agent's system prompt.
    func contextForAgent() -> String {
        // Serve cached version if it's fresh (< 2 seconds old).
        if let cached = cachedContext, let time = cachedContextTime,
           Date().timeIntervalSince(time) < 2.0 {
            return cached
        }
        let result = buildContextForAgent()
        cachedContext = result
        cachedContextTime = Date()
        return result
    }

    private func buildContextForAgent() -> String {
        var parts: [String] = ["=== VIRTUAL COMPUTER STATE ==="]

        let openApps = session.openWindows.map { "\($0.title) [\($0.appID)]" }.joined(separator: ", ")
        parts.append("Open windows: \(openApps.isEmpty ? "none" : openApps)")

        if let active = activeWindow {
            parts.append("Active window: \(active.title) [\(active.appID)]")
        }

        if !session.clipboard.text.isEmpty {
            parts.append("Clipboard: \(String(session.clipboard.text.prefix(200)))")
        }

        if let tree: LinuxFileNode = fileTree ?? linuxBridge?.fileTree,
           let children = tree.children, !children.isEmpty {
            parts.append("\nFiles (\(tree.path)):")
            parts.append(formatTree(children, indent: 0, maxDepth: 3))
        }

        let tools = installedApps.filter(\.isInstalled).map(\.name).joined(separator: ", ")
        parts.append("\nInstalled apps: \(tools)")
        parts.append("Environment: Alpine Linux (all file operations use the Linux filesystem)")
        parts.append("Shell: available via terminal_run or linux_exec (any command)")
        parts.append("Home: /root (use absolute Linux paths)")
        parts.append("=== END STATE ===")
        return parts.joined(separator: "\n")
    }

    // MARK: - Persistence

    func saveSession() {
        Task { try? await sessionStore.save(session) }
    }

    func loadSession(id: UUID) async {
        if let loaded = await sessionStore.load(id: id) {
            session = loaded
        }
    }

    private func startAutoSave() {
        // Ensure the timer is created and invalidated on the main thread
        // to prevent run-loop mismatches that could cause the timer to fire
        // on a different thread or fail to invalidate properly.
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.saveSession() }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoSaveTimer = timer
    }

    private func deactivateAllWindows() {
        for i in session.openWindows.indices { session.openWindows[i].isActive = false }
    }

    private func formatTree(_ nodes: [LinuxFileNode], indent: Int, maxDepth: Int) -> String {
        guard indent < maxDepth else { return "" }
        return nodes.prefix(30).map { n in
            let pre = String(repeating: "  ", count: indent)
            let icon = n.isDirectory ? "dir" : "file"
            var line = "\(pre)[\(icon)] \(n.name)"
            if let children = n.children, indent < maxDepth - 1 {
                line += "\n" + formatTree(children, indent: indent + 1, maxDepth: maxDepth)
            }
            return line
        }.joined(separator: "\n")
    }
}

// MARK: - Shadow Mode Records (Feature 15)

/// One tool call captured during a shadow run. Held in memory only — these are
/// not persisted across launches.
struct ShadowToolCallRecord: Identifiable, Equatable {
    let id: UUID
    let toolCall: ToolCall
    /// Human-readable summary used by the bubble view ("Would have written
    /// 42 bytes to /root/foo.txt"). Comes from the tool router's
    /// `describeToolCall(_:)` so it matches what the user normally sees.
    let description: String
    let timestamp: Date
}

/// A finalized shadow run. Promoted from in-progress recording when the user
/// flips shadow mode off, surfaced in the chat as the "Replay for real" banner.
struct ShadowRunRecord: Identifiable, Equatable {
    let id: UUID
    let startedAt: Date
    let endedAt: Date
    /// User prompts entered while shadow was active. "Replay for real"
    /// re-sends these one by one with shadow mode disabled.
    let userPrompts: [String]
    /// All tool calls the agent attempted during the shadow run, in order.
    /// Useful for diagnostics; the replay path uses `userPrompts` so the
    /// agent can re-decide each call against real (not synthetic) state.
    let recordedCalls: [ShadowToolCallRecord]
    /// Conversation that hosted the shadow run, if any.
    let conversationID: UUID?
}

// MARK: - Session Store

actor VMSessionStore {
    static let shared = VMSessionStore()
    private let dir: URL
    init(base: URL = BiscuitsStorage.directory(named: "v2/VMSessions")) {
        self.dir = base; try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    func save(_ s: VMSession) throws {
        try BiscuitsStorage.makeEncoder().encode(s).write(to: dir.appendingPathComponent("\(s.id.uuidString).json"), options: .atomic)
    }
    func load(id: UUID) -> VMSession? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("\(id.uuidString).json")) else { return nil }
        return try? BiscuitsStorage.makeDecoder().decode(VMSession.self, from: d)
    }
}
