import XCTest
@testable import Biscuits

/// Tests for `TrainingDataMiner` — the passive collector that watches
/// finished assistant turns and exports high-quality ones as
/// OpenAI-format JSONL. Coverage focuses on the persistence-leak surface
/// flagged in `the project guardrails` ("redacted to one truth table across every
/// persistent leak channel") and the public lifecycle (record →
/// evaluate-follow-up → flush → delete).
///
/// We point the miner at a throwaway `baseDirectory` so the real
/// Application Support tree is never touched.
@MainActor
final class TrainingDataMinerTests: XCTestCase {

    private var tempDir: URL!
    private var minerBaseDir: URL!
    private var settingsStore: BiscuitsSettingsStore!
    private var miner: TrainingDataMiner!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrainingDataMinerTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        minerBaseDir = tempDir.appendingPathComponent("training", isDirectory: true)
        let settingsDir = tempDir.appendingPathComponent("settings", isDirectory: true)

        let fm = FileManager.default
        try fm.createDirectory(at: minerBaseDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: settingsDir, withIntermediateDirectories: true)

        settingsStore = BiscuitsSettingsStore(baseDirectory: settingsDir)
        // The miner's public gate; without it, every record/promote call is
        // a no-op so nothing is testable downstream.
        settingsStore.settings.collectTrainingData = true

