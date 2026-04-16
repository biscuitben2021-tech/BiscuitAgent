import XCTest
@testable import Biscuits

/// Tests for BiscuitsSettings.normalized — migration logic, clamping, validation.
/// Priority: HIGH. Migration bugs silently break user settings.
@MainActor
final class BiscuitsSettingsTests: XCTestCase {

    // MARK: - assistantName

    func testNormalizedEmptyAssistantNameDefaultsToBiscuits() {
        var s = BiscuitsSettings()
        s.assistantName = ""
        XCTAssertEqual(s.normalized().assistantName, "Biscuits")
    }

    func testNormalizedWhitespaceOnlyNameDefaultsToBiscuits() {
        var s = BiscuitsSettings()
        s.assistantName = "   "
        XCTAssertEqual(s.normalized().assistantName, "Biscuits")
    }

    func testNormalizedPreservesCustomName() {
        var s = BiscuitsSettings()
        s.assistantName = "Jarvis"
        XCTAssertEqual(s.normalized().assistantName, "Jarvis")
    }

    // MARK: - maxTokensPerMessage clamping

    func testNormalizedMaxTokensClampedToFloor() {
        var s = BiscuitsSettings()
        s.maxTokensPerMessage = 100
        XCTAssertEqual(s.normalized().maxTokensPerMessage, 1024)
    }

    func testNormalizedMaxTokensClampedToCeiling() {
        var s = BiscuitsSettings()
        s.maxTokensPerMessage = 999_999
        XCTAssertEqual(s.normalized().maxTokensPerMessage, 128_000)
    }

    func testNormalizedMaxTokensWithinRangeUnchanged() {
        var s = BiscuitsSettings()
        s.maxTokensPerMessage = 4096
        XCTAssertEqual(s.normalized().maxTokensPerMessage, 4096)
    }

    // MARK: - maxCritiqueIterations clamping

    func testNormalizedCritiqueIterationsFloor() {
        var s = BiscuitsSettings()
        s.maxCritiqueIterations = -1
        XCTAssertEqual(s.normalized().maxCritiqueIterations, 0)
    }

    func testNormalizedCritiqueIterationsCeiling() {
        var s = BiscuitsSettings()
        s.maxCritiqueIterations = 99
        XCTAssertEqual(s.normalized().maxCritiqueIterations, 5)
    }

    // MARK: - maxVerificationReminders clamping

    func testNormalizedVerificationRemindersFloor() {
        var s = BiscuitsSettings()
        s.maxVerificationReminders = -5
        XCTAssertEqual(s.normalized().maxVerificationReminders, 0)
    }

    func testNormalizedVerificationRemindersCeiling() {
        var s = BiscuitsSettings()
        s.maxVerificationReminders = 100
        XCTAssertEqual(s.normalized().maxVerificationReminders, 6)
    }

    // MARK: - Whisper Model Migration

    func testNormalizedWhisperTinyMigratedToSmall() {
        var s = BiscuitsSettings()
        s.whisperModel = "tiny"
        XCTAssertEqual(s.normalized().whisperModel, "small")
    }

    func testNormalizedWhisperBaseMigratedToSmall() {
        var s = BiscuitsSettings()
        s.whisperModel = "base"
        XCTAssertEqual(s.normalized().whisperModel, "small")
    }

    func testNormalizedWhisperEmptyMigratedToSmall() {
        var s = BiscuitsSettings()
        s.whisperModel = ""
        XCTAssertEqual(s.normalized().whisperModel, "small")
    }

    func testNormalizedWhisperLargeUnchanged() {
        var s = BiscuitsSettings()
        s.whisperModel = "large-v3"
        XCTAssertEqual(s.normalized().whisperModel, "large-v3")
    }

    // MARK: - App ID Migration

    func testNormalizedImagesAppMigratedToPreview() {
        var s = BiscuitsSettings()
        s.enabledAppIDs = ["browser", "terminal", "images", "notes"]
        let normalized = s.normalized()
        XCTAssertFalse(normalized.enabledAppIDs.contains("images"))
        XCTAssertTrue(normalized.enabledAppIDs.contains("preview"))
    }

    func testNormalizedWorkspaceAutoAdded() {
        var s = BiscuitsSettings()
        s.enabledAppIDs = ["browser", "terminal"]
        let normalized = s.normalized()
        XCTAssertTrue(normalized.enabledAppIDs.contains("workspace"))
    }

    func testNormalizedHostControlAutoAdded() {
        var s = BiscuitsSettings()
        s.enabledAppIDs = ["browser", "terminal"]
        let normalized = s.normalized()
        XCTAssertTrue(normalized.enabledAppIDs.contains("host_control"))
    }

