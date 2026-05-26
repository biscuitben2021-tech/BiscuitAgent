import Foundation

extension ChatViewModel {
    // MARK: - Single-Turn Self-Critique

    func runSingleTurnCritiqueLoop(originalUserText: String, conv: inout Conversation) async throws {
        let mode = settingsStore.settings.selfCritiqueMode
        guard mode != .off else { return }
        // Per-turn cost containment: self-critique used to fire on every response
        // (a full LLM call), one of the systems contributing to the white-screen
        // regression. The user can flip `deferCritiqueToIdle = false` to restore
        // the per-turn behavior; default is true so critique runs only when the
        // user explicitly invokes it (or via the idle scheduler in the future).
        guard !settingsStore.settings.deferCritiqueToIdle else { return }
        // Privacy gate (spec #18): incognito conversations skip the self-critique
        // loop entirely so no extra LLM calls are issued and no critique events
        // are recorded against the conversation.
        if conv.privacy == .incognito || PrivacyRegistry.shared.isIncognito(conv.id) {
            return
        }

        let maxIters = settingsStore.settings.maxCritiqueIterations
        let threshold = settingsStore.settings.critiquePassThreshold
        singleTurnCritiqueIterations = 0

        while singleTurnCritiqueIterations < maxIters {
            try Task.checkCancellation()
            guard let lastAssistant = conv.messages.last(where: { $0.role == .assistant })?.text,
                  !lastAssistant.isEmpty else { return }

            isCritiquing = true
            let result: CritiqueResult
            do {
                result = try await critiqueService.critique(
                    kind: .singleTurn,
                    userGoal: originalUserText,
                    assistantOutput: lastAssistant,
                    recentContext: nil
                )
            } catch is CritiqueError {
                isCritiquing = false
                return
            } catch {
                isCritiquing = false
                return
            }
            isCritiquing = false
            // Capture the latest critique score so the training data miner sees
            // it when `recordTurnForMining` runs at the end of `send()`. The
            // miner uses score >= 8 as one of its quality gates.
            lastTurnCritiqueScore = result.score

            assistantService.eventStore?.log(AgentEvent(
                type: .critique,
                level: .userFacing,
                outputStatus: result.passed,
                metadata: [
                    "kind": result.kind.rawValue,
                    "score": String(format: "%.1f", result.score),
                    "passed": result.passed ? "true" : "false",
                    "reason": result.reason,
                    "iteration": String(singleTurnCritiqueIterations)
                ]
            ))

            let effectivelyPassed = result.passed || result.score >= threshold
            if effectivelyPassed { return }

            switch mode {
            case .off:
                return
            case .autoContinue:
                singleTurnCritiqueIterations += 1
                let refine = critiqueService.buildRefinementPrompt(from: result, originalGoal: originalUserText)
                do {
                    try await assistantService.send(userText: refine, conversation: &conv)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    return
                }
            case .askToContinue:
                pendingSingleTurnCritique = PendingSingleTurnCritique(
                    result: result, originalUserText: originalUserText
                )
                let decision: ContinueDecision = await withCheckedContinuation { cont in
                    self.pendingContinueContinuation = cont
                }
                pendingSingleTurnCritique = nil
                switch decision {
                case .stop:
                    return
                case .refine:
                    singleTurnCritiqueIterations += 1
                    let refine = critiqueService.buildRefinementPrompt(from: result, originalGoal: originalUserText)
                    do {
                        try await assistantService.send(userText: refine, conversation: &conv)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return
                    }
                }
            }
        }
    }

    func approveSingleTurnRefinement() {
        guard let cont = pendingContinueContinuation else { return }
        pendingContinueContinuation = nil
        cont.resume(returning: .refine)
    }

    func rejectSingleTurnRefinement() {
        guard let cont = pendingContinueContinuation else { return }
        pendingContinueContinuation = nil
        cont.resume(returning: .stop)
    }

    func retryLastMessage() {
        guard var conv = activeConversation else { return }
        // Find the last user message and re-send it
        if let lastUserMsg = conv.messages.last(where: { $0.role == .user })?.text {
            // Remove error messages after the last user message
            while let last = conv.messages.last, last.role == .system || (last.role == .assistant && last.text.hasPrefix("Error:")) {
                conv.messages.removeLast()
            }
            activeConversation = conv
            inputText = lastUserMsg
            send()
        }
    }
}