        miner = TrainingDataMiner(settingsStore: settingsStore, baseDirectory: minerBaseDir)
    }

    override func tearDownWithError() throws {
        miner = nil
        settingsStore = nil
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        minerBaseDir = nil
    }

    // MARK: - Public surface

    func testStorageDirectoryMatchesInitArgument() {
        XCTAssertEqual(miner.storageDirectory.standardizedFileURL.path,
                       minerBaseDir.standardizedFileURL.path)
    }

    func testIsEnabledFollowsSettings() {
        XCTAssertTrue(miner.isEnabled)
        settingsStore.settings.collectTrainingData = false
        XCTAssertFalse(miner.isEnabled)
    }

    func testCollectedExampleCountStartsAtZeroOnEmptyDirectory() {
        XCTAssertEqual(miner.collectedExampleCount, 0)
    }

    func testRecountFromDiskSumsJSONLLines() throws {
        // Plant two JSONL files; the miner counts non-empty lines across
        // all `.jsonl` files in `baseDirectory`.
        let day1 = minerBaseDir.appendingPathComponent("2026-05-01.jsonl")
        let day2 = minerBaseDir.appendingPathComponent("2026-05-02.jsonl")
        try "{\"a\":1}\n{\"b\":2}\n".write(to: day1, atomically: true, encoding: .utf8)
        try "{\"c\":3}\n".write(to: day2, atomically: true, encoding: .utf8)

        miner.recountFromDisk()
        XCTAssertEqual(miner.collectedExampleCount, 3)
    }

    func testDeleteAllRemovesJSONLAndResetsCount() throws {
        let day = minerBaseDir.appendingPathComponent("2026-05-01.jsonl")
        try "{\"a\":1}\n".write(to: day, atomically: true, encoding: .utf8)
        miner.recountFromDisk()
        XCTAssertEqual(miner.collectedExampleCount, 1)

        miner.deleteAll()
        XCTAssertEqual(miner.collectedExampleCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: day.path))
    }

    func testDataFilesSurfaceIsSortedByName() throws {
        let later = minerBaseDir.appendingPathComponent("2026-05-02.jsonl")
        let earlier = minerBaseDir.appendingPathComponent("2026-05-01.jsonl")
        try "{}".write(to: later, atomically: true, encoding: .utf8)
        try "{}".write(to: earlier, atomically: true, encoding: .utf8)

        let files = miner.dataFiles.map(\.lastPathComponent)
        XCTAssertEqual(files, ["2026-05-01.jsonl", "2026-05-02.jsonl"])
    }

    func testMakeExportArchiveConcatenatesAllJSONLFilesWith0600() throws {
        let day1 = minerBaseDir.appendingPathComponent("2026-05-01.jsonl")
        let day2 = minerBaseDir.appendingPathComponent("2026-05-02.jsonl")
        try "{\"a\":1}\n".write(to: day1, atomically: true, encoding: .utf8)
        try "{\"b\":2}\n".write(to: day2, atomically: true, encoding: .utf8)

        let archive = try miner.makeExportArchive()
        addTeardownBlock {
            try? FileManager.default.removeItem(at: archive)
        }

        let body = try String(contentsOf: archive, encoding: .utf8)
        XCTAssertTrue(body.contains("{\"a\":1}"))
        XCTAssertTrue(body.contains("{\"b\":2}"))

        // 0600 birth mode — see fix #91 + the TOCTOU guard comment in the
        // miner. Ship-blocker invariant: the export must never land as
        // world-readable.
        let attrs = try FileManager.default.attributesOfItem(atPath: archive.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600,
                       "Export archive must be 0o600 (saw \(String(perms, radix: 8)))")
    }

    func testDiskUsageBytesSumsAllJSONLFiles() throws {
        let day1 = minerBaseDir.appendingPathComponent("2026-05-01.jsonl")
        let day2 = minerBaseDir.appendingPathComponent("2026-05-02.jsonl")
        try Data(repeating: 0, count: 100).write(to: day1)
        try Data(repeating: 0, count: 50).write(to: day2)

        XCTAssertEqual(miner.diskUsageBytes, 150)
    }

    // MARK: - Promotion via recordTurn → evaluateFollowUp

    func testRecordTurnPromotesOnNeutralFollowUp() throws {
        // Build a user → assistant pair that should pass the quality bar:
        // no tool errors, single-turn critique score 9.
        let user = AssistantMessage(role: .user, text: "Help me prepare a CSV.")
        let assistant = AssistantMessage(role: .assistant, text: "Here's a CSV with three rows.")
        let conversation = Conversation(messages: [user, assistant])

        miner.recordTurn(conversation: conversation, systemPrompt: "you are biscuits", critiqueScore: 9.0)

        // Neutral follow-up — no frustration markers. Should promote.
        miner.evaluateFollowUp(conversationID: conversation.id, newUserText: "thanks, can you add a header row?")

        let files = miner.dataFiles
        XCTAssertFalse(files.isEmpty, "Promotion must write a daily JSONL file")
        let lines = try String(contentsOf: files[0], encoding: .utf8).split(separator: "\n").count
        XCTAssertGreaterThanOrEqual(lines, 1)
    }

    func testRecordTurnDropsOnFrustrationFollowUp() {
        let user = AssistantMessage(role: .user, text: "Help me prepare a CSV.")
        let assistant = AssistantMessage(role: .assistant, text: "Here's a CSV with three rows.")
        let conversation = Conversation(messages: [user, assistant])

        miner.recordTurn(conversation: conversation, systemPrompt: "", critiqueScore: 9.0)
        // Frustration marker — drop.
        miner.evaluateFollowUp(conversationID: conversation.id, newUserText: "no that's wrong")
        XCTAssertTrue(miner.dataFiles.isEmpty,
                      "Frustration follow-up must drop the pending turn")
    }

    func testFlushPendingTurnsPromotesBufferedTurn() throws {
        let user = AssistantMessage(role: .user, text: "Compute 2 + 2.")
        let assistant = AssistantMessage(role: .assistant, text: "4.")
        let conversation = Conversation(messages: [user, assistant])

        miner.recordTurn(conversation: conversation, systemPrompt: "", critiqueScore: nil)
        // No follow-up arrives — user walks away. flushPendingTurns is the
        // idle-flush API.
        miner.flushPendingTurns()
        XCTAssertFalse(miner.dataFiles.isEmpty,
                       "flushPendingTurns must promote pending entries")
    }

    // MARK: - Credentials-gated quality bar

    func testCredentialsGatedToolDropsEntireTurn() {
        // A turn whose tool calls touch a credentials-gated tool name is
        // dropped wholesale — see `meetsQualityBar`. The the project guardrails security
        // posture mandates this miner sits in the persistent-leak-channel
        // redaction set.
        let credCall = ToolCall(id: "c1", name: "credentials_read", arguments: ["name": .string("openai")])
        let user = AssistantMessage(role: .user, text: "Use my OpenAI key.")
        let assistant = AssistantMessage(role: .assistant, text: "Done.", toolCalls: [credCall])
        let conversation = Conversation(messages: [user, assistant])

        miner.recordTurn(conversation: conversation, systemPrompt: "", critiqueScore: 10.0)
        miner.evaluateFollowUp(conversationID: conversation.id, newUserText: "great")

        XCTAssertTrue(miner.dataFiles.isEmpty,
                      "credentials-gated tool calls must drop the whole turn")
    }

    func testHistoryReadCountsAsCredentialsGatedToolForDropping() {
        // `history_read` was added to the credentials-gated set per the
        // April 2026 provenance gate; the miner must honour that.
        let histCall = ToolCall(id: "c1", name: "history_read", arguments: [:])
        let user = AssistantMessage(role: .user, text: "Look at the history.")
        let assistant = AssistantMessage(role: .assistant, text: "Done.", toolCalls: [histCall])
        let conversation = Conversation(messages: [user, assistant])

        miner.recordTurn(conversation: conversation, systemPrompt: "", critiqueScore: 10.0)
        miner.evaluateFollowUp(conversationID: conversation.id, newUserText: "fine")
        XCTAssertTrue(miner.dataFiles.isEmpty,
                      "history_read must also drop the whole turn")
    }

    // MARK: - Disabled gate

    func testRecordTurnIsNoOpWhenDisabled() {
        settingsStore.settings.collectTrainingData = false
        let user = AssistantMessage(role: .user, text: "Hello.")
        let assistant = AssistantMessage(role: .assistant, text: "Hi.")
        let conversation = Conversation(messages: [user, assistant])

        miner.recordTurn(conversation: conversation, systemPrompt: "", critiqueScore: 10.0)
        miner.evaluateFollowUp(conversationID: conversation.id, newUserText: "ok")
        miner.flushPendingTurns()
        XCTAssertTrue(miner.dataFiles.isEmpty,
                      "Disabled miner must never write to disk")
    }

    // MARK: - Quality bar: tool errors / low critique

    func testToolErrorInTurnPreventsPromotion() {
        // Build a multi-message turn with an intermediate tool error.
        let user = AssistantMessage(role: .user, text: "Read /tmp/x.")
        let toolCall = ToolCall(id: "c1", name: "files_read", arguments: ["path": .string("/tmp/x")])
        let assistantCall = AssistantMessage(role: .assistant, text: "Reading.", toolCalls: [toolCall])
        let errorResult = AssistantMessage(
            role: .tool, text: "permission denied",
            toolResult: ToolResultPayload(toolCallID: "c1", content: "permission denied", isError: true)
        )
        let assistantFinal = AssistantMessage(role: .assistant, text: "Could not read.")
        let conversation = Conversation(messages: [user, assistantCall, errorResult, assistantFinal])

        miner.recordTurn(conversation: conversation, systemPrompt: "", critiqueScore: 10.0)
        miner.evaluateFollowUp(conversationID: conversation.id, newUserText: "ok")

        XCTAssertTrue(miner.dataFiles.isEmpty,
                      "Tool errors anywhere in the turn must fail the quality bar")
    }

    func testLowCritiqueScorePreventsPromotion() {
        let user = AssistantMessage(role: .user, text: "Hello.")
        let assistant = AssistantMessage(role: .assistant, text: "Hi.")
        let conversation = Conversation(messages: [user, assistant])

        // Below the 8.0 quality bar.
        miner.recordTurn(conversation: conversation, systemPrompt: "", critiqueScore: 4.5)
        miner.evaluateFollowUp(conversationID: conversation.id, newUserText: "ok")

        XCTAssertTrue(miner.dataFiles.isEmpty,
                      "Critique scores below 8 must fail the quality bar")
    }
}