    func testNormalizedWorkspaceNotDuplicatedIfPresent() {
        var s = BiscuitsSettings()
        s.enabledAppIDs = ["browser", "workspace"]
        let normalized = s.normalized()
        let count = normalized.enabledAppIDs.filter { $0 == "workspace" }.count
        XCTAssertEqual(count, 1)
    }

    // MARK: - isModelConfigured

    func testIsModelConfiguredProviderNone() {
        var s = BiscuitsSettings()
        s.modelProvider = .none
        XCTAssertFalse(s.isModelConfigured)
    }

    func testIsModelConfiguredAPIKeyEmpty() {
        var s = BiscuitsSettings()
        s.modelProvider = .anthropic
        s.authMethod = .apiKey
        s.apiKey = ""
        XCTAssertFalse(s.isModelConfigured)
    }

    func testIsModelConfiguredAPIKeyPresent() {
        var s = BiscuitsSettings()
        s.modelProvider = .anthropic
        s.authMethod = .apiKey
        s.apiKey = "sk-ant-test-key"
        XCTAssertTrue(s.isModelConfigured)
    }

    func testIsModelConfiguredLocalNoAuth() {
        var s = BiscuitsSettings()
        s.modelProvider = .ollama
        s.authMethod = .none
        XCTAssertTrue(s.isModelConfigured)
    }

    // MARK: - resolvedBaseURL / resolvedModelName

    func testResolvedBaseURLFallsBackToDefault() {
        var s = BiscuitsSettings()
        s.modelProvider = .anthropic
        s.apiBaseURL = ""
        XCTAssertEqual(s.resolvedBaseURL, ModelProvider.anthropic.defaultBaseURL)
    }

    func testResolvedBaseURLUsesCustomWhenSet() {
        var s = BiscuitsSettings()
        s.modelProvider = .anthropic
        s.apiBaseURL = "https://custom.api.com"
        XCTAssertEqual(s.resolvedBaseURL, "https://custom.api.com")
    }

    func testResolvedModelNameFallsBackToDefault() {
        var s = BiscuitsSettings()
        s.modelProvider = .anthropic
        s.modelName = ""
        XCTAssertEqual(s.resolvedModelName, ModelProvider.anthropic.defaultModelName)
    }

    // MARK: - openAIChatTokenParameterName

    func testOpenAIUsesMaxCompletionTokens() {
        var s = BiscuitsSettings()
        s.modelProvider = .openAI
        XCTAssertEqual(s.openAIChatTokenParameterName, "max_completion_tokens")
    }

    func testNonOpenAIUsesMaxTokens() {
        var s = BiscuitsSettings()
        s.modelProvider = .anthropic
        XCTAssertEqual(s.openAIChatTokenParameterName, "max_tokens")
    }

    // MARK: - Codable

    func testSettingsCodableRoundTrip() throws {
        var s = BiscuitsSettings()
        s.assistantName = "TestBot"
        s.modelProvider = .anthropic
        s.apiKey = "sk-test"
        s.maxTokensPerMessage = 8192
        let data = try JSONEncoder().encode(s)
        let decoded = try JSONDecoder().decode(BiscuitsSettings.self, from: data)
        XCTAssertEqual(decoded, s)
    }

    // MARK: - ModelProvider Properties

    func testModelProviderDefaultBaseURLNotEmpty() {
        // .none and .custom have no preset URL — user must supply one.
        let skip: Set<ModelProvider> = [.none, .custom]
        for provider in ModelProvider.allCases where !skip.contains(provider) {
            XCTAssertFalse(provider.defaultBaseURL.isEmpty,
                           "\(provider) should have a default base URL")
        }
    }

    func testModelProviderDefaultModelNameNotEmpty() {
        // .none, .custom, and .lmStudio have no preset model name — user picks one.
        let skip: Set<ModelProvider> = [.none, .custom, .lmStudio]
        for provider in ModelProvider.allCases where !skip.contains(provider) {
            XCTAssertFalse(provider.defaultModelName.isEmpty,
                           "\(provider) should have a default model name")
        }
    }

    func testLocalProvidersAreLocal() {
        XCTAssertTrue(ModelProvider.ollama.isLocal)
        XCTAssertTrue(ModelProvider.lmStudio.isLocal)
        XCTAssertFalse(ModelProvider.anthropic.isLocal)
        XCTAssertFalse(ModelProvider.openAI.isLocal)
    }

    // MARK: - critiquePassThreshold clamping

    func testNormalizedCritiqueThresholdClamped() {
        var s = BiscuitsSettings()
        s.critiquePassThreshold = 15.0
        XCTAssertEqual(s.normalized().critiquePassThreshold, 10.0)

        s.critiquePassThreshold = -5.0
        XCTAssertEqual(s.normalized().critiquePassThreshold, 0.0)
    }
}
