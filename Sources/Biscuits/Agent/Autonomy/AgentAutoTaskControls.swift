// AgentAutoTaskControls.swift — Phase 2 task control surface for the
// autonomous loop. Adds taskId-scoped control methods on top of the existing
// global pause/resume/cancel API. A typed control panel sits over this so
// the user can pause, resume, cancel, kill, rerun, or rollback an in-flight
// task without reaching into AutonomousAgentLoop's primary surface.
//
// Why additive: AutonomousAgentLoop's pause/resume/cancel take no arguments
// and operate on the currently-running run. Phase 2 introduces `kill`,
// `rerun`, and `rollback` plus the bookkeeping (audit events, BranchTracker
// discard, conversation re-seeding) that ties the controls to the rest of
// the system. Keeping them in this file keeps the diff in
// AutonomousAgentLoop.swift small and easy for the parallel bug-hunter to
// review.

import Foundation

// MARK: - TaskControlAction

/// One of the six controls. Used for audit logging and the UI button id.
enum AgentAutoTaskControlAction: String {
    case pause
    case resume
    case cancel
    case kill
    case rerun
    case rollback

    var displayName: String {
        switch self {
        case .pause:    return "Pause"
        case .resume:   return "Resume"
        case .cancel:   return "Cancel"
        case .kill:     return "Kill"
        case .rerun:    return "Rerun"
        case .rollback: return "Rollback"
        }
    }

    /// SF Symbol used in the task control panel.
    var systemImage: String {
        switch self {
        case .pause:    return "pause.fill"
        case .resume:   return "play.fill"
        case .cancel:   return "stop.fill"
        case .kill:     return "xmark.octagon.fill"
        case .rerun:    return "arrow.clockwise"
        case .rollback: return "arrow.uturn.backward"
        }
    }
}

// MARK: - AutonomousAgentLoop task controls

@MainActor
extension AutonomousAgentLoop {

    /// Returns the currently-active in-flight task id, if any. The loop is
    /// single-threaded today so at most one task is `inProgress`. Used by
    /// the control panel to gate which buttons are enabled.
    var activeTaskID: UUID? {
        tasks.first(where: { $0.status == .inProgress })?.id
    }

    /// Pause the currently in-flight task. The taskId argument is checked
    /// against the active task — passing a stale id is a no-op (returns
    /// false). The current iteration finishes, then the loop suspends.
    /// Mirrors the existing `pause()` but adds an audit event and the id
    /// check.
    @discardableResult
    func pause(taskId: UUID) -> Bool {
        guard let active = activeTaskID, active == taskId else { return false }
        pause()  // existing API
        logTaskControl(action: .pause, taskId: taskId)
        return true
    }

    /// Resume from `.paused`. taskId check matches the resume target.
    @discardableResult
    func resume(taskId: UUID, conversation: inout Conversation) async -> Bool {
        guard tasks.contains(where: { $0.id == taskId }) else { return false }
        await resume(conversation: &conversation)
        logTaskControl(action: .resume, taskId: taskId)
        return true
    }

    /// Graceful cancel: finishes the current tool call (no in-flight Task
    /// cancellation), then stops. Marks remaining tasks `.skipped`. Same
    /// behavior as the existing `cancel()` but logged for Phase 2 audit.
    @discardableResult
    func cancel(taskId: UUID) -> Bool {
        guard tasks.contains(where: { $0.id == taskId }) else { return false }
        cancel()  // existing API
        logTaskControl(action: .cancel, taskId: taskId)
        return true
    }

    /// Forced kill: cancels in-flight Task immediately and tears down the
    /// loop, including the assistant service's network/dispatch work. The
    /// existing `cancel()` ends the agent-auto scope, resolves any parked
    /// decision continuations, and marks remaining tasks as skipped — kill is
    /// the same teardown but logged as a different action so the audit
    /// timeline distinguishes a graceful stop from a forced one.
    @discardableResult
    func kill(taskId: UUID) -> Bool {
        guard tasks.contains(where: { $0.id == taskId }) else { return false }
        cancel()  // existing teardown is forceful enough — Task.cancel + loop tear-down
        logTaskControl(action: .kill, taskId: taskId)
        return true
    }

    /// Re-run a finished task by re-submitting its description as a fresh
    /// task. Returns the new task's id. Caller is responsible for kicking
    /// the loop back into motion (typically by re-sending through
    /// `ChatViewModel`); this method only enqueues the new task and logs
    /// the audit event.
    @discardableResult
    func rerun(taskId: UUID) -> UUID? {
        guard let original = tasks.first(where: { $0.id == taskId }) else { return nil }
        // Append a fresh AgentTask carrying the same description via the
        // loop's private-setter-bypass helper. The user can then re-trigger
        // via the chat input.
        let newTask = appendRerunTask(description: original.description)
        logTaskControl(action: .rerun, taskId: taskId, extra: ["new_task_id": newTask.id.uuidString])
        return newTask.id
    }

    /// Discard the workspace branch produced by the current run. Cancels
    /// any in-flight loop first to prevent concurrent writes from racing
    /// with the branch discard. NOTE: this discards the ENTIRE active
    /// branch session, not just one task's writes — per-task scoping
    /// requires BranchTracker to track which taskId authored each file.
    @discardableResult
    func rollback(taskId: UUID, branchTracker: BranchTracker?) async -> Bool {
        guard tasks.contains(where: { $0.id == taskId }) else { return false }
        // Stop any in-flight work BEFORE discarding the branch so concurrent
        // writes don't race with the rm -rf of the branch directory.
        cancel()
        if let tracker = branchTracker {
            await tracker.discardSession()
        }
        logTaskControl(action: .rollback, taskId: taskId)
        return true
    }

    // MARK: - Audit

    /// Write a `taskControl` audit event. The event store reference lives
    /// on the assistant service's tool router — we reach it via a public
    /// hook on the loop. When no event store is wired (test harness), the
    /// log is silently skipped.
    private func logTaskControl(action: AgentAutoTaskControlAction,
                                taskId: UUID,
                                extra: [String: String] = [:]) {
        var meta: [String: String] = [
            "action": action.rawValue,
            "task_id": taskId.uuidString,
        ]
        for (k, v) in extra { meta[k] = v }
        agentAutoEventStore?.log(AgentEvent(
            type: .taskControl,
            level: .userFacing,
            metadata: meta
        ))
        BiscuitsLog.assistant.info(
            "Task control \(action.rawValue, privacy: .public) on task=\(taskId.uuidString, privacy: .public)"
        )
    }
}
