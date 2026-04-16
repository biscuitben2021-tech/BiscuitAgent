import Foundation

/// Detects power users based on usage patterns and auto-enables advanced features.
enum PowerUserDetector {
    /// Check if the user qualifies as a power user and auto-enable features.
    @MainActor
    static func detectAndEnable(
        skillCount: Int,
        conversationCount: Int,
        settingsStore: BiscuitsSettingsStore
    ) {
        // Power user: 5+ skills and 50+ conversations
        guard skillCount >= 5 && conversationCount >= 50 else { return }

        // One-time auto-enable
        if !settingsStore.settings.autoTestNewSkills {
            settingsStore.settings.autoTestNewSkills = true
            settingsStore.save()
            BiscuitsLog.assistant.info("Power user detected — auto-enabled skill testing")
        }
    }
}
