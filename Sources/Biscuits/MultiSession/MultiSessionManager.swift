import Foundation
import CoreGraphics
import Combine

// MARK: - Multi-Session Manager
//
// `@MainActor`-isolated owner of the live multi-session set. Holds the
// published list of `MultiSession`s the grid UI renders, plus per-session
// `AssistantService` + `AssistantToolRouter` instances and the in-flight
// `Task`s those services are currently driving.
//
// Concurrency: see the project guardrails "Concurrency Discipline". `@MainActor` is the
// preferred isolation pattern from the project guardrails ("compile-time isolation,
// `Sendable` (not `@unchecked`)"). All mutation happens on the main actor;
// the per-session services hop off only inside their own `send()` calls.
//
// Phase A: this class compiles, holds published state, and can drive a basic
// send via the per-session service. No UI is wired yet. The settings flag
// (`BiscuitsSettings.multiSessionModeEnabled`) gates whether the manager
// publishes a non-default `isEnabled`; Phase B reads `isEnabled` to decide
// whether to swap `ChatView`'s timeline for the grid.

@MainActor
final class MultiSessionManager: ObservableObject {
    // MARK: - Published state

    /// All active sessions, newest-first. The grid view binds directly to
    /// this. Mutated through the manager's public methods only.
    @Published private(set) var sessions: [MultiSession] = []

    /// Hard cap on total session count regardless of state. Prevents an
    /// unbounded grid from running the manager (and the published-state UI
    /// tree) out of memory when a user forgets to dismiss terminal cards.
    /// `createSession` evicts the oldest terminal session when the cap is
    /// reached; if no terminal session is available the create is rejected
    /// so an in-flight set cannot be silently truncated.
    /// BUG FIX (bug-hunter): the concurrency cap only gates NEW runs, but
    /// terminal `.completed` / `.failed` cards accumulated forever — a
    /// long-running session could leave hundreds of stale entries in
    /// `sessions`, each retaining its `AssistantService` + `AssistantToolRouter`
    /// + Combine cancellables. The total memory footprint and the
    /// `@Published` invalidation cost both grew without bound.
    static let totalSessionCap = 64

    /// Which session, if any, is the current "target" for the composer.
    /// `nil` means "next composer send creates a new session" — the user
    /// decision called out in plan §0. Set by tapping a card; cleared by
    /// tapping empty grid space or the "New session" tile.
    @Published var selectedSessionID: UUID?

    /// Which session is currently displayed in the inline-expanded panel
    /// (Phase C). `nil` = grid view, non-nil = the expanded panel is open
    /// below the grid.
    @Published var expandedSessionID: UUID?

    /// Which session has taken over the entire chat pane (Phase C). `nil` =
    /// not in fullscreen mode. Mutually exclusive with `expandedSessionID`
    /// only by UI convention — the manager does not enforce it.
    @Published var fullscreenSessionID: UUID?

    /// User-adjustable height of the inline-expanded panel. The card view's
    /// drag handle writes here; the panel binds its height to this value
    /// (Phase C). Default 360 chosen to match the typical card grid row
    /// height so the first expansion doesn't visually jump.
    @Published var expandedHeight: CGFloat = 360

    /// Live mirror of `BiscuitsSettings.multiSessionModeEnabled`. Phase B
    /// wires this bidirectionally to the settings store inside this class
    /// (no external subscriber needed): the initial value is seeded from
    /// `settingsStore.settings.multiSessionModeEnabled`, and every change
    /// via `$isEnabled.dropFirst()` writes back through the store. The
    /// `dropFirst()` is important — without it the seed itself would echo
    /// back into the store as a "write", and any other subscriber listening
    /// to the store would see a phantom toggle event at app start.
    @Published var isEnabled: Bool = false

    // MARK: - Per-session infrastructure
    //
    // Each session needs its own `AssistantService` and `AssistantToolRouter`
    // — see plan §1 "Why per-session service AND per-session router":
    //
    //   * `AssistantService` holds turn-scoped streaming state (per-turn
    //     replay builder, token counters, builder). Concurrent `send()`
    //     calls on one service would corrupt this state.
    //   * `AssistantToolRouter` caches results per-turn — concurrent
    //     sessions reading/writing the cache would alias each other's
    //     results.
    //
    // Tool *providers* are shared singletons (already MainActor-isolated
    // by the provider protocol). The constructor closure that builds each
    // per-session router is responsible for registering the same providers
    // into the new router — but the registration is cheap (dictionary
    // insert), so per-session router cost is small.

    private var services: [UUID: AssistantService] = [:]
    private var routers: [UUID: AssistantToolRouter] = [:]
    private var runningTasks: [UUID: Task<Void, Never>] = [:]
    /// Monotonically-increasing token tagging the current "owner" of each
    /// session's `runningTasks` slot. Bumped on every `sendMessage` and on
    /// every `cancel(_:)`. The Task closure captures its own value at
    /// install time; its `defer` clears the slot only when the live token
    /// still matches. Without this, the OLD task's cleanup defer can race
    /// a follow-up send and silently overwrite the new task's reference.
    /// See the comment block in `sendMessage` for the cancel→resend race
    /// the generation token defends against.
    private var taskGeneration: UInt64 = 0
    private var runningTaskGenerations: [UUID: UInt64] = [:]

    /// Per-session subscription handles for the `AssistantService.streamingEvents`
    /// (and `currentActivity`) publishers. Phase C wire-up: each per-session
    /// service emits `.started` / `.contentDelta` / `.toolCallReady` / `.done`
    /// just like the main chat service, but `ChatViewModel` is NOT observing
    /// the per-session services — it only observes the main chat's service.
    /// Without this subscription, the grid card's snippet would stay empty for
    /// the duration of a turn and only update when `applyTurnResult` writes the
    /// final conversation back at the end (bug-hunter milestone-1 flag #7).
    ///
    /// The publisher is delivered on `DispatchQueue.main` so the closure can
    /// mutate `sessions` directly without an extra `Task { @MainActor in ... }`
    /// hop (cheap; everything below the receive is already cheap).
    private var streamingCancellables: [UUID: AnyCancellable] = [:]
    private var activityCancellables: [UUID: AnyCancellable] = [:]

    /// Per-session Combine subscriptions on `service.$currentTurnToolCallCount`
    /// (Phase D). Each emission drives a `.toolCount` progress recomputation
    /// so the card's bar climbs as the model fires tools through the turn.
    /// Held alongside `streamingCancellables` so cleanup paths
    /// (`dismiss`, `cancelAllAndClear`) can release them in one pass.
    private var progressCancellables: [UUID: AnyCancellable] = [:]

    /// Per-session "tick" tasks that drive a per-second
    /// `recomputeProgress(...)` while the session is `.running` (Phase D).
    /// The streaming/tool subscriptions fire when WE move state — the timer
    /// catches plan-phase advances we don't observe directly (the
    /// `shadowPlan` is a shared `@Published` on `VMState`, but a per-second
    /// sample is more SwiftUI-safe than another global Combine subscription
    /// that would re-fire SwiftUI invalidation on every desktop-level plan
    /// update).
    ///
    /// We use `Task`-based timers rather than a `DispatchSourceTimer` for
    /// two reasons: (1) the cancellation surface is `Task.cancel()` +
    /// `Task.isCancelled`, which composes naturally with the rest of the
    /// manager's MainActor isolation; (2) a `DispatchSourceTimer` would
    /// require careful actor hopping and `cancel()` ordering to avoid
    /// "fired after cancel" callbacks racing the cleanup. A simple
    /// `while !Task.isCancelled { await sleep(); recompute(); }` is the
    /// smallest possible primitive with the right semantics.
    ///
    /// The tasks are started lazily on the first status flip to `.running`
    /// and cancelled when status goes to `.completed` / `.failed` / on
    /// `cancel(_:)` / on `dismiss(_:)` / on `cancelAllAndClear()`.
    private var progressTimers: [UUID: Task<Void, Never>] = [:]

    /// Shared progress tracker. Mutable (private(set)) because
    /// `attachTracker(_:)` swaps it when the user adopts a new workspace
    /// — the tracker is workspace-rooted, so a workspace change requires a
    /// fresh actor instance pointed at the new path.
    private(set) var progressTracker: SharedProgressTracker
    /// Per-session factory closures. `var` so `rebindFactories(...)` can
    /// replace them after the `AppCoordinator` has fully constructed its
    /// dependency graph — the closures need to capture references that
    /// don't exist yet at the moment `MultiSessionManager.init` runs.
    private var makeService: (AssistantToolRouter) -> AssistantService
    private var makeRouter: () -> AssistantToolRouter
    /// Combine cancellable for the `$isEnabled` → settings-store sink.
    /// Held so the sink lives for the manager's lifetime; never reassigned.
    private var settingsSink: AnyCancellable?
    /// Weak reference to the settings store. Held weakly so the manager
    /// doesn't keep the store alive (the store is a long-lived singleton
    /// owned by `AppCoordinator`, but we still don't want a cycle through
    /// it). Set in `init`.
    private weak var settingsStore: BiscuitsSettingsStore?

    // MARK: - Init

