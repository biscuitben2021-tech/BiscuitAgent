import Foundation

extension ChatViewModel {
    struct ChangeControlStage: Identifiable, Equatable {
        let id: String
        let turnID: UUID?
        let number: Int
        let title: String
        let startedAt: Date
        let endedAt: Date
        let snapshots: [EditSnapshot]

        var changeCount: Int { snapshots.count }
        var fileCount: Int { Set(snapshots.map(\.filePath)).count }

        var fileNames: [String] {
            Array(Set(snapshots.map(\.fileName))).sorted()
        }

        var operationSummary: String {
            let counts = Dictionary(grouping: snapshots, by: \.operation)
                .mapValues(\.count)
            return counts
                .sorted { lhs, rhs in
                    if lhs.value == rhs.value { return lhs.key < rhs.key }
                    return lhs.value > rhs.value
                }
                .prefix(3)
                .map { key, value in
                    value == 1 ? key : "\(value) \(key)s"
                }
                .joined(separator: ", ")
        }

        var lineStats: (added: Int, removed: Int) {
            snapshots.reduce((added: 0, removed: 0)) { partial, snapshot in
                let stats = snapshot.lineStats
                return (partial.added + stats.added, partial.removed + stats.removed)
            }
        }
    }

    func updateSnapshotCaptureContext(for conversation: Conversation?) {
        snapshotCapture?.currentConversationID = conversation?.id.uuidString
        snapshotCapture?.currentBranch = conversation?.isFork == true ? conversation?.id.uuidString : nil
    }

    func refreshChangeControl(limit: Int = 500) {
        guard let conversation = activeConversation,
              let capture = snapshotCapture,
              capture.store.isAvailable else {
            changeControlStages = []
            selectedChangeControlStageID = nil
            return
        }

        let snapshots = capture.store
            .snapshots(forConversation: conversation.id.uuidString, limit: limit)
            .sorted { $0.sequenceNum < $1.sequenceNum }

        let stages = Self.buildChangeControlStages(conversation: conversation, snapshots: snapshots)
        changeControlStages = stages

        if let selectedChangeControlStageID,
           stages.contains(where: { $0.id == selectedChangeControlStageID }) {
            return
        }
        selectedChangeControlStageID = stages.last?.id
    }

    func selectChangeControlStage(_ stageID: String) {
        selectedChangeControlStageID = stageID
    }

    func rewindChangeControlStage(_ stageID: String) async {
        guard !isRewindingChangeControl,
              let capture = snapshotCapture,
              let stage = changeControlStages.first(where: { $0.id == stageID }) else { return }

        isRewindingChangeControl = true
        defer {
            isRewindingChangeControl = false
            refreshChangeControl()
        }

        var failures: [String] = []
        var reverted = 0
        for snapshot in stage.snapshots.sorted(by: { $0.sequenceNum > $1.sequenceNum }) {
            do {
                try await EditSnapshotReverter.restore(
                    snapshot,
                    to: .before,
                    bridge: capture.bridge,
                    store: capture.store,
                    vmState: vmState,
                    toolName: "change_control_rewind",
                    appID: "change_control",
                    extraMetadata: ["rewindScope": "stage", "stageID": stage.id]
                )
                reverted += 1
            } catch {
                failures.append("\(snapshot.fileName): \(error.localizedDescription)")
            }
        }

        if failures.isEmpty {
            changeControlMessage = "Rewound Stage \(stage.number) (\(reverted) change\(reverted == 1 ? "" : "s"))."
        } else {
            changeControlMessage = "Rewound \(reverted) change\(reverted == 1 ? "" : "s"); \(failures.count) failed."
        }
    }

    func rewindChangeControlSnapshot(_ snapshotID: String) async {
        guard !isRewindingChangeControl,
              let capture = snapshotCapture,
              let snapshot = capture.store.snapshot(id: snapshotID) else { return }

        isRewindingChangeControl = true
        defer {
            isRewindingChangeControl = false
            refreshChangeControl()
        }

        do {
            try await EditSnapshotReverter.restore(
                snapshot,
                to: .before,
                bridge: capture.bridge,
                store: capture.store,
                vmState: vmState,
                toolName: "change_control_rewind",
                appID: "change_control",
                extraMetadata: ["rewindScope": "snapshot"]
            )
            changeControlMessage = "Rewound \(snapshot.fileName)."
        } catch {
            changeControlMessage = "Could not rewind \(snapshot.fileName): \(error.localizedDescription)"
        }
    }

    static func buildChangeControlStages(
        conversation: Conversation,
        snapshots: [EditSnapshot]
    ) -> [ChangeControlStage] {
        guard !snapshots.isEmpty else { return [] }

        let userTurns = conversation.messages
            .filter { $0.role == .user }
            .sorted { $0.timestamp < $1.timestamp }

        var accumulators: [String: ChangeControlAccumulator] = [:]

        for snapshot in snapshots.sorted(by: { $0.sequenceNum < $1.sequenceNum }) {
            let turn = userTurns.last { $0.timestamp <= snapshot.timestamp }
            let key = turn?.id.uuidString ?? "pre-chat-\(conversation.id.uuidString)"
            if accumulators[key] == nil {
                let title = turn.map { Self.changeControlTitle(from: $0.text) } ?? "Workspace setup"
                accumulators[key] = ChangeControlAccumulator(
                    id: key,
                    turnID: turn?.id,
                    title: title,
                    startedAt: snapshot.timestamp,
                    endedAt: snapshot.timestamp,
                    snapshots: []
                )
            }
            accumulators[key]?.snapshots.append(snapshot)
            if snapshot.timestamp < (accumulators[key]?.startedAt ?? snapshot.timestamp) {
                accumulators[key]?.startedAt = snapshot.timestamp
            }
            if snapshot.timestamp > (accumulators[key]?.endedAt ?? snapshot.timestamp) {
                accumulators[key]?.endedAt = snapshot.timestamp
            }
        }

        return accumulators.values
            .sorted { lhs, rhs in
                let leftSeq = lhs.snapshots.first?.sequenceNum ?? 0
                let rightSeq = rhs.snapshots.first?.sequenceNum ?? 0
                return leftSeq < rightSeq
            }
            .enumerated()
            .map { index, accumulator in
                ChangeControlStage(
                    id: accumulator.id,
                    turnID: accumulator.turnID,
                    number: index + 1,
                    title: accumulator.title,
                    startedAt: accumulator.startedAt,
                    endedAt: accumulator.endedAt,
                    snapshots: accumulator.snapshots
                )
            }
    }

    private static func changeControlTitle(from text: String) -> String {
        let firstLine = text
            .components(separatedBy: .newlines)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !firstLine.isEmpty else { return "Agent run" }
        if firstLine.count <= 56 { return firstLine }
        return String(firstLine.prefix(56)) + "..."
    }
}

private struct ChangeControlAccumulator {
    let id: String
    let turnID: UUID?
    let title: String
    var startedAt: Date
    var endedAt: Date
    var snapshots: [EditSnapshot]
}

extension EditSnapshot {
    var lineStats: (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        for line in unifiedDiff().components(separatedBy: "\n") {
            if line.hasPrefix("+++") || line.hasPrefix("---") { continue }
            if line.hasPrefix("+") { added += 1 }
            if line.hasPrefix("-") { removed += 1 }
        }
        return (added, removed)
    }
}
