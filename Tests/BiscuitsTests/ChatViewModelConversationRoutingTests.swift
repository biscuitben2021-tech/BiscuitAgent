import XCTest
import Combine
@testable import Biscuits

/// Regression tests for the "streaming response follows the sidebar
/// selection" bug.
///
/// Scenario:
///   1. User starts a task in conversation A.
///   2. Before the agent finishes, user switches to conversation B.
///   3. Streaming events from the still-running A-run fire.
///
/// Expected:
///   - Tokens land in conversation A (the one that started the run), NOT in
///     whichever conversation the user has currently selected.
///   - Switching back to A reveals every token streamed while the user was
///     away (hydration from the off-screen mirror in `selectConversation`).
///
/// Prior behavior: `ChatViewModel.handleStreamingEvent` read and mutated
/// `self.activeConversation` unconditionally, so selecting B mid-stream
/// caused every subsequent `.contentDelta` / `.toolCallReady` event to
/// append to B. The fix pins the run to `runningConversationID` and routes
/// mutations via a by-ID lookup through the off-screen `runningConversation`
/// mirror.
@MainActor
final class ChatViewModelConversationRoutingTests: XCTestCase {

    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var conversationStore: ConversationStore!
    private var viewModel: ChatViewModel!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)

        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        // Fresh ConversationStore rooted in the temp dir so tests don't
        // collide with the real user data directory.
        conversationStore = ConversationStore(
            base: tempDir.appendingPathComponent("Conversations", isDirectory: true)
        )
        // Multi-Session Mode is hidden / off in Phase A but the chat view-model
        // requires the manager as a dependency. Build a minimal stub against
        // the test's temp directory so the tracker has somewhere to write
        // if anyone ever fires a session from a future test.
        let tracker = SharedProgressTracker(workspaceRoot: tempDir)
        let stubSettings = settingsStore!
        let multiSession = MultiSessionManager(
            settingsStore: stubSettings,
            progressTracker: tracker,
            makeRouter: { AssistantToolRouter(settingsStore: stubSettings) },
            makeService: { router in
                AssistantService(settingsStore: stubSettings, toolRouter: router)
            }
        )
        viewModel = ChatViewModel(
            settingsStore: settingsStore,
            conversationStore: conversationStore,
            goalStack: GoalStack(),
            multiSessionManager: multiSession
        )
    }

    override func tearDown() async throws {
        viewModel = nil
        conversationStore = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    /// The streaming-event subscription in `ChatViewModel.init` uses
    /// `.receive(on: RunLoop.main)` — events are queued on the main runloop
    /// rather than dispatched synchronously. In a unit-test context we need
    /// to drain the runloop after each send so the sink fires before we
    /// assert.
    private func drainRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// Core regression test: start a run in A, flip `activeConversation` to
    /// B, inject streaming events — the events must land in A, not B.
    func testStreamingEventsRouteToRunningConversationAfterTabSwitch() {
        // Build two distinct conversations. `streamingMessageID` is the id
        // the run emits via `.started`; we keep it stable so subsequent
        // `.contentDelta` events target it.
        let convA = Conversation(id: UUID(), title: "Chat A")
        let convB = Conversation(id: UUID(), title: "Chat B")
        let streamingMessageID = UUID()

        // Seed the viewmodel as if the user had been chatting in A. Simulate
        // `send()` having fired by:
        //   - setting activeConversation to A
        //   - pinning the run to A's id (what `send()` does before spawning
        //     the Task in production).
        viewModel.activeConversation = convA
        viewModel.runningConversationID = convA.id
        viewModel.runningConversation = convA

        // Fire the `.started` event that the real AssistantService would
        // emit via `streamingEvents` at the start of a model response.
        viewModel.assistantService.streamingEvents
            .send(.started(messageID: streamingMessageID))
        drainRunLoop()

        XCTAssertEqual(viewModel.activeConversation?.messages.count, 1,
                       "placeholder message for the streaming response should land in A")
        XCTAssertEqual(viewModel.activeConversation?.messages.first?.id, streamingMessageID,
                       "placeholder should have the streaming message id")

        // User switches to conversation B via the sidebar. The run is still
        // in flight — `runningConversationID` stays pinned to A.
        viewModel.selectConversation(convB)
        XCTAssertEqual(viewModel.activeConversation?.id, convB.id,
                       "user is now viewing B")
        XCTAssertEqual(viewModel.runningConversationID, convA.id,
                       "the run is still pinned to A while we're viewing B")

        // Streaming token fires while the user is viewing B. The PRIOR bug:
        // this appended to whatever `activeConversation` was right now —
        // i.e., B. With the fix: it must accumulate in A's mirror only.
        viewModel.assistantService.streamingEvents
            .send(.contentDelta(messageID: streamingMessageID, delta: "hello"))
        drainRunLoop()

        // Conversation B must be untouched. This is the key assertion —
        // the bug's smoking gun was tokens from A leaking into B.
        let bNow = viewModel.activeConversation
        XCTAssertEqual(bNow?.id, convB.id, "active conversation is still B")
        XCTAssertTrue(bNow?.messages.isEmpty == true,
                      "B must NOT have received the streaming delta — got \(bNow?.messages ?? [])")

        // Another token arrives while the user is still away.
        viewModel.assistantService.streamingEvents
            .send(.contentDelta(messageID: streamingMessageID, delta: " world"))
        drainRunLoop()

        // B is still clean.
        XCTAssertTrue(viewModel.activeConversation?.messages.isEmpty == true,
                      "B must still be clean after a second delta")

        // Switch back to A. The mirror must replay the accumulated state
        // so the user sees every token streamed while they were away.
        viewModel.selectConversation(convA)
        XCTAssertEqual(viewModel.activeConversation?.id, convA.id)
        XCTAssertEqual(viewModel.activeConversation?.messages.count, 1,
                       "A should have exactly the one streaming message")
        XCTAssertEqual(viewModel.activeConversation?.messages.first?.id, streamingMessageID)
        XCTAssertEqual(viewModel.activeConversation?.messages.first?.text, "hello world",
                       "A should have accumulated every delta streamed while the user was on B")
    }

    /// Streaming events while the user is on an unrelated conversation must
    /// never land on it even when the streaming message id doesn't match any
    /// known message (the "placeholder insertion" branch of `handleStreamingEvent`).
    func testUnseededContentDeltaDoesNotLeakIntoUnrelatedActiveConversation() {
        let convA = Conversation(id: UUID(), title: "Chat A")
        let convB = Conversation(id: UUID(), title: "Chat B")
        let orphanMessageID = UUID()

        // User started the run in A, then switched to B. No `.started`
        // event fires first — simulate the race where `.contentDelta`
        // arrives before the placeholder was inserted.
        viewModel.runningConversationID = convA.id
        viewModel.runningConversation = convA
        viewModel.activeConversation = convB

        viewModel.assistantService.streamingEvents
            .send(.contentDelta(messageID: orphanMessageID, delta: "leaked?"))
        drainRunLoop()

        // B must be untouched. The placeholder must be inserted into A's
        // mirror, not into whatever conversation happens to be selected.
        XCTAssertEqual(viewModel.activeConversation?.id, convB.id)
        XCTAssertTrue(viewModel.activeConversation?.messages.isEmpty == true,
                      "B must NOT have a placeholder for A's streaming delta")

        // Hydrate by switching back to A. The orphan delta should have
        // landed in A's mirror with a placeholder.
        viewModel.selectConversation(convA)
        XCTAssertEqual(viewModel.activeConversation?.messages.count, 1,
                       "A should have the auto-inserted placeholder for the orphan delta")
        XCTAssertEqual(viewModel.activeConversation?.messages.first?.id, orphanMessageID)
        XCTAssertEqual(viewModel.activeConversation?.messages.first?.text, "leaked?")
    }

    /// Guard against a second flavor of the bug: tool-call ready events
    /// (the tool bubble appearing inline with the streamed text) must
    /// follow the same routing rule as text deltas.
    func testToolCallReadyRoutesToRunningConversationAfterTabSwitch() {
        let convA = Conversation(id: UUID(), title: "Chat A")
        let convB = Conversation(id: UUID(), title: "Chat B")
        let streamingMessageID = UUID()

        viewModel.activeConversation = convA
        viewModel.runningConversationID = convA.id
        viewModel.runningConversation = convA

        viewModel.assistantService.streamingEvents
            .send(.started(messageID: streamingMessageID))
        drainRunLoop()

        // Switch away.
        viewModel.selectConversation(convB)

        // Tool call streams in while the user is on B.
        let call = ToolCall(name: "terminal_run", arguments: ["command": .string("ls")])
        viewModel.assistantService.streamingEvents
            .send(.toolCallReady(messageID: streamingMessageID, call: call))
        drainRunLoop()

        // B must not have acquired the tool call.
        XCTAssertTrue(viewModel.activeConversation?.messages.isEmpty == true,
                      "tool call must not leak into B")

        // Switch back — A's message should now have the tool call attached.
        viewModel.selectConversation(convA)
        let msg = viewModel.activeConversation?.messages.first(where: { $0.id == streamingMessageID })
        XCTAssertNotNil(msg, "streaming placeholder should be present in A")
        XCTAssertEqual(msg?.toolCalls?.count, 1, "tool call should be attached to A's message")
        XCTAssertEqual(msg?.toolCalls?.first?.name, "terminal_run")
    }

    /// When no run is in flight (`runningConversationID == nil`) streaming
    /// events should be no-ops — they must not accidentally mutate the
    /// currently-selected conversation just because one happens to exist.
    func testStreamingEventsAreDroppedWhenNoRunIsInFlight() {
        let convA = Conversation(id: UUID(), title: "Chat A")
        let orphanMessageID = UUID()

        viewModel.activeConversation = convA
        viewModel.runningConversationID = nil
        viewModel.runningConversation = nil

        viewModel.assistantService.streamingEvents
            .send(.contentDelta(messageID: orphanMessageID, delta: "ghost"))
        drainRunLoop()

        XCTAssertTrue(viewModel.activeConversation?.messages.isEmpty == true,
                      "streaming events with no active run must NOT mutate the UI")
    }
}