    /// - Parameters:
    ///   - settingsStore: shared `BiscuitsSettingsStore`. The manager seeds
    ///     `isEnabled` from `settings.multiSessionModeEnabled` and sinks
    ///     subsequent `$isEnabled` changes back into the store, so the
    ///     toggle is persistent across app launches.
    ///   - progressTracker: shared markdown progress writer (one per
    ///     workspace). Phase A does not yet read or write through it; held
    ///     so Phase E can wire announce/update/remove from inside
    ///     `sendMessage`. May be replaced via `attachTracker(_:)` when the
    ///     user switches workspace.
    ///   - makeRouter: factory closure that returns a fully-wired
    ///     `AssistantToolRouter` for one session. Same loose-coupling
    ///     rationale as `makeService`. Replaceable post-init via
    ///     `rebindFactories(makeRouter:makeService:)`.
    ///   - makeService: factory closure that returns a fully-wired
    ///     `AssistantService` for one session, bound to the supplied router
    ///     (which the manager has already stored in `routers[sessionID]`).
    ///     The caller (typically `AppCoordinator`) is responsible for
    ///     connecting the new service to its event store, vmState, etc. —
    ///     the manager has no opinion about how a service is built beyond
    ///     "share the same router instance the manager just made for it".
    init(
        settingsStore: BiscuitsSettingsStore,
        progressTracker: SharedProgressTracker,
        makeRouter: @escaping () -> AssistantToolRouter,
        makeService: @escaping (AssistantToolRouter) -> AssistantService
    ) {
        self.settingsStore = settingsStore
        self.progressTracker = progressTracker
        self.makeRouter = makeRouter
        self.makeService = makeService
        // Seed from the persisted setting BEFORE wiring the sink so the
        // initial assignment doesn't re-echo through the sink and trigger
        // a phantom UI redraw.
        self.isEnabled = settingsStore.settings.multiSessionModeEnabled

        // Wire bidirectional sync. `dropFirst()` swallows the synchronous
        // CurrentValueSubject-style replay that `@Published` would otherwise
        // fire — without it, the very first sink invocation would write the
        // seed value back into the store (which is harmless but wasteful).
        // Hold the cancellable for the manager's lifetime.
        //
        // We also explicitly call `settingsStore.save()` so the toggle is
        // persisted to disk — the store does NOT auto-save on every
        // `@Published` mutation (see `BiscuitsSettingsStore.save()` —
        // it's called manually at every settings mutation site). The save
        // call is idempotent and cheap on the encrypted settings.json.
        self.settingsSink = $isEnabled
            .dropFirst()
            .sink { [weak settingsStore] newValue in
                guard let settingsStore else { return }
                // Idempotency guard: avoid re-writing the same value (saves
                // a `save()` round-trip and prevents the settings store from
                // publishing a no-op change to other observers).
                if settingsStore.settings.multiSessionModeEnabled != newValue {
                    settingsStore.settings.multiSessionModeEnabled = newValue
                    settingsStore.save()
                }
            }
    }

    /// Replace the per-session factory closures. The `AppCoordinator` calls
    /// this once near the end of its init, AFTER the full dependency graph
    /// is constructed — that's when the closures can capture `[weak self]`
    /// on the coordinator and reach into the fully-wired main router /
    /// permission matrix / event store etc. to build per-session pairs
    /// with the same surface as the main chat router.
    ///
    /// Safe to call at any time on the main actor: existing already-built
    /// sessions keep their already-attached service + router (we don't
    /// rebuild on rebind), only future `createSession(_:)` calls see the
    /// new factories.
    func rebindFactories(
        makeRouter: @escaping () -> AssistantToolRouter,
        makeService: @escaping (AssistantToolRouter) -> AssistantService
    ) {
        self.makeRouter = makeRouter
        self.makeService = makeService
    }

    /// Detach the current tracker. Called by `AppCoordinator.adoptWorkspace`
    /// before the workspace root flips — every in-flight session task is
    /// cancelled via `cancelAllAndClear()` BEFORE detach, so no session is
    /// holding a write reference into the old tracker when we swap.
    func detachTracker() {
        // No-op for the actor instance itself — actors die when they're
        // unreferenced, and after this method returns the manager's
        // `progressTracker` slot will be overwritten by `attachTracker`.
        // The hook exists for future Phase-E callers that want to flush
        // pending writes before the swap.
    }

    /// Replace the tracker with one pointed at the freshly-adopted
    /// workspace root. The caller (`AppCoordinator.adoptWorkspace`)
    /// constructs the new tracker against `handle.rootURL`.
    func attachTracker(_ newTracker: SharedProgressTracker) {
        self.progressTracker = newTracker
    }

    /// Cancel every in-flight task, drop every per-session service +
    /// router, and clear the sessions list. Used by
    /// `AppCoordinator.adoptWorkspace` because every session holds a
    /// service whose router has providers wired against the OLD workspace
    /// (file tool workspace handles, etc.) — switching workspace means the
    /// safest path is to nuke the set rather than try to surgically rewire
    /// each per-session router on the fly.
    ///
    /// Returns the count of sessions that were cancelled — non-zero means
    /// the caller should surface a notice to the user (their multi-session
    /// work was interrupted by the workspace switch).
    @discardableResult
    func cancelAllAndClear() -> Int {
        let cancelled = runningTasks.count
        for (_, task) in runningTasks {
            task.cancel()
        }
        runningTasks.removeAll()
        // Bump generation so every in-flight task's defer sees a token
        // mismatch and leaves the (already empty) slot alone, then drop
        // every generation entry so a future `sendMessage` against a
        // brand-new session lands cleanly.
        taskGeneration &+= 1
        runningTaskGenerations.removeAll()
        // Tear down the per-session Combine subscriptions BEFORE dropping
        // the services they're observing. `AnyCancellable.deinit` cancels
        // the subscription automatically, but doing the wipe explicitly
        // here means a late event from a still-running task can't slip
        // through into a now-empty `sessions` array (the sink closure
        // captures the session id by value; it would no-op once `sessions`
        // is empty, but freeing the cancellables here makes the cleanup
        // intent explicit).
        streamingCancellables.removeAll()
        activityCancellables.removeAll()
        // Phase D: drop the progress cancellables and cancel every per-
        // second timer. The timers capture `[weak self]` so they'd no-op
        // after the manager goes away, but we still cancel explicitly to
        // avoid keeping their wakeup slots around for the cooperative
        // cancel to drain.
        progressCancellables.removeAll()
        for (_, timer) in progressTimers { timer.cancel() }
        progressTimers.removeAll()
        services.removeAll()
        routers.removeAll()
        sessions.removeAll()
        selectedSessionID = nil
        expandedSessionID = nil
        fullscreenSessionID = nil
        return cancelled
    }

    // MARK: - Session lifecycle

