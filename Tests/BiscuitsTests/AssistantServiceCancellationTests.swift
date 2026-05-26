import XCTest
@testable import Biscuits

@MainActor
final class AssistantServiceCancellationTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        HangingModelURLProtocol.reset()
    }

    override func tearDown() async throws {
        HangingModelURLProtocol.reset()
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try await super.tearDown()
    }

    func testAutonomousCancelInterruptsInFlightAssistantSend() async throws {
        let requestStarted = expectation(description: "model request started")
        let requestStopped = expectation(description: "model request cancelled")
        let loopReturned = expectation(description: "autonomous loop returned")

        HangingModelURLProtocol.onStart = {
            requestStarted.fulfill()
        }
        HangingModelURLProtocol.onStop = {
            requestStopped.fulfill()
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingModelURLProtocol.self]
        let session = URLSession(configuration: configuration)

        let settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        settingsStore.settings.modelProvider = .openAI
        settingsStore.settings.apiKey = "sk-test"
        settingsStore.settings.modelName = "gpt-4o-mini"
        settingsStore.settings.apiBaseURL = "https://unit.test"
        settingsStore.settings.streamingEnabled = false
        settingsStore.settings.selfCritiqueMode = .off
        settingsStore.settings.verificationStrictness = .off
        settingsStore.settings.longRunningNotificationsEnabled = false

        let router = AssistantToolRouter(settingsStore: settingsStore)
        let assistant = AssistantService(settingsStore: settingsStore, toolRouter: router, session: session)
        let loop = AutonomousAgentLoop(
            assistantService: assistant,
            settingsStore: settingsStore,
            critiqueService: SelfCritiqueService(settingsStore: settingsStore, session: session),
            goalStack: GoalStack()
        )
        let task = Task { @MainActor in
            var conversation = Conversation()
            await loop.start(
                goals: ["wait for the model"],
                overallGoal: "wait for the model",
                conversation: &conversation
            )
            loopReturned.fulfill()
        }

        await fulfillment(of: [requestStarted], timeout: 2.0)
        let cancelledAt = Date()
        loop.cancel()

        await fulfillment(of: [requestStopped, loopReturned], timeout: 2.0)
        XCTAssertLessThan(
            Date().timeIntervalSince(cancelledAt),
            1.0,
            "cancelling an autonomous run should interrupt the in-flight AssistantService.send call"
        )
        XCTAssertEqual(loop.state, .idle)
        XCTAssertEqual(loop.tasks.first?.status, .skipped)

        task.cancel()
    }
}

private final class HangingModelURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var didStart = false
    private static var didStop = false

    static var onStart: (() -> Void)?
    static var onStop: (() -> Void)?

    static func reset() {
        lock.lock()
        didStart = false
        didStop = false
        onStart = nil
        onStop = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "unit.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let callback: (() -> Void)?
        Self.lock.lock()
        if Self.didStart {
            callback = nil
        } else {
            Self.didStart = true
            callback = Self.onStart
        }
        Self.lock.unlock()
        callback?()
    }

    override func stopLoading() {
        let callback: (() -> Void)?
        Self.lock.lock()
        if Self.didStop {
            callback = nil
        } else {
            Self.didStop = true
            callback = Self.onStop
        }
        Self.lock.unlock()
        callback?()
        client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
    }
}
