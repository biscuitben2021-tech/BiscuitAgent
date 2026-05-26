import Foundation

/// Replays the queued tool calls of an approved `DraftPhase` back through
/// `AssistantToolRouter` without any LLM round-trip. The user approved the
/// phase as a unit, so per-call confirm prompts would contradict the Draft
/// Mode UX — that is why each call runs with `bypassMatrix: true`. Cache,
/// mutation-status escalation, credentials gate, prompt-injection guard,
/// routine policy and `recordAgentAutoCounters` all still fire because we
/// route through `execute(_:bypassMatrix:)`, not `executeBypassingMatrix(_:)`.
///
/// File-write tools still flow through `AgentOSFilesystem`, which composes
/// with `BranchTracker`; the executor therefore inherits the workspace
/// branch + diff preview behaviour for free without doing anything special.
///
/// // MARK: - Concurrency
/// `@MainActor`-isolated because the router it dispatches through is
/// `@MainActor`-isolated. `executePhase(_:)` is `async` and may be `await`ed
/// from any actor; internally every router call hops onto the main actor.
@MainActor
final class DraftExecutor {

    private weak var toolRouter: AssistantToolRouter?
    private weak var store: DraftRunStore?

    /// Single character cap on the failure-message slice persisted on a
    /// failed `DraftPhase.errorMessage`. The review card renders this in a
    /// compact label, so a multi-KB error body is wasted space — and the
    /// full payload is still available in the per-call `result` field of
    /// the failed `DraftToolCall`.
    private static let errorMessageCap: Int = 1024

    init(toolRouter: AssistantToolRouter, store: DraftRunStore) {
        self.toolRouter = toolRouter
        self.store = store
    }

    /// Replay every queued call in `phase` in declared order. Returns the
    /// per-call `ToolResultPayload`s. Stops at the first error result and
    /// updates `phase.status` / `phase.errorMessage` through the store.
    ///
    /// The returned array is what actually fired; callers use its `last`
    /// to recover the failing tool call when the playback aborts.
    @discardableResult
    func executePhase(_ phase: DraftPhase) async -> [ToolResultPayload] {
        guard let toolRouter = toolRouter, let store = store else {
            BiscuitsLog.assistant.error("DraftExecutor.executePhase: router or store deallocated; cannot replay phase \(phase.id.uuidString, privacy: .public)")
            return []
        }

        store.updatePhaseStatus(phase.id, .executing)

        return await toolRouter.withApprovedDraftExecution {
            var results: [ToolResultPayload] = []
            results.reserveCapacity(phase.toolCalls.count)

            for drafted in phase.toolCalls {
                let call = ToolCall(
                    id: drafted.id,
                    name: drafted.name,
                    arguments: drafted.arguments
                )
                let result = await toolRouter.execute(call, bypassMatrix: true)
                results.append(result)
                store.updateToolCallResult(callID: call.id, result: result)

                if result.isError {
                    let trimmed = result.content.count > Self.errorMessageCap
                        ? String(result.content.prefix(Self.errorMessageCap))
                        : result.content
                    store.updatePhaseStatus(phase.id, .failed, errorMessage: trimmed)
                    BiscuitsLog.assistant.warning(
                        "DraftExecutor: phase \(phase.id.uuidString, privacy: .public) failed at tool \(call.name, privacy: .public)"
                    )
                    return results
                }
            }

            store.updatePhaseStatus(phase.id, .completed)
            return results
        }
    }
}
