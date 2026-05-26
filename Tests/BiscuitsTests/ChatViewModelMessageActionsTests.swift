import XCTest
@testable import Biscuits

@MainActor
final class ChatViewModelMessageActionsTests: XCTestCase {
    private var tempDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var conversationStore: ConversationStore!
    private var viewModel: ChatViewModel!
    private var multiSessionManager: MultiSessionManager!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        settingsStore = BiscuitsSettingsStore(baseDirectory: tempDir)
        conversationStore = ConversationStore(
            base: tempDir.appendingPathComponent("Conversations", isDirectory: true)
        )

        let tracker = SharedProgressTracker(workspaceRoot: tempDir)
        let store = settingsStore!
        multiSessionManager = MultiSessionManager(
            settingsStore: store,
            progressTracker: tracker,
            makeRouter: { AssistantToolRouter(settingsStore: store) },
            makeService: { router in AssistantService(settingsStore: store, toolRouter: router) }
        )

        viewModel = ChatViewModel(
            settingsStore: settingsStore,
            conversationStore: conversationStore,
            goalStack: GoalStack(),
            multiSessionManager: multiSessionManager
        )
    }

    override func tearDown() async throws {
        viewModel = nil
        multiSessionManager = nil
        conversationStore = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    func testEditPromptLoadsTextAndSlicesConversationBeforeUserMessage() {
        let firstUser = AssistantMessage(role: .user, text: "first")
        let firstAssistant = AssistantMessage(role: .assistant, text: "answer")
        let secondUser = AssistantMessage(role: .user, text: "revise this")
        let secondAssistant = AssistantMessage(role: .assistant, text: "old answer")
        let conversation = Conversation(
            id: UUID(),
            title: "Edit",
            messages: [firstUser, firstAssistant, secondUser, secondAssistant]
        )
        viewModel.activeConversation = conversation
        viewModel.conversations = [conversation]

        viewModel.editPrompt(from: secondUser.id)

        XCTAssertEqual(viewModel.inputText, "revise this")
        XCTAssertEqual(viewModel.activeConversation?.messages, [firstUser, firstAssistant])
        XCTAssertEqual(viewModel.conversations.first?.messages, [firstUser, firstAssistant])
        XCTAssertNil(viewModel.errorMessage)
    }

    func testEditPromptNoopsForNonUserMessageID() {
        let user = AssistantMessage(role: .user, text: "prompt")
        let assistant = AssistantMessage(role: .assistant, text: "answer")
        let conversation = Conversation(messages: [user, assistant])
        viewModel.activeConversation = conversation
        viewModel.conversations = [conversation]
        viewModel.inputText = "draft"

        viewModel.editPrompt(from: assistant.id)

        XCTAssertEqual(viewModel.inputText, "draft")
        XCTAssertEqual(viewModel.activeConversation?.messages, [user, assistant])
        XCTAssertNil(viewModel.errorMessage)
    }

    func testEditPromptBlockedWhileProcessing() {
        let user = AssistantMessage(role: .user, text: "prompt")
        let conversation = Conversation(messages: [user])
        viewModel.activeConversation = conversation
        viewModel.conversations = [conversation]
        viewModel.isProcessing = true

        viewModel.editPrompt(from: user.id)

        XCTAssertEqual(viewModel.inputText, "")
        XCTAssertEqual(viewModel.activeConversation?.messages, [user])
        XCTAssertEqual(viewModel.errorMessage, "Wait for the current response to finish before editing.")
    }

    func testRegenerateBlockedWhileProcessingWithoutMutatingConversation() {
        let user = AssistantMessage(role: .user, text: "prompt")
        let assistant = AssistantMessage(role: .assistant, text: "answer")
        let conversation = Conversation(messages: [user, assistant])
        viewModel.activeConversation = conversation
        viewModel.conversations = [conversation]
        viewModel.isProcessing = true

        viewModel.regenerate(from: assistant.id)

        XCTAssertEqual(viewModel.inputText, "")
        XCTAssertEqual(viewModel.activeConversation?.messages, [user, assistant])
        XCTAssertEqual(viewModel.errorMessage, "Wait for the current response to finish before regenerating.")
    }

    func testMessageActionsAreBlockedInMultiSessionMode() {
        let user = AssistantMessage(role: .user, text: "prompt")
        let assistant = AssistantMessage(role: .assistant, text: "answer")
        let conversation = Conversation(messages: [user, assistant])
        viewModel.activeConversation = conversation
        viewModel.conversations = [conversation]
        multiSessionManager.isEnabled = true

        viewModel.editPrompt(from: user.id)
        XCTAssertEqual(viewModel.errorMessage, "Use the session's fullscreen message actions in Multi-Session Mode.")

        viewModel.errorMessage = nil
        viewModel.regenerate(from: assistant.id)
        XCTAssertEqual(viewModel.errorMessage, "Use the session's fullscreen message actions in Multi-Session Mode.")
        XCTAssertEqual(viewModel.activeConversation?.messages, [user, assistant])
    }
}
