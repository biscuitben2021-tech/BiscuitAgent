import XCTest
import Combine
@testable import Biscuits

/// Tests for the streaming-text throttle wired in `ChatViewModel.init`.
///
/// Background (the project guardrails UI anti-pattern #4): `AssistantService.streamingText`
/// is reassigned on every SSE chunk — ~30-40 Hz on a fast provider.
/// Forwarding it verbatim into `ChatViewModel.$streamingText` would
/// fire `objectWillChange` at that same rate and every observing view
/// (chat header, status pill, autonomy badge) would re-invalidate per
/// chunk. The fix throttles to 100 ms with `.latest: true`.
///
/// We exercise the contract by writing a tight burst of fake stream
/// updates to `AssistantService.streamingText`, draining the runloop,
/// and asserting that:
///   1. The last value lands in `chatVM.streamingText` (the `latest`
///      semantic holds — no dropped tail).
///   2. The chat-VM did NOT fire its `objectWillChange` for every
///      single source update (the throttle clamped the publisher).
@MainActor
final class ChatViewModelStreamingThrottleTests: XCTestCase {

    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var conversationStore: ConversationStore!
    private var viewModel: ChatViewModel!
    private var cancellables: Set<AnyCancellable>!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)

        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        conversationStore = ConversationStore(
            base: tempDir.appendingPathComponent("Conversations", isDirectory: true)
        )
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
        cancellables = []
    }

    override func tearDown() async throws {
        cancellables = nil
        viewModel = nil
        conversationStore = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    /// Burst of rapid `streamingText` updates must collapse into at
    /// most a handful of `chatVM.$streamingText` deliveries because of
    /// the 100ms throttle.
    func testStreamingTextThrottleCollapsesRapidUpdates() async throws {
        let service = viewModel.assistantService

        // Count how many `streamingText` values the chat VM forwards.
        var forwarded: [String] = []
        viewModel.$streamingText
            .dropFirst() // skip the initial "" value
            .sink { forwarded.append($0) }
            .store(in: &cancellables)

        // Fire 20 rapid updates to the source. With no throttle these
        // would all be forwarded. With the 100ms throttle on the
        // `.latest: true` scheduler, far fewer reach the VM.
        for i in 1...20 {
            service.streamingText = "chunk-\(i)"
        }

        // Drain the main runloop for ~250ms so the throttle's emission
        // windows fire. The throttle is on RunLoop.main with 100ms;
        // 250ms gives at least one or two emission points.
        let drainExpectation = expectation(description: "drain main runloop")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            drainExpectation.fulfill()
        }
        await fulfillment(of: [drainExpectation], timeout: 1.0)

        // The throttle is bounded by 100ms with `.latest: true`. Over
        // 250ms wall-clock, a contiguous burst should collapse to at
        // most 3 emissions (typically 1-2). 20 raw updates collapsing
        // to <= 5 is plenty of headroom against scheduler jitter and
        // still proves the throttle is operative.
        XCTAssertLessThanOrEqual(forwarded.count, 5,
            "throttle must collapse 20 rapid updates; observed \(forwarded.count) forwarded values")
        XCTAssertGreaterThanOrEqual(forwarded.count, 1,
            "throttle's `.latest: true` must eventually emit at least one value")

        // Whatever the throttle did emit, the final emission must be
        // the latest source value (the `.latest: true` semantic).
        XCTAssertEqual(forwarded.last, "chunk-20",
            "the throttle's last emission must be the most recent source value")
    }

    /// Sanity: streamingMetrics is throttled with the same parameters.
    /// A rapid burst on the source publisher must NOT result in 20
    /// downstream deliveries.
    func testStreamingMetricsThrottleCollapsesRapidUpdates() async throws {
        let service = viewModel.assistantService
        var deliveries = 0
        viewModel.$streamingMetrics
            .dropFirst() // skip initial nil
            .sink { _ in deliveries += 1 }
            .store(in: &cancellables)

        for i in 1...20 {
            var m = StreamingMetrics()
            m.outputTokens = i
            service.streamingMetrics = m
        }

        let drainExpectation = expectation(description: "drain main runloop")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            drainExpectation.fulfill()
        }
        await fulfillment(of: [drainExpectation], timeout: 1.0)

        XCTAssertLessThanOrEqual(deliveries, 5,
            "metrics throttle must collapse 20 rapid updates; observed \(deliveries)")
    }
}
