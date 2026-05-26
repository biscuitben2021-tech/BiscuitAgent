import Foundation

extension ChatViewModel {
    // MARK: - Uncertainty Calibrator

    /// Run the calibrator over the most recent assistant message. If a
    /// clarifying question is detected, score it; suppress `unnecessary`
    /// verdicts (logging the assumption to plan.md) and surface
    /// preferable/necessary verdicts as `pendingClarification` so the chat
    /// view can render the banner.
    func runCalibrator(originalUserText: String, conv: inout Conversation) async {
        guard let calibrator = uncertaintyCalibrator else { return }
        // Privacy gate — incognito conversations skip the calibrator entirely
        // so no extra LLM calls happen and no patterns get logged to lessons.md.
        if conv.privacy == .incognito || PrivacyRegistry.shared.isIncognito(conv.id) {
            return
        }
        guard let lastAssistant = conv.messages.last(where: { $0.role == .assistant }),
              !lastAssistant.text.isEmpty else { return }
        guard let question = UncertaintyCalibrator.extractClarifyingQuestion(from: lastAssistant.text) else {
            return
        }

        // Build a small context window from the previous 3 messages so the
        // calibrator has enough state to judge "could the agent have made an
        // assumption?". Avoid sending the entire conversation — keeps the
        // calibrator call cheap and bounded.
        let context = conv.messages.suffix(4).dropLast().map { msg -> String in
            "[\(msg.role.rawValue)] \(msg.text.prefix(300))"
        }.joined(separator: "\n")

        let result = await calibrator.score(
            question: question,
            userGoal: originalUserText,
            recentContext: context,
            conversationID: conv.id
        )

        calibrator.recordTurn(verdict: result.verdict)

        switch result.verdict {
        case .unnecessary:
            // Suppress the question entirely. Append the assumption as a
            // system note in the conversation so the user (and any later
            // resume) sees what the calibrator decided. plan.md gets the
            // permanent audit entry.
            await LessonsStore.shared.recordDecision(
                goal: originalUserText,
                suppressedQuestion: question,
                assumption: result.assumption,
                conversationID: conv.id
            )
            // Also record in lessons so future similar questions get
            // pattern-matched to the same auto-suppression.
            await LessonsStore.shared.recordDismissal(
                question: question,
                goal: originalUserText,
                assumption: result.assumption
            )
            let note = "[Calibrator] Suppressed clarifying question. Assumption: \(result.assumption)"
            conv.append(AssistantMessage(role: .system, text: note))
            // Auto-continue the agent with the assumption injected as the
            // user's reply. This is the "continue execution" requirement of
            // the spec — the agent never paused, so the next loop tick should
            // proceed using the assumption.
            do {
                let followup = "[Auto-continue] Proceed with the assumption: \(result.assumption)"
                // BUG FIX (HIGH): pass skipUserAppend: false so the follow-up text
                // is actually appended to conversation.messages and sent to the LLM.
                // With skipUserAppend: true, the text was never added to the prompt
                // and the model received no fresh user instruction.
                try await assistantService.send(userText: followup, conversation: &conv, skipUserAppend: false)
            } catch {
                // Best-effort: if the auto-continue fails the user can still
                // type their own reply. We don't surface the error.
            }
            pendingClarification = nil
            awaitingClarificationAnswer = false

        case .preferable, .necessary:
            // Surface the question normally. The chat view's banner reads
            // `pendingClarification` and renders a yellow card (preferable)
            // or red card (necessary) above the input bar.
            pendingClarification = PendingClarification(
                messageID: lastAssistant.id,
                conversationID: conv.id,
                question: question,
                assumption: result.assumption,
                reasoning: result.reasoning,
                verdict: result.verdict,
                userGoal: originalUserText
            )
            awaitingClarificationAnswer = true
        }
    }

    /// Called from `ClarificationBannerView` when the user clicks
    /// "Skip & assume". Logs the dismissal to lessons.md, appends the
    /// assumption as a synthetic user message, and resends so the agent
    /// continues from where it paused.
    func dismissClarificationWithAssumption() {
        guard let pending = pendingClarification else { return }
        pendingClarification = nil
        awaitingClarificationAnswer = false
        uncertaintyCalibrator?.recordUserDismissed()

        // Persist the dismissal so future similar questions get downgraded.
        Task {
            await LessonsStore.shared.recordDismissal(
                question: pending.question,
                goal: pending.userGoal,
                assumption: pending.assumption
            )
        }

        // Resend the agent with the assumption as the user's reply.
        guard !isProcessing else { return }
        let followup = "Proceed with the assumption: \(pending.assumption)"
        inputText = followup
        send()
    }

    /// Called from `ClarificationBannerView` when the user dismisses without
    /// assuming. Just clears the pending state — the user is free to type
    /// their own reply.
    func dismissClarification() {
        pendingClarification = nil
        awaitingClarificationAnswer = false
        uncertaintyCalibrator?.recordUserDismissed()
    }
}