    /// Create a new session, optionally seeded with a first user message
    /// already appended to its `Conversation`. Returns the new session ID
    /// so the caller can immediately target it for `sendMessage`.
    ///
    /// Sessions are prepended (newest-first) so the grid's natural reading
    /// order shows the most recent at the top-left card.
    @discardableResult
    func createSession(seedingMessage: String? = nil) -> UUID {
        // BUG FIX (bug-hunter): enforce total session cap. When we're at
        // the ceiling, evict the OLDEST terminal session (the one whose
        // `.completed`/`.failed` card has been sitting in the grid the
        // longest). If no terminal session is available to evict — i.e.
        // every slot is an in-flight or idle session — refuse to create
        // a new one rather than silently dropping live work. This keeps
        // the grid bounded without ever truncating in-progress work.
        if sessions.count >= Self.totalSessionCap {
            let evictIndex = sessions.lastIndex(where: { $0.status == .completed || $0.status == .failed })
            if let evictIndex {
                let evictID = sessions[evictIndex].id
                BiscuitsLog.assistant.notice(
                    "MultiSessionManager.createSession: at cap \(Self.totalSessionCap, privacy: .public), evicting terminal session \(evictID, privacy: .public)"
                )
                dismiss(evictID)
            } else {
                // All sessions are live (idle / running / awaitingInput).
                // Surface the cap by returning a fresh UUID that isn't
                // registered — callers that resolve session by id will
                // see the missing slot and the caller-side guard (e.g.
                // `sendMessage`'s service-lookup) will bail cleanly.
                // We return a fresh UUID so the caller's `.contains` check
                // misses and the failure path runs the same as any other
                // missing-session case. Better than silently overwriting
                // a live session or returning an existing one.
                BiscuitsLog.assistant.error(
                    "MultiSessionManager.createSession: at cap \(Self.totalSessionCap, privacy: .public) and no terminal session to evict — rejecting create"
                )
                return UUID()
            }
        }
        let id = UUID()
        var conv = Conversation()
        if let seed = seedingMessage, !seed.isEmpty {
            conv.messages.append(AssistantMessage(role: .user, text: seed))
            conv.autoTitle()
        }

        // Wire a fresh service + router pair for this session. The router
        // is built first so the service can be constructed against it —
        // `AssistantService.init` stores a non-optional reference to its
        // router, so the two must share the same instance from birth.
        // Both factories return objects already main-actor-isolated by
        // their declarations (`AssistantService` and `AssistantToolRouter`
        // are both `@MainActor`).
        let router = makeRouter()
        let service = makeService(router)
        services[id] = service
        routers[id] = router

        // Phase C live-streaming wire-up (bug-hunter flag #7): subscribe to
        // the per-session service's streaming events so the card's snippet
        // grows in real time. `ChatViewModel.handleStreamingEvent` is bound
        // to the MAIN chat service only — without these per-session sinks
        // the multi-session cards would only render text after the turn
        // finished (via `applyTurnResult`). We forward `.started`,
        // `.contentDelta`, and `.toolCallReady` to the session's underlying
        // conversation so the snippet matches what `MessageBubbleView`
        // would render in the fullscreen view.
        //
        // The publisher is delivered on the main queue so the closure can
        // mutate `sessions` directly. `[weak self]` defends against the
        // case where the manager is torn down while a per-session service
        // is still emitting (e.g. workspace switch).
        streamingCancellables[id] = service.streamingEvents
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                self?.handleStreamingEvent(sessionID: id, event: event)
            }
        activityCancellables[id] = service.$currentActivity
            .receive(on: DispatchQueue.main)
            .sink { [weak self] activity in
                self?.handleActivityChange(sessionID: id, activity: activity)
            }
        // Phase D progress-bar driver: every per-turn tool-call increment
        // re-runs the progress source resolver. The recompute is cheap (one
        // comparison + zero or one struct assignment), but we still gate
        // via the idempotency check inside `recomputeProgress` so a steady
        // stream of zero-impact updates can't cascade into a SwiftUI
        // invalidation flood (anti-pattern #4: streaming-rate publishers
        // must be throttled). Combine fires once per `@Published`
        // mutation; `recomputeProgress` writes back only on a real value
        // change.
        progressCancellables[id] = service.$currentTurnToolCallCount
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.recomputeProgress(sessionID: id, reason: .toolCount)
            }

        let title: String
        if let seed = seedingMessage, !seed.isEmpty {
            // Title slice: first 64 chars of the seed, on one line. Matches
            // `Conversation.autoTitle` shape so the card and the underlying
            // conversation read the same to the user.
            let trimmed = seed.trimmingCharacters(in: .whitespacesAndNewlines)
            let cap = 64
            title = trimmed.count <= cap
                ? trimmed
                : String(trimmed.prefix(cap)) + "…"
        } else {
            title = "New session"
        }

        let session = MultiSession(
            id: id,
            conversation: conv,
            title: title
        )
        sessions.insert(session, at: 0)
        return id
    }

    /// Update the selected session (the composer's send target). Pass `nil`
    /// to clear the selection — subsequent sends will create new sessions.
    func selectSession(_ id: UUID?) {
        selectedSessionID = id
    }

    func composerDraft(for sessionID: UUID) -> String {
        sessions.first(where: { $0.id == sessionID })?.composerDraft ?? ""
    }

    func setComposerDraft(_ draft: String, for sessionID: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].composerDraft = draft
        sessions[index].lastActivityAt = Date()
    }

    /// Per-session event store for fullscreen trace. The main chat view-model
    /// is deliberately not involved; traces filter by this worker
    /// conversation's id.
    func eventStore(for sessionID: UUID) -> AgentEventStore? {
        services[sessionID]?.eventStore
    }

    /// Regenerate an assistant reply inside one worker session. Mirrors the
    /// main chat action but slices this session's `Conversation` and resends
    /// through this session's service.
    @discardableResult
    func regenerate(sessionID: UUID, from assistantMessageID: UUID) -> Bool {
        guard runningTasks[sessionID] == nil,
              let index = sessions.firstIndex(where: { $0.id == sessionID }) else {
            return false
        }
        let original = sessions[index].conversation
        guard let assistantIdx = original.messages.firstIndex(where: { $0.id == assistantMessageID }),
              original.messages[assistantIdx].role == .assistant else {
            return false
        }
        var userIdx = assistantIdx - 1
        while userIdx >= 0 && original.messages[userIdx].role != .user {
            userIdx -= 1
        }
        guard userIdx >= 0 else { return false }

        let userText = original.messages[userIdx].text
        var sliced = original
        sliced.messages = Array(sliced.messages.prefix(upTo: userIdx))
        sliced.updatedAt = Date()
        sessions[index].conversation = sliced
        sessions[index].composerDraft = ""
        sessions[index].lastActivityAt = Date()

        let accepted = sendMessage(userText, targetSessionID: sessionID)
        if !accepted, let restoreIndex = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[restoreIndex].conversation = original
        }
        return accepted
    }

    /// Load a worker session's user prompt back into that worker's mini
    /// composer and slice the worker conversation before the prompt.
    @discardableResult
    func editPrompt(sessionID: UUID, from userMessageID: UUID) -> Bool {
        guard runningTasks[sessionID] == nil,
              let index = sessions.firstIndex(where: { $0.id == sessionID }) else {
            return false
        }
        var conversation = sessions[index].conversation
        guard let userIdx = conversation.messages.firstIndex(where: { $0.id == userMessageID }),
              conversation.messages[userIdx].role == .user else {
            return false
        }
        let userText = conversation.messages[userIdx].text
        conversation.messages = Array(conversation.messages.prefix(upTo: userIdx))
        conversation.updatedAt = Date()
        sessions[index].conversation = conversation
        sessions[index].composerDraft = userText
        sessions[index].lastActivityAt = Date()
        return true
    }

    /// Branch a worker session at a message into a new worker session. This is
    /// intentionally separate from `ChatViewModel.branchConversation(at:)`;
    /// using the main chat VM here would fork whichever conversation is
    /// active in the sidebar, not the worker session the user clicked.
    @discardableResult
    func branchSession(sessionID: UUID, at messageID: UUID) -> Bool {
        guard runningTasks[sessionID] == nil,
              let index = sessions.firstIndex(where: { $0.id == sessionID }) else {
            return false
        }
        let parent = sessions[index].conversation
        guard let anchorIndex = parent.messages.firstIndex(where: { $0.id == messageID }) else {
            return false
        }

        let seedMessages = Array(parent.messages.prefix(through: anchorIndex))
        let forkTitle = Self.makeForkTitle(parentTitle: sessions[index].title)
        let fork = Conversation(
            id: UUID(),
            title: forkTitle,
            messages: seedMessages,
            profileID: parent.profileID,
            collaborationSession: parent.collaborationSession,
            isPinned: false,
            folderName: parent.folderName,
            createdAt: Date(),
            updatedAt: Date(),
            sourcePlatform: parent.sourcePlatform,
            compactedHistory: parent.compactedHistory,
            parentID: parent.id,
            forkedFromMessageID: messageID,
            privacy: parent.privacy,
            recordedAutonomyLevel: parent.recordedAutonomyLevel,
            projectID: parent.projectID,
            stickyPreamble: parent.stickyPreamble
        )

        let forkSessionID = createSession(seedingMessage: nil)
        guard let forkIndex = sessions.firstIndex(where: { $0.id == forkSessionID }) else {
            return false
        }
        sessions[forkIndex].conversation = fork
        sessions[forkIndex].title = forkTitle
        sessions[forkIndex].lastActivityAt = Date()
        selectedSessionID = forkSessionID
        fullscreenSessionID = forkSessionID
        return true
    }

    private static func makeForkTitle(parentTitle: String) -> String {
        let trimmed = parentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Session branch" : "\(trimmed) (branch)"
    }

    /// Dispatch a user message to the targeted session (or a new one when
    /// `targetSessionID` is nil). The send is wrapped in a `Task` so the
    /// manager can cancel it via `cancel(_:)` — the task is tracked in
    /// `runningTasks` and cleared in its own `defer`.
    ///
    /// Phase A keeps this minimal: no provenance plumbing beyond the
    /// `.userChat` default, no progress-tracker integration, no SLL or
    /// memory pipeline interaction beyond what the per-session service
    /// already does for itself. Phase B routes the composer to this method
    /// when `isEnabled` is true.
    ///
    /// Returns `true` when the message was accepted (a task was spawned),
    /// `false` when the manager dropped it (the targeted session was
    /// missing AND we couldn't create a new one, or the targeted session
    /// is already running and a duplicate-send guard fired). The caller
    /// is expected to leave the composer's input field intact when this
    /// returns false so the user can see their message wasn't dispatched.
    @discardableResult
    func sendMessage(_ text: String, targetSessionID: UUID?) -> Bool {
        // Resolve target — nil always means new session per plan §4
        // ("Untargeted composer messages create a new session").
        //
        // BUG FIX (milestone-1 audit): track whether we routed through
        // `createSession(seedingMessage: text)` via a local flag, NOT by
        // re-checking `targetSessionID == nil` below. The `else` branch is
        // ALSO reached when `targetSessionID != nil` but the named session
        // no longer exists (e.g. dismissed between selection and send) —
        // in that case the previous code seeded a fresh session AND then
        // failed the `targetSessionID == nil` test in the skipUserAppend
        // check, so `send()` would re-append the user message and the
        // chat would show the prompt twice.
        // BUG FIX (milestone-1 audit): enforce the cross-session
        // concurrency cap from plan §2 BEFORE creating a fresh session,
        // so we don't leak an empty session card into the grid when the
        // cap is hit. Multiple sessions running their 15-loop ceilings
        // in parallel can saturate cost faster than `CostGovernor` reads
        // update — `multiSessionMaxConcurrent` is the coarse pre-flight
        // throttle on top of the dollar governor. Range clamped 1...12
        // to match the BiscuitsSettings documentation; a misconfigured
        // value (e.g. zero) would otherwise lock the user out entirely.
        let configuredCap = settingsStore?.settings.multiSessionMaxConcurrent ?? 4
        let cap = max(1, min(12, configuredCap))

        // If the target session already exists AND is the one already
        // running, we'll bounce on the duplicate-send guard below. The
        // cap only gates NEW runs — we count sessions whose status is
        // currently `.running` and refuse to push past the cap.
        let willStartNewRun: Bool
        if let id = targetSessionID, sessions.contains(where: { $0.id == id }) {
            // Targeting an existing session — only counts as a new run if
            // it isn't already running (in which case the duplicate-send
            // guard catches it first).
            willStartNewRun = sessions.first(where: { $0.id == id })?.status != .running
        } else {
            willStartNewRun = true
        }
        if willStartNewRun, activeRunCount >= cap {
            BiscuitsLog.assistant.notice(
                "MultiSessionManager.sendMessage: concurrency cap \(cap, privacy: .public) reached — rejecting new run"
            )
            return false
        }

        let sessionID: UUID
        let didCreateNewSessionForSeed: Bool
        if let id = targetSessionID, sessions.contains(where: { $0.id == id }) {
            sessionID = id
            didCreateNewSessionForSeed = false
        } else {
            sessionID = createSession(seedingMessage: text)
            didCreateNewSessionForSeed = true
        }

        guard let service = services[sessionID],
              let index = sessions.firstIndex(where: { $0.id == sessionID }) else {
            BiscuitsLog.assistant.error(
                "MultiSessionManager.sendMessage: missing service or session for \(sessionID, privacy: .public)"
            )
            return false
        }

        // BUG FIX (milestone-1 audit): per-session in-flight guard.
        // `AssistantService.send` and `AssistantToolRouter` are `@MainActor`
        // but MainActor methods reenter at every `await` boundary, so a
        // second concurrent `service.send(...)` on the same service WILL
        // interleave token streaming, mutate the same `@Published`
        // streaming state, and alias the per-turn replay builder. The
        // plan's §1 rationale ("Concurrent send() calls on one service
        // would corrupt this state") is exactly the bug — the manager has
        // to enforce it.
        //
        // When the user fires a second send at an already-running session
        // we reject it (returning false) so the caller can leave the
        // composer's input intact and the user sees the message wasn't
        // dispatched. Queuing would require turn-aware ordering inside
        // the service; rejection is the safe, surprise-free Phase B
        // behaviour. The card already exposes a stop button while running,
        // and `selectedSessionID` can be cleared to route the next send
        // to a fresh session.
        if runningTasks[sessionID] != nil {
            BiscuitsLog.assistant.notice(
                "MultiSessionManager.sendMessage: session \(sessionID, privacy: .public) is already running — rejecting duplicate send"
            )
            return false
        }

        // Mark running before the Task spawns so the UI sees the pill
        // change immediately — there's no observable gap between the
        // composer's send and the bar lighting up.
        sessions[index].status = .running
        sessions[index].lastActivityAt = Date()

        // Phase D progress: kick the bar to a fresh starting state and
        // launch the per-second timer that picks up plan-phase advances
        // captured outside our streaming/tool-count hooks.
        //
        // Direct-write the start state rather than going through
        // `recomputeProgress` here because the per-session service still
        // holds the PREVIOUS turn's `currentTurnToolCallCount` (the reset
        // to 0 happens inside `AssistantService.send()`, which runs on
        // the next MainActor tick after the task is scheduled below).
        // Skipping the recompute avoids the one-tick flash where the bar
        // shows the previous turn's count before the Combine subscription
        // catches up. Once the service starts and resets the counter,
        // the subscription fires and overwrites this fresh state.
        let initialCap = max(service.maxLoopsPerSend, 1)
        let initialProgress = MultiSessionProgress(
            fraction: 0,
            source: .toolCount(used: 0, cap: initialCap),
            label: "Starting…"
        )
        if sessions[index].progress != initialProgress {
            sessions[index].progress = initialProgress
        }
        startProgressTimerIfNeeded(sessionID: sessionID)

        // Capture a copy of the conversation for the service call. The
        // `inout` send signature mutates the local copy; we write the
        // mutated value back onto `sessions[index]` after the call returns.
        var conversation = sessions[index].conversation

        // If we just seeded a fresh session with this exact message above,
        // skip the user append inside `send()` — otherwise we'd duplicate
        // the message. We deliberately use the local `didCreateNewSessionForSeed`
        // flag (not `targetSessionID == nil`) so the seed-path is correctly
        // identified even when the caller passed a stale session id that
        // didn't resolve.
        let skipUserAppend: Bool
        if didCreateNewSessionForSeed,
           let last = conversation.messages.last,
           last.role == .user, last.text == text {
            skipUserAppend = true
        } else {
            skipUserAppend = false
        }

        // BUG FIX (milestone-1 audit): generation token for compare-and-
        // clear. The previous unconditional
        // `self?.runningTasks[sessionID] = nil` in the defer below would
        // wipe out a SUCCESSOR task installed by a follow-up `sendMessage`
        // after `cancel(_:)` cleared the slot — since Swift cancellation
        // is cooperative, the old task can still be alive when the new
        // one is registered, and its defer fires AFTER the new task is
        // already in the dict. Each send bumps `taskGeneration` and
        // captures the new value; the defer only clears the slot if its
        // captured generation still matches the live counter.
        taskGeneration &+= 1
        let myGeneration = taskGeneration
        let task = Task<Void, Never> { @MainActor [weak self] in
            defer {
                // Only clear our OWN slot. If a follow-up `sendMessage`
                // already replaced us, the live counter has advanced past
                // our captured generation and we leave the slot alone.
                if let manager = self,
                   manager.runningTaskGenerations[sessionID] == myGeneration {
                    manager.runningTasks[sessionID] = nil
                    manager.runningTaskGenerations[sessionID] = nil
                }
            }
            do {
                // Phase C: pin the task-local session ID for the duration of
                // the per-session turn so any nested code path (Wide research
                // workers, collaboration handoffs, VMFilesApp mutation hooks,
                // etc.) can read `MultiSessionContext.currentSessionID` and
                // attribute its side-effects to the right session.
                // `MultiSessionContext.withSession(_:body:)` is just a
                // convenience wrapper around `@TaskLocal.withValue` so the
                // binding lives only inside this `try await` and unwinds
                // automatically when the call returns or throws.
                try await MultiSessionContext.withSession(sessionID) {
                    try await service.send(
                        userText: text,
                        conversation: &conversation,
                        skipUserAppend: skipUserAppend
                    )
                }
                // Cancellation race guard: if `cancel(_:)` was called after
                // `send()` passed its last await but before we got here, the
                // task is marked cancelled even though `send()` returned
                // success. `cancel(_:)` already flipped the session to
                // `.failed` in that case, so do not downgrade to `.completed`
                // — write back the conversation, leave the failed status.
                let finalStatus: MultiSessionStatus? = Task.isCancelled
                    ? nil
                    : .completed
                self?.applyTurnResult(
                    sessionID: sessionID,
                    conversation: conversation,
                    status: finalStatus,
                    generation: myGeneration
                )
            } catch is CancellationError {
                // Cancellation is its own status; `cancel(_:)` already
                // flipped the session to `.failed` when it was running.
                // Still write back any partial conversation state so the
                // user sees the in-flight message that was cut off.
                self?.applyTurnResult(
                    sessionID: sessionID,
                    conversation: conversation,
                    status: nil,
                    generation: myGeneration
                )
            } catch {
                BiscuitsLog.assistant.error(
                    "MultiSessionManager.sendMessage(\(sessionID, privacy: .public)): \(error.localizedDescription, privacy: .public)"
                )
                self?.applyTurnResult(
                    sessionID: sessionID,
                    conversation: conversation,
                    status: .failed,
                    generation: myGeneration
                )
            }
        }
        runningTasks[sessionID] = task
        runningTaskGenerations[sessionID] = myGeneration
        return true
    }

    /// Toggle the inline-expanded panel. Pass `nil` to collapse, a session
    /// ID to expand that session inline (Phase C UI).
    func expand(_ id: UUID?) {
        expandedSessionID = id
    }

    /// Toggle fullscreen takeover. Pass `nil` to leave fullscreen, a session
    /// ID to make that session occupy the entire chat pane (Phase C UI).
    func fullscreen(_ id: UUID?) {
        fullscreenSessionID = id
    }

    /// Cancel the in-flight task for a session, if any. Marks the session
    /// `.failed` ONLY if the cancellation interrupted a running turn —
    /// idle / completed / failed sessions are left untouched.
    ///
    /// We clear the `runningTasks` slot synchronously (so a follow-up
    /// `sendMessage` is no longer rejected by the in-flight guard) AND
    /// bump the generation token so the cancelled task's later defer
    /// can't clobber a successor task. The cancelled task continues to
    /// run cooperatively until it hits its next `Task.isCancelled`
    /// check.
    func cancel(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let wasRunning = sessions[index].status == .running
        runningTasks[id]?.cancel()
        runningTasks[id] = nil
        // Bump generation so the cancelled task's `defer` can't clobber
        // a later send's task. The slot is cleared above; the generation
        // bump is what makes the OLD task's identity check fail if a
        // new send installs a successor while the cancelled task is
        // still draining its await stack.
        taskGeneration &+= 1
        runningTaskGenerations[id] = nil
        // Phase D: stop the per-second progress timer for this session.
        // The timer's loop also bails out on its own once it sees
        // `status != .running`, but cancelling here means the loop wakes
        // up at the cancellation point (next `Task.sleep` await) rather
        // than waiting up to a full second to notice.
        progressTimers[id]?.cancel()
        progressTimers[id] = nil
        if wasRunning {
            sessions[index].status = .failed
            sessions[index].lastActivityAt = Date()
        }
    }

    /// Remove a session from the grid. Only allowed for terminal states
    /// (`.completed` / `.failed`) — dismissing a running session would
    /// orphan the in-flight task and leak the per-session service. The
    /// caller should `cancel(_:)` first if the session is still running.
    func dismiss(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let status = sessions[index].status
        guard status == .completed || status == .failed else { return }
        sessions.remove(at: index)
        // BUG FIX (milestone-2 audit): drop this session's block from the
        // shared `progress.md` tracker so dismissed sessions don't
        // accumulate dead entries in the on-disk markdown. Previously a
        // user that ran twenty quick sessions, dismissed each one, would
        // leave twenty stale `## Session XXXXXX` blocks in
        // `<workspace>/.biscuits/multi-session/progress.md` — visible
        // when the user `cat`s the file AND surfaced to other sessions
        // via `coord_read_progress` (they'd see "blocks for sessions
        // that don't exist anymore"). The actor's `remove(sessionID:)`
        // path triggers the debounced flush, so the disk file converges
        // without us blocking the dismiss return.
        let tracker = progressTracker
        Task {
            await tracker.remove(sessionID: id)
        }
        services.removeValue(forKey: id)
        routers.removeValue(forKey: id)
        runningTasks.removeValue(forKey: id)
        runningTaskGenerations.removeValue(forKey: id)
        // Phase C: drop the streaming-event subscription too so the freed
        // service can deinit cleanly (Combine sinks otherwise hold a strong
        // reference into the subject's subscriber list). Without this, the
        // service+router pair would leak until the manager itself dies.
        streamingCancellables.removeValue(forKey: id)
        activityCancellables.removeValue(forKey: id)
        // Phase D: same hygiene for the progress-bar Combine subscription
        // and any still-active timer. The terminal-status paths
        // (`applyTurnResult` / `cancel(_:)`) already cancel the timer, so
        // the entry here is usually nil; the unconditional `.cancel()` is
        // a defensive belt-and-suspenders in case `dismiss` is reached
        // through a future code path that bypassed those.
        progressCancellables.removeValue(forKey: id)
        progressTimers[id]?.cancel()
        progressTimers.removeValue(forKey: id)
        if selectedSessionID == id { selectedSessionID = nil }
        if expandedSessionID == id { expandedSessionID = nil }
        if fullscreenSessionID == id { fullscreenSessionID = nil }
        // BUG FIX (2026-05-18 audit, MEDIUM-F): defensive hygiene for the
        // three session-id pointers. If a prior code path (cancelAllAndClear,
        // or a race) left `selectedSessionID`/`expandedSessionID`/
        // `fullscreenSessionID` pointing at a session that no longer
        // exists in `sessions`, the equality-only check above missed it.
        // Reconcile against the canonical `sessions` array so the pointer
        // is either nil OR a real session id — never stale.
        let livingIDs = Set(sessions.map(\.id))
        if let sel = selectedSessionID, !livingIDs.contains(sel) { selectedSessionID = nil }
        if let exp = expandedSessionID, !livingIDs.contains(exp) { expandedSessionID = nil }
        if let fs = fullscreenSessionID, !livingIDs.contains(fs) { fullscreenSessionID = nil }
    }

    // MARK: - Mutation hooks (Phase C-D)
    //
    // These will be called from `VMFilesApp` (file-edit reporting) and the
    // progress source resolver (plan-phase or tool-count derived). Phase A
    // wires the entry points so the per-session service can take a weak
    // pointer to the manager and call them — but no in-codebase caller
    // exercises them yet.

    /// Record a workspace-file mutation against a session. Appended to the
    /// session's `filesEdited` list so the "Files edited" button can list
    /// them later. Updates `lastActivityAt`.
    ///
    /// Phase E: also pushes the edit into the shared `SharedProgressTracker`
    /// as an OBSERVED claim — even if the agent never called
    /// `coord_announce_intent`, the tracker still shows what files this
    /// session has actually touched. This makes the conflict-detection
    /// useful when agents are sloppy about pre-declaration: a second
    /// session's `coord_read_progress` will see the observed claim and
    /// know not to step on the same file.
    ///
    /// Observed vs declared: pre-declared claims (from `coord_announce_intent`)
    /// land in the tracker with their bare `intent` string ("edit", "create",
    /// "delete", "move"). Observed claims land with an `(observed)` suffix
    /// — "edit (observed)" / "create (observed)" — so consumers
    /// (`coord_read_progress`, the markdown renderer) can distinguish the
    /// two. The suffix is plain string convention rather than an enum field
    /// to keep the tracker's `Claim` shape backward-compatible.
    func reportFileEdit(sessionID: UUID, edit: MultiSessionFileEdit) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].filesEdited.append(edit)
        sessions[index].lastActivityAt = Date()

        // Phase E: push into the shared tracker. Off-actor via `Task` because
        // the tracker is an actor and we're on the main actor. The Task
        // body is short — actor hop + dictionary update + scheduled flush —
        // so we don't bother holding onto the handle. Cancellation safety:
        // the task captures the tracker by strong reference (the
        // `progressTracker` property is owned by the manager; the actor
        // outlives any single edit report).
        let tracker = progressTracker
        // 2026-05-13 audit: cross-session credentials leak via the shared
        // tracker. If this session's conversation has touched a credentials-
        // gated tool (credentials_*, history_read, history_diff,
        // history_snapshot, browseruse_evaluate, self_learn_request_credential),
        // the agent has seen sensitive material in-context and any tool-call
        // summary string it authored thereafter may echo it. The summary
        // lands in `progress.md` AND is surfaced to OTHER sessions via
        // `coord_read_progress` — a previously-undocumented persistent leak
        // channel that the rest of the pipeline (Replay/Export/FTS5/SLL/
        // Memory) already redacts. Mirror the same predicate here: when the
        // session has touched a credentials-gated tool, replace the summary
        // with the standard placeholder before it leaves this session.
        // The file path itself is preserved (`<workspace>/Credentials/` is
        // already deny-listed at the filesystem layer, so any path the
        // agent could surface here is non-sensitive); only the agent-
        // authored free-form summary is redacted.
        let touchedCredsTool = Self.conversationTouchedCredentialsGatedTool(
            sessions[index].conversation
        )
        let safeSummary = touchedCredsTool
            ? "[REDACTED — session touched credentials-gated tool output]"
            : edit.summary
        // 2026-05-13 format change: observed edits are completed by
        // construction (the actual write already landed), so the
        // observed claim is born with `completedAt = Date()` so the
        // rendered markdown shows a real timestamp rather than
        // "(in progress)" for work that is, in fact, done. `task` is
        // populated from the back-compat `summary` slot since
        // `MultiSessionFileEdit` doesn't carry a separate task field —
        // the markdown renderer will surface whichever field has
        // content as the "Working on:" line.
        let observedClaim = SharedProgressTracker.Claim(
            path: edit.path,
            intent: "\(edit.intent) (observed)",
            task: safeSummary,
            summary: safeSummary,
            completedAt: Date()
        )
        let title = sessions[index].title
        let titleCap = 120
        let truncatedTitle = title.count <= titleCap
            ? title
            : String(title.prefix(titleCap)) + "…"
        Task {
            await tracker.update(sessionID: sessionID) { block in
                // Seed the title if the session block was created implicitly
                // (i.e. the agent didn't call `coord_announce_intent` first).
                // The default-block constructor in `SharedProgressTracker.update`
                // sets a generic "Untitled session" title; replace it with
                // the user-visible session title so the markdown reads
                // sensibly.
                if block.title == "Untitled session" || block.title.isEmpty {
                    block.title = truncatedTitle
                }
                // 2026-05-13 audit: merge the observed edit onto any
                // pre-existing announced claim for the same path rather
                // than appending a duplicate row.
                //
                // Pre-fix: an announced claim ({path: x, intent: "edit",
                // task: "fix bug"}) plus a later observed edit
                // ({path: x, intent: "edit (observed)"}) produced TWO
                // rows in the rendered `progress.md` for x — one
                // "in progress" (the announce) and one "(observed)"
                // (the dispatcher), which gave the user-facing renderer
                // a misleading "still in progress" line for a file
                // that's actually finished.
                //
                // Post-fix: if any prior claim exists for the same
                // path (regardless of intent), the observed edit
                // updates THAT claim's `completedAt` to now (if not
                // already set) and leaves its `task` / `summary`
                // intact. This is interpretation (b) the elite-coder
                // called out: "Updates the existing claim's
                // `completedAt`" preserves the announce's task string
                // and keeps the path's row singular.
                //
                // Only when there is no pre-existing claim at all do
                // we append the observed claim as a fresh row — that's
                // the "agent forgot to announce" path, where the
                // observed dispatcher creates the only record.
                if let existingIdx = block.files.firstIndex(where: { $0.path == observedClaim.path }) {
                    // Idempotent: first observed write wins on the
                    // timestamp, matching the same "no clobber on
                    // re-completion" semantics `markComplete` uses.
                    //
                    // `Claim.intent` and `Claim.path` are `let` on the
                    // tracker's value type, so we rebuild the Claim
                    // with the updated `intent` (carrying "(observed)"
                    // when the existing entry didn't already) and the
                    // resolved `completedAt`. We preserve `task` and
                    // `summary` from the existing claim — the
                    // announce's strings carry the user-facing
                    // description and shouldn't be clobbered by the
                    // observed-edit summary.
                    let existing = block.files[existingIdx]
                    let newCompleted = existing.completedAt ?? observedClaim.completedAt
                    let newIntent: String
                    if existing.intent.contains("(observed)") {
                        newIntent = existing.intent
                    } else {
                        newIntent = existing.intent + " (observed)"
                    }
                    block.files[existingIdx] = SharedProgressTracker.Claim(
                        path: existing.path,
                        intent: newIntent,
                        task: existing.task,
                        summary: existing.summary,
                        completedAt: newCompleted
                    )
                } else {
                    // No prior claim for this path — append the
                    // observed claim so the dispatcher is the sole
                    // record of the edit (agent never announced).
                    block.files.append(observedClaim)
                }
            }
        }
    }

    /// Update the progress binding shown on the card. The source enum
    /// records where the fraction came from (plan-phase, tool-count, or
    /// self-estimate) so the UI can render the underlying numbers.
    func updateProgress(sessionID: UUID, progress: MultiSessionProgress) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].progress = progress
        sessions[index].lastActivityAt = Date()
    }

    // MARK: - Private

    /// Common post-turn rollback path — writes the final conversation
    /// state back onto the session and (optionally) updates the status.
    /// `status == nil` means "leave the existing status" (used for the
    /// CancellationError path where `cancel(_:)` already set `.failed`).
    ///
    /// `generation` is the value of `taskGeneration` captured at task
    /// install time. We use it to reject stale writebacks: if a `cancel`
    /// + follow-up `sendMessage` has installed a successor task since
    /// this task spawned, the live counter has advanced past our captured
    /// value and this task's conversation snapshot is from a SUPERSEDED
    /// turn. Writing it back would clobber the successor task's in-flight
    /// streaming conversation (which is currently growing via
    /// `handleStreamingEvent`). The generation check mirrors the defer
    /// pattern at the bottom of the spawn Task — same key, same intent.
    ///
    /// BUG FIX (milestone-2 audit): without this guard, a cancelled
    /// turn's `applyTurnResult` could overwrite a successor turn's
    /// half-streamed conversation snapshot with stale content (and
    /// optionally a `.completed`/`.failed` status that the user would
    /// see flash on the card before the live turn finished).
    private func applyTurnResult(
        sessionID: UUID,
        conversation: Conversation,
        status: MultiSessionStatus?,
        generation: UInt64
    ) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        // Stale-writeback guard. If our captured `generation` no longer
        // matches the slot's live generation (or the slot was cleared),
        // a successor task owns this session — bail out without touching
        // the conversation / status. The defer at the bottom of the spawn
        // Task uses the same compare-and-set to leave the runningTasks
        // slot alone; this is the conversation-write equivalent.
        guard runningTaskGenerations[sessionID] == generation else {
            BiscuitsLog.assistant.debug(
                "MultiSessionManager.applyTurnResult: stale generation \(generation, privacy: .public) for session \(sessionID, privacy: .public) — skipping writeback"
            )
            return
        }
        sessions[index].conversation = conversation
        sessions[index].lastActivityAt = Date()
        if let status {
            sessions[index].status = status
        }

        // Phase D: end-of-turn finalization for the progress bar.
        // - `.completed` → snap fraction to 1.0 with a "Done" label so the
        //   card visibly reaches the end of the bar before the user dismisses
        //   it. We preserve the source enum so a future inspector can still
        //   tell what was driving the bar last.
        // - `.failed` (or nil for cancellation) → leave the fraction where
        //   it was. The status pill flipping to red is the user-facing signal;
        //   snapping the bar to 0 or 100% would lose information about how
        //   far the turn got.
        //
        // Tear down the per-second timer in either terminal case — there's
        // no more work to sample for, and a still-running timer would keep
        // calling `recomputeProgress` after the session entered a quiescent
        // state and burn a wakeup per second per zombie session.
        if status == .completed {
            let oldSource = sessions[index].progress.source
            let finished = MultiSessionProgress(
                fraction: 1.0,
                source: oldSource,
                label: "Done"
            )
            if sessions[index].progress != finished {
                sessions[index].progress = finished
            }
            // 2026-05-13: auto-mark any open file claims as completed so
            // the rendered `progress.md` doesn't show "(in progress)"
            // forever on sessions whose agents forgot to call
            // `coord_mark_complete`. Fire-and-forget Task because we're
            // on the main actor and the tracker is an actor.
            //
            // 2026-05-16 race fix: pre-2026-05-16 this called
            // `markAllClaimsComplete(sessionID:)` with no path filter, so
            // a claim deposited by the NEXT turn's `coord_announce_intent`
            // BETWEEN the turn flipping to `.completed` and the actor
            // hop landing the backfill could be marked complete the
            // instant it arrived — the agent's still-in-flight work
            // would show a bogus completion timestamp. Now we snapshot
            // the set of open paths on the actor FIRST, then ask the
            // actor to backfill only those exact paths. Any claim
            // landing after the snapshot is excluded, regardless of
            // FIFO order of subsequent calls.
            //
            // `.failed` sessions deliberately skip this — their open
            // claims really weren't completed.
            let tracker = progressTracker
            Task {
                let openPaths = await tracker.openClaimPaths(sessionID: sessionID)
                guard !openPaths.isEmpty else { return }
                let updated = await tracker.markAllClaimsComplete(
                    sessionID: sessionID,
                    onlyPaths: openPaths
                )
                if updated > 0 {
                    BiscuitsLog.assistant.debug(
                        "MultiSessionManager.applyTurnResult: backfilled \(updated, privacy: .public) open claim(s) for completed session \(sessionID, privacy: .public)"
                    )
                }
            }
        }
        if status == .completed || status == .failed {
            progressTimers[sessionID]?.cancel()
            progressTimers[sessionID] = nil
        }
    }

    // MARK: - Progress recomputation (Phase D)
    //
    // Drives the per-session progress bar shown on `SessionCardView`. The
    // recompute walks three potential sources in priority order and picks
    // the first one with data:
    //
    //   1. `vmState.shadowPlan` — when Plan Mode generated a phase plan for
    //      THIS session's current turn, use `(currentPhaseIndex + 1) /
    //      phaseCount`. The check on `shadowPlan.conversationID` keeps a plan
    //      that was generated for another session's turn from leaking onto
    //      this session's bar; that said, `vmState` is GLOBAL today, so two
    //      sessions in Plan Mode at once still share one slot — the most
    //      recent plan wins. Documented as a follow-up below.
    //
    //   2. (reserved) `TaskPlanner`-derived progress. `TaskPlanner` only
    //      exposes the parsed `ExecutionPlan` synchronously inside the
    //      autonomous loop's `PlanExecutionEngine`; it isn't an
    //      `ObservableObject` we can subscribe to from here without
    //      drilling into the engine for each session. Phase D punts on
    //      this and falls through to the tool-count source — the
    //      autonomous loop is the secondary surface for plans (Plan Mode
    //      is primary), and its progress is already reflected indirectly
    //      via `currentTurnToolCallCount`.
    //
    //   3. `service.currentTurnToolCallCount` — the count of tool calls
    //      fired this turn. Clamped to `[0.0, 0.95]` so the bar never
    //      claims 100% from tool-count alone: the turn might keep going
    //      after the cap is reached, and a "Done" snap from
    //      `applyTurnResult` is the only path that lands exactly at 1.0.
    //
    // The function is a no-op when `sessions[id]` is missing (e.g. a timer
    // tick fires after the session was dismissed) or when the recomputed
    // value would equal what's already in `progress` — avoiding the wakeup
    // storm `@Published` would otherwise cause on every model token / per-
    // second timer tick.

    /// Reason a recompute fired. Used for log output and (Future) metrics.
    /// Not visible outside the manager — purely a debug/telemetry helper.
    private enum ProgressRecomputeReason {
        case toolCount
        case contentDelta
        case planChange
        case timerTick
        case statusChange
    }

    /// Recompute and (maybe) write a session's progress.
    ///
    /// Idempotency guard: compares the freshly-computed `MultiSessionProgress`
    /// against the session's current progress and only writes if they differ.
    /// `@Published` would otherwise fan out a `objectWillChange` even when
    /// the value is bit-for-bit identical, which during streaming (one
    /// emission per token) is a measurable cost — anti-pattern #4 says no
    /// streaming-rate publisher echoes without throttling, and the
    /// equality check is our equivalent of throttling here.
    private func recomputeProgress(sessionID: UUID, reason: ProgressRecomputeReason) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        guard let service = services[sessionID] else { return }

        // Source 1: shadow plan. We check `vmState?.shadowPlan` and
        // `shadowPlan.conversationID` against this session's conversation
        // ID so a plan generated for the main chat (or another session)
        // does NOT bleed onto this session's bar. The plan's conversation
        // ID may be nil (placeholder plan from `makePlaceholderShadowPlan`
        // that hasn't been replaced yet); in that case we accept it only
        // when the conversation IDs match — a nil conversationID on a
        // generated plan would mean "no association" and shouldn't drive
        // an arbitrary session's bar.
        if let plan = service.vmState?.shadowPlan, !plan.phases.isEmpty,
           plan.conversationID == sessions[index].conversation.id {
            let total = plan.phases.count
            // `currentPhaseIndex` is 0-based and nil before the first tool
            // fires. Render as "Phase N of M" with N = index+1 (1-based) so
            // the user-facing label matches the smoke-test spec.
            let zeroBased = plan.currentPhaseIndex ?? 0
            let oneBased = min(max(zeroBased + 1, 1), total)
            let fraction = Double(oneBased) / Double(total)
            let newProgress = MultiSessionProgress(
                fraction: min(max(fraction, 0), 1),
                source: .planPhases(current: oneBased, total: total),
                label: "Phase \(oneBased) of \(total)"
            )
            if sessions[index].progress != newProgress {
                sessions[index].progress = newProgress
                BiscuitsLog.assistant.debug(
                    "MultiSessionManager.recomputeProgress(\(sessionID, privacy: .public)) source=planPhases reason=\(String(describing: reason), privacy: .public)"
                )
            }
            return
        }

        // Source 3 (after the punted source 2 — see file header for
        // rationale): tool-count source. The fraction is clamped to
        // `[0.0, 0.95]` so the bar never claims 100% from tool-count
        // alone; `applyTurnResult` is the only path that snaps to 1.0
        // when the turn completes successfully.
        let used = service.currentTurnToolCallCount
        let cap = max(service.maxLoopsPerSend, 1)
        let raw = Double(used) / Double(cap)
        let fraction = min(max(raw, 0), 0.95)
        let newProgress = MultiSessionProgress(
            fraction: fraction,
            source: .toolCount(used: used, cap: cap),
            label: "\(used) tool call\(used == 1 ? "" : "s") (cap \(cap))"
        )
        if sessions[index].progress != newProgress {
            sessions[index].progress = newProgress
            BiscuitsLog.assistant.debug(
                "MultiSessionManager.recomputeProgress(\(sessionID, privacy: .public)) source=toolCount reason=\(String(describing: reason), privacy: .public)"
            )
        }
    }

    /// Start the per-second progress timer for a session if one isn't
    /// already running. Idempotent — called from both `sendMessage` (when
    /// the status flips to `.running`) and the streaming/activity hooks
    /// (defensive — if the first `.contentDelta` arrives before the
    /// timer setup somehow). Cancelled by `applyTurnResult`, `cancel(_:)`,
    /// `dismiss(_:)`, and `cancelAllAndClear()`.
    private func startProgressTimerIfNeeded(sessionID: UUID) {
        if progressTimers[sessionID] != nil { return }
        progressTimers[sessionID] = Task<Void, Never> { @MainActor [weak self] in
            // 1 s cadence — the streaming and tool-call hooks already
            // catch the high-rate transitions; this timer is a safety
            // net for plan-phase advances captured outside our delta
            // path (e.g. `vmState.shadowPlan` overwritten by the
            // ShadowPlanGenerator's async task). Faster cadence would
            // be wasted; slower would let the bar stall visibly.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                guard let self else { return }
                // Only continue ticking while the session is alive and
                // running. If the status went terminal but the timer
                // wasn't cancelled in time, bail out here so the loop
                // doesn't continue to wakeup once per second forever.
                guard let index = self.sessions.firstIndex(where: { $0.id == sessionID }),
                      self.sessions[index].status == .running else {
                    return
                }
                self.recomputeProgress(sessionID: sessionID, reason: .timerTick)
            }
        }
    }

    // MARK: - Streaming event fan-in (Phase C, bug-hunter flag #7)
    //
    // The per-session `AssistantService` emits the same `StreamingEvent`
    // sequence the main chat service does — `.started` / `.contentDelta` /
    // `.toolCallReady` / `.metricsUpdate` / `.done` / `.retryProgress`. But
    // `ChatViewModel.handleStreamingEvent` is bound to the MAIN service
    // only (see ChatViewModel:337). Without these per-session handlers, the
    // grid card's snippet (sourced from the latest assistant message's
    // text) would stay empty until `applyTurnResult` writes the conversation
    // back at end-of-turn. That gives the user a several-second window
    // where the card shows the status pill turn green and the progress bar
    // climb but no actual output — exactly the symptom flagged in the
    // bug-hunter milestone-1 sweep.
    //
    // We mirror the same in-place mutation pattern `ChatViewModel` uses:
    // `.started` inserts an empty assistant placeholder with the matching
    // message ID, `.contentDelta` appends, `.toolCallReady` attaches the
    // tool call to the in-progress message. The card view re-reads the
    // session's `conversation.messages` to compute its snippet on every
    // body invocation, so this drives the live update for free.

    /// Apply a `StreamingEvent` from the per-session service into the
    /// corresponding session's conversation. No-op if the session was
    /// already removed (workspace switch, dismiss, etc.) between the event
    /// being scheduled on the main queue and the closure firing.
    private func handleStreamingEvent(sessionID: UUID, event: StreamingEvent) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        switch event {
        case .started(let id):
            if !sessions[index].conversation.messages.contains(where: { $0.id == id }) {
                sessions[index].conversation.messages.append(
                    AssistantMessage(id: id, role: .assistant, text: "")
                )
            }
            sessions[index].lastActivityAt = Date()
        case .contentDelta(let id, let delta):
            if let messageIndex = sessions[index].conversation.messages.firstIndex(where: { $0.id == id }) {
                sessions[index].conversation.messages[messageIndex].text += delta
            } else {
                // `.started` may not have been processed yet (non-streaming
                // path or main-queue scheduling). Insert a placeholder now
                // so the delta isn't silently dropped — same recovery the
                // main chat takes in `ChatViewModel.handleStreamingEvent`.
                BiscuitsLog.assistant.debug(
                    "MultiSessionManager: contentDelta for unknown message \(id, privacy: .public) in session \(sessionID, privacy: .public) — inserting placeholder"
                )
                sessions[index].conversation.messages.append(
                    AssistantMessage(id: id, role: .assistant, text: delta)
                )
            }
            sessions[index].lastActivityAt = Date()
            // Phase D: every assistant content delta is also a heartbeat
            // for the progress bar. The most common state change worth
            // recomputing here is "shadow plan was generated (or
            // overwritten) by the planner's async task" — by the time the
            // model has started streaming a reply, the plan is usually in
            // place. The recompute is idempotency-guarded so a no-op token
            // burst doesn't kick the bar.
            recomputeProgress(sessionID: sessionID, reason: .contentDelta)
        case .toolCallReady(let id, let call):
            if let messageIndex = sessions[index].conversation.messages.firstIndex(where: { $0.id == id }) {
                var calls = sessions[index].conversation.messages[messageIndex].toolCalls ?? []
                if !calls.contains(where: { $0.id == call.id }) {
                    calls.append(call)
                    sessions[index].conversation.messages[messageIndex].toolCalls = calls
                }
            } else {
                BiscuitsLog.assistant.debug(
                    "MultiSessionManager: toolCallReady for unknown message \(id, privacy: .public) in session \(sessionID, privacy: .public) — inserting placeholder"
                )
                sessions[index].conversation.messages.append(
                    AssistantMessage(id: id, role: .assistant, text: "", toolCalls: [call])
                )
            }
            sessions[index].lastActivityAt = Date()
            // Phase D: `.toolCallReady` fires when the model has finished
            // streaming a tool-use block. The per-session service hasn't
            // dispatched the tool yet (that happens in `AssistantService`'s
            // for-loop), so `currentTurnToolCallCount` isn't bumped yet —
            // but the shadow plan's `advanceShadowPlan(forToolCall:)` IS
            // about to fire. We recompute here to pick up the
            // soon-to-be-current phase as soon as the plan's pointer
            // advances. The tool-count subscription will fire separately
            // when the dispatch finishes.
            recomputeProgress(sessionID: sessionID, reason: .toolCount)
        case .metricsUpdate, .done, .retryProgress:
            // Metrics flow through their own `$streamingMetrics` channel on
            // the per-session service; the grid card doesn't render them
            // (the expanded/fullscreen view could, but Phase C scope keeps
            // the per-session metrics out of the card). `.done` is handled
            // implicitly — the message is already in place from the deltas.
            // Retry banner is a service-level concern; not surfaced on the
            // card in Phase C.
            break
        }
    }

    /// Apply a `currentActivity` change from the per-session service onto
    /// the session's `currentTaskLine` so the card's status row shows what
    /// the agent is doing right now. The service's `currentActivity` is
    /// the same string the main chat surfaces via the activity badge —
    /// e.g. "Running terminal_run", "Writing file.swift" — so reusing it
    /// keeps the multi-session view in step with the main view's vocabulary.
    private func handleActivityChange(sessionID: UUID, activity: String) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let trimmed = activity.trimmingCharacters(in: .whitespacesAndNewlines)
        let newLine: String? = trimmed.isEmpty ? nil : trimmed
        // Idempotency guard: avoid re-publishing the same value on every
        // `@Published` echo. Cuts out a chunk of SwiftUI invalidations on
        // long-running tools that emit a steady "still working" activity.
        if sessions[index].currentTaskLine != newLine {
            sessions[index].currentTaskLine = newLine
            sessions[index].lastActivityAt = Date()
        }
    }

    // MARK: - Test / coordinator hooks
    //
    // Internal so the AppCoordinator can spot-check that a per-session
    // service got wired correctly without exposing the service to UI code.

    /// Returns the per-session `AssistantService` if any. Used by the
    /// coordinator during setup; never by UI.
    func service(for sessionID: UUID) -> AssistantService? {
        services[sessionID]
    }

    /// Returns the per-session `AssistantToolRouter` if any. Same audience
    /// as `service(for:)`.
    func router(for sessionID: UUID) -> AssistantToolRouter? {
        routers[sessionID]
    }

    /// Number of sessions whose status is `.running`. Used by the cross-
    /// session concurrency cap (plan §2: "refuse to start a new run when
    /// ≥ N sessions are mid-loop"). Phase A defines the read; the cap
    /// enforcement lands in Phase B.
    var activeRunCount: Int {
        sessions.lazy.filter { $0.status == .running }.count
    }

    // MARK: - Credentials-gated taint detection (2026-05-13 audit)
    //
    // The shared `SharedProgressTracker` is a new persistent leak channel that
    // pre-existing redaction sinks (`ChatAutoSaver`, `ReplayStore`, FTS5,
    // `IngestionPipeline`, `ContextCompactor`, `SkillReflector`/`SkillEvolver`)
    // do NOT cover — they all consume the per-session `Conversation`, but the
    // tracker stores agent-authored free-form summaries that surface across
    // sessions via `coord_read_progress`. Without a cross-session redaction
    // step, Session A's credentials_read could leak through Session A's later
    // `coord_announce_intent` summary into Session B's system prompt.
    //
    // Predicate: any assistant tool call on the conversation whose name passes
    // `AssistantToolRouter.isCredentialsGatedTool`. Same surface as the
    // ChatAutoSaver/Replay/Memory redaction taxonomy — they all consult the
    // same predicate, so the multi-session pipeline now does too.

    /// `true` if the session's conversation contains any assistant tool call
    /// whose name is credentials-gated. Read by `reportFileEdit` and by
    /// `coordAnnounce` to redact summaries before they cross the session
    /// boundary.
    func sessionTouchedCredentialsGatedTool(_ sessionID: UUID) -> Bool {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return false }
        return Self.conversationTouchedCredentialsGatedTool(sessions[index].conversation)
    }

    private static func conversationTouchedCredentialsGatedTool(_ conversation: Conversation) -> Bool {
        for msg in conversation.messages {
            guard let calls = msg.toolCalls else { continue }
            for call in calls where AssistantToolRouter.isCredentialsGatedTool(call.name) {
                return true
            }
        }
        return false
    }

    /// Manager-mediated wrapper around `coord_announce_intent`'s tracker
    /// write. The provider routes its already-sanitized task/claim payload
    /// through here so the manager can apply the cross-session credentials-
    /// taint redaction in ONE place (the agent never writes to the tracker
    /// directly anymore). Returns the conflicts seen by other sessions for
    /// the announced paths, post-redaction.
    ///
    /// `redactedTask` and `claims` are expected to be already prompt-
    /// injection-sanitized + length-capped by the caller. This wrapper only
    /// applies the credentials-taint redaction.
    func coordAnnounceIntent(
        sessionID: UUID,
        task: String,
        claims: [SharedProgressTracker.Claim]
    ) async -> [(sessionID: UUID, title: String, path: String, intent: String)] {
        let touched = sessionTouchedCredentialsGatedTool(sessionID)
        let placeholder = "[REDACTED — session touched credentials-gated tool output]"
        let safeTask = touched ? placeholder : task
        let safeClaims: [SharedProgressTracker.Claim] = claims.map { claim in
            guard touched else { return claim }
            // Redact both `task` and `summary` because both are agent-
            // authored free-form strings that could carry credential
            // material echoed in-context. `path` + `intent` are
            // non-sensitive by construction (the filesystem layer
            // denies <workspace>/Credentials/ to non-credentials tool
            // paths). Preserve `completedAt` — a completion timestamp
            // is not credential-bearing data.
            return SharedProgressTracker.Claim(
                path: claim.path,
                intent: claim.intent,
                task: placeholder,
                summary: placeholder,
                completedAt: claim.completedAt
            )
        }

        let tracker = progressTracker
        // BUG FIX (2026-05-18 audit, MEDIUM-I): use the atomic
        // `announceAndScan` helper so write + conflict scan land in a
        // single actor entry. The prior separate-await pattern allowed
        // two simultaneous announces for the same path to each see the
        // other as a conflict (a false positive that defeats the
        // first-writer-wins semantic). The atomic call guarantees the
        // session that gets the actor first commits its claim outright,
        // and the second sees a real conflict against that committed
        // claim.
        let result = await tracker.announceAndScan(
            sessionID: sessionID,
            currentTask: safeTask,
            claims: safeClaims
        )

        var hits: [(sessionID: UUID, title: String, path: String, intent: String)] = []
        for path in result.announcedPaths {
            for blk in result.conflicts {
                if let claimMatch = blk.files.first(where: { $0.path == path }) {
                    hits.append((blk.sessionID, blk.title, path, claimMatch.intent))
                }
            }
        }
        return hits
    }

    /// Manager-mediated wrapper around `coord_mark_complete`'s tracker
    /// write. Symmetric with `coordAnnounceIntent` — `note` is the
    /// optional 1-line "what was finished" string from the agent; we
    /// apply the credentials-taint redaction here so the wrapper is the
    /// single cross-session sanitisation point.
    ///
    /// Returns `true` when the claim was found and marked, `false` when
    /// the path doesn't match any open claim in the session's block (so
    /// the calling tool can surface the right error to the agent).
    func coordMarkComplete(
        sessionID: UUID,
        path: String,
        note: String?
    ) async -> Bool {
        let touched = sessionTouchedCredentialsGatedTool(sessionID)
        let placeholder = "[REDACTED — session touched credentials-gated tool output]"
        // Redact the note channel: when the session has touched a
        // credentials-gated tool, the agent's free-form "what was
        // finished" note could echo sensitive material. The path
        // itself is non-sensitive (Credentials/ deny is enforced at
        // the filesystem layer), so it survives unredacted.
        let safeNote: String?
        if let note, !note.isEmpty {
            safeNote = touched ? placeholder : note
        } else {
            safeNote = nil
        }
        return await progressTracker.markComplete(
            sessionID: sessionID,
            path: path,
            note: safeNote
        )
    }
}

