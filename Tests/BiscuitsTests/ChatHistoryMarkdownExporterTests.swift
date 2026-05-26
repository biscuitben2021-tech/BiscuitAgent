import XCTest
@testable import Biscuits

/// Tests for `ChatHistoryMarkdownExporter`. Covers the pure rendering
/// (frontmatter + role headings), slug generation, debounced scheduling,
/// and dual-copy file layout (plaintext in Documents/ChatHistory/, AES-GCM
/// sealed binary in Credentials/ChatHistory/).
///
/// Every test uses a fresh temp directory for the workspace so the real
/// user's `~/Library` is never touched.
@MainActor
final class ChatHistoryMarkdownExporterTests: XCTestCase {

    private var tempDir: URL!
    private var workspace: WorkspaceHandle!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir,
                                                withIntermediateDirectories: true)
        // Build the workspace layout the provisioner normally would; the
        // exporter creates missing subdirs lazily on first write but we
        // pre-create the root so `_fromProvisionedRoot`'s canonicalisation
        // step has something real to resolve.
        workspace = WorkspaceHandle._fromProvisionedRoot(tempDir)
    }

    override func tearDown() async throws {
        workspace = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - render()

    func testRenderIncludesFrontmatterAndRoleSections() {
        let conv = Conversation(
            id: UUID(),
            title: "Debug session",
            messages: [
                AssistantMessage(role: .user, text: "why is this broken?"),
                AssistantMessage(role: .assistant, text: "because the tests don't exist yet"),
            ]
        )
        let md = ChatHistoryMarkdownExporter.render(conv)
        // Frontmatter block — open and close lines, id, title, messageCount.
        XCTAssertTrue(md.hasPrefix("---\n"), "must open with frontmatter: \(md.prefix(80))")
        XCTAssertTrue(md.contains("id: \(conv.id.uuidString)"))
        XCTAssertTrue(md.contains("title: Debug session"))
        XCTAssertTrue(md.contains("messageCount: 2"))
        // Role headings — the documented convention that tools agree on.
        XCTAssertTrue(md.contains("## User"))
        XCTAssertTrue(md.contains("## Assistant"))
        // Body content preserved verbatim.
        XCTAssertTrue(md.contains("why is this broken?"))
        XCTAssertTrue(md.contains("because the tests don't exist yet"))
    }

    func testRenderScrubsToolArgumentsAndResultsThroughRedactor() {
        let rawToken = "sk-proj-abcdefghijklmnopqrstuvwxyz123456"
        let conv = Conversation(
            id: UUID(),
            title: "Scrub me",
            messages: [
                AssistantMessage(
                    role: .assistant,
                    text: "Calling the API.",
                    toolCalls: [
                        ToolCall(
                            id: "fetch-call",
                            name: "web_fetch",
                            arguments: [
                                "url": .string("https://user:pass@example.com?api_key=\(rawToken)"),
                                "headers": .object([
                                    "Authorization": .string("Bearer \(rawToken)")
                                ])
                            ]
                        )
                    ]
                ),
                AssistantMessage(
                    role: .tool,
                    text: "",
                    toolResult: ToolResultPayload(
                        toolCallID: "fetch-call",
                        content: "Authorization: Bearer \(rawToken)"
                    )
                )
            ]
        )

        let md = ChatHistoryMarkdownExporter.render(conv)

        XCTAssertFalse(md.contains(rawToken))
        XCTAssertFalse(md.contains("user:pass@"))
        XCTAssertTrue(md.contains("[REDACTED"))
    }

    // MARK: - slug()

    func testSlugIsFilesystemSafe() {
        let conv = Conversation(
            id: UUID(),
            title: "Slash/Colon:Dot.Quote\"Query?",
            messages: [AssistantMessage(role: .user, text: "x")]
        )
        let slug = ChatHistoryMarkdownExporter.slug(for: conv)
        // Filesystem-hostile characters must not appear in the slug. The
        // 8-char id suffix is always appended after a hyphen, so the slug
        // also has a stable shape we can check.
        let forbidden: [Character] = ["/", "\\", ":", "?", "\"", "<", ">", "|", "*"]
        for ch in forbidden {
            XCTAssertFalse(slug.contains(ch),
                           "slug contains filesystem-hostile character '\(ch)': \(slug)")
        }
        XCTAssertTrue(slug.contains("-"), "slug must carry the id suffix")
        XCTAssertFalse(slug.isEmpty)
    }

    func testSlugFallsBackWhenTitleIsEmpty() {
        let conv = Conversation(id: UUID(), title: "", messages: [])
        let slug = ChatHistoryMarkdownExporter.slug(for: conv)
        XCTAssertTrue(slug.contains("conversation"),
                      "empty title must fall back to 'conversation' slug, got: \(slug)")
    }

    // MARK: - Debounce

    func testScheduleWriteDebouncesMultipleRapidCalls() async throws {
        // Fire five scheduleWrite calls back-to-back with the SAME
        // conversation id. The debounce (500 ms trailing) must collapse
        // them into a single write. We observe this by counting the
        // `.md` files in Documents/ChatHistory/ after the window closes.
        let exporter = ChatHistoryMarkdownExporter(
            workspace: workspace,
            credentialsLock: nil
        )
        let conv = Conversation(
            id: UUID(),
            title: "Debounce test",
            messages: [AssistantMessage(role: .user, text: "one")]
        )
        // scheduleWrite is `private`; we exercise it through the public
        // delegate entry point that forwards to it.
        let fakeService = makeStubAssistantService()
        for _ in 0..<5 {
            exporter.assistantService(fakeService, conversationDidChange: conv)
        }

        // Wait ≥ debounce + render + write. 1.5 s is comfortable.
        try await Task.sleep(nanoseconds: 2_000_000_000)

        let docsChatHistory = tempDir
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("ChatHistory", isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: docsChatHistory, includingPropertiesForKeys: nil
        )) ?? []
        let mdFiles = contents.filter { $0.pathExtension == "md" }
        XCTAssertEqual(mdFiles.count, 1,
                       "debounce must collapse 5 rapid calls into 1 write; got \(mdFiles.count)")
    }

    // MARK: - Dual copy: Documents plaintext, Credentials sealed

    func testDualCopyDocumentsIsPlainTextAndCredentialsIsSealed() async throws {
        let exporter = ChatHistoryMarkdownExporter(
            workspace: workspace,
            credentialsLock: nil
        )
        let conv = Conversation(
            id: UUID(),
            title: "DualCopy",
            messages: [
                AssistantMessage(role: .user, text: "hello"),
                AssistantMessage(role: .assistant, text: "world"),
            ]
        )
        let fakeService = makeStubAssistantService()
        exporter.assistantService(fakeService, conversationDidChange: conv)

        let slug = ChatHistoryMarkdownExporter.slug(for: conv)

        // Documents copy — plaintext Markdown, starts with the frontmatter.
        let docURL = tempDir
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("ChatHistory", isDirectory: true)
            .appendingPathComponent("\(slug).md")
        try await waitForFile(at: docURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: docURL.path),
                      "plaintext Documents copy missing at \(docURL.path)")
        let docText = try String(contentsOf: docURL, encoding: .utf8)
        XCTAssertTrue(docText.hasPrefix("---\n"),
                      "Documents copy must be plaintext Markdown (frontmatter at top)")
        XCTAssertTrue(docText.contains("hello"))

        // Credentials copy — AES-GCM sealed bytes. We don't know the
        // master key here, but we can assert it's NOT the plaintext
        // markdown. Either it's binary (not decodable as UTF-8 text that
        // starts with `---`) or, if it somehow did decode, the frontmatter
        // would not be present.
        let encURL = tempDir
            .appendingPathComponent("Credentials", isDirectory: true)
            .appendingPathComponent("ChatHistory", isDirectory: true)
            .appendingPathComponent("\(slug).md.enc")
        try await waitForFile(at: encURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: encURL.path),
                      "encrypted Credentials copy missing at \(encURL.path)")
        let encBytes = try Data(contentsOf: encURL)
        XCTAssertGreaterThan(encBytes.count, 0, "encrypted file must be non-empty")
        // If the bytes happen to decode as UTF-8 (vanishingly unlikely for
        // AES-GCM ciphertext), they must NOT contain the plaintext body.
        if let asText = String(data: encBytes, encoding: .utf8) {
            XCTAssertFalse(asText.hasPrefix("---\n"),
                           "Credentials copy must not be plaintext Markdown")
            XCTAssertFalse(asText.contains("hello"),
                           "Credentials copy must not expose plaintext body")
        }
    }

    func testPrivateConversationsDoNotWriteDocumentsOrCredentialsCopies() async throws {
        let exporter = ChatHistoryMarkdownExporter(
            workspace: workspace,
            credentialsLock: nil
        )
        let fakeService = makeStubAssistantService()

        for privacy in [ConversationPrivacy.ephemeral, .incognito] {
            let conv = Conversation(
                id: UUID(),
                title: "\(privacy.displayName) secret",
                messages: [AssistantMessage(role: .user, text: "do not persist")],
                privacy: privacy
            )
            exporter.assistantService(fakeService, conversationDidChange: conv)
        }

        let registryPrivateID = UUID()
        PrivacyRegistry.shared.register(registryPrivateID, privacy: .incognito)
        defer { PrivacyRegistry.shared.unregister(registryPrivateID) }
        exporter.assistantService(fakeService, conversationDidChange: Conversation(
            id: registryPrivateID,
            title: "Registry-private secret",
            messages: [AssistantMessage(role: .user, text: "do not persist")]
        ))

        try await Task.sleep(nanoseconds: 1_000_000_000)

        let docsChatHistory = tempDir
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("ChatHistory", isDirectory: true)
        let credentialsChatHistory = tempDir
            .appendingPathComponent("Credentials", isDirectory: true)
            .appendingPathComponent("ChatHistory", isDirectory: true)
        let mdFiles = ((try? FileManager.default.contentsOfDirectory(
            at: docsChatHistory,
            includingPropertiesForKeys: nil
        )) ?? []).filter { $0.pathExtension == "md" }
        let encFiles = ((try? FileManager.default.contentsOfDirectory(
            at: credentialsChatHistory,
            includingPropertiesForKeys: nil
        )) ?? []).filter { $0.pathExtension == "enc" }

        XCTAssertTrue(mdFiles.isEmpty, "private conversations must not write plaintext markdown")
        XCTAssertTrue(encFiles.isEmpty, "private conversations must not write encrypted history mirrors")
    }

    // MARK: - Helpers
    //
    // AssistantService is MainActor and non-trivial to instantiate, but the
    // exporter's delegate method only uses the `service` argument as an
    // identity parameter for the protocol — it never calls into it. We can
    // pass a freshly-constructed instance with a throwaway store.

    private func makeStubAssistantService() -> AssistantService {
        let store = BiscuitsSettingsStore(baseDirectory: tempDir)
        let router = AssistantToolRouter(settingsStore: store)
        return AssistantService(settingsStore: store, toolRouter: router)
    }

    private func waitForFile(at url: URL, timeout: TimeInterval = 8) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: url.path) { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