// MARK: - File-edit dispatcher (Phase C)
//
// Minimal indirection that lets the file-tool providers (`VMFilesApp`,
// `VMNotesApp`, `VMIDEApp`'s code-write tools, etc.) report a mutation to
// the live `MultiSessionManager` without those providers having to take a
// direct dependency on the manager. The static `manager` slot is set once
// by `AppCoordinator.init` after the manager is constructed; per-mutation
// callers ask the dispatcher to record an edit.
//
// Concurrency: `@MainActor` because both the writer (`VMFilesApp` is
// `@MainActor`-isolated) and the reader (`MultiSessionManager` is
// `@MainActor`-isolated) live on the main actor. Holding a reference to
// the manager inside a `@MainActor` enum is the smallest possible coupling
// — the alternative (passing the manager through every file-tool provider
// constructor) would touch every provider's init signature for a feature
// most users will never enable.
//
// Phase C only wires `VMFilesApp` through this dispatcher. Later phases
// can extend the call sites (notes_*, code_*, archive_*, etc.) without
// changing the dispatcher itself.
@MainActor
enum MultiSessionFileEditDispatcher {
    /// The live manager, set by `AppCoordinator.init` after construction.
    /// Weak so the dispatcher doesn't keep the manager alive past the
    /// coordinator's own ownership; in practice the manager outlives the
    /// app's interactive lifetime so the weak reference is just defensive
    /// hygiene against a future teardown-on-quit path.
    static weak var manager: MultiSessionManager?

    /// Record a workspace mutation against the currently-executing multi-
    /// session task. No-op when:
    ///   - multi-session mode is off (the `currentSessionID` task-local
    ///     is nil, which is the normal main-chat flow); or
    ///   - the dispatcher's `manager` slot hasn't been set yet (early
    ///     bootstrap, before `AppCoordinator.init` finishes); or
    ///   - the session is no longer in the grid (dismissed mid-task).
    ///
    /// Caller responsibility: `path` should be the workspace path the agent
    /// asked to mutate, NOT the resolved host disk path. `intent` is one of
    /// "create" / "edit" / "delete" / "move" / "mkdir". `summary` is a
    /// short, human-readable description (kept under 240 chars by upstream
    /// caps).
    static func record(path: String, intent: String, summary: String) {
        guard let manager,
              let sessionID = MultiSessionContext.currentSessionID else { return }
        let edit = MultiSessionFileEdit(
            path: path,
            intent: intent,
            summary: summary
        )
        manager.reportFileEdit(sessionID: sessionID, edit: edit)
    }
}
