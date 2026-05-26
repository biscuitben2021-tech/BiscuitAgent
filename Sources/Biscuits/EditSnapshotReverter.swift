import Foundation

/// Shared revert engine for edit snapshots. Both the standalone History app
/// and the chat Change Control strip use this so "rewind" semantics stay
/// consistent.
@MainActor
enum EditSnapshotReverter {
    enum Target: String {
        case before
        case after
    }

    enum RevertError: LocalizedError {
        case noContent

        var errorDescription: String? {
            "No captured content is available for this rewind point."
        }
    }

    static func restore(
        _ snapshot: EditSnapshot,
        to target: Target,
        bridge: LinuxBridge,
        store: EditSnapshotStore,
        vmState: VMState?,
        toolName: String,
        appID: String,
        extraMetadata: [String: String] = [:]
    ) async throws {
        let currentContent = try? await bridge.readFile(snapshot.filePath)
        let afterContent = try await apply(snapshot, to: target, bridge: bridge)

        var metadata = extraMetadata
        metadata["revertedToSnapshot"] = snapshot.id
        metadata["revertedTo"] = target.rawValue

        let seq = store.nextSequenceNum()
        let revertSnap = EditSnapshot(
            filePath: snapshot.filePath,
            operation: "revert",
            toolName: toolName,
            appID: appID,
            contentBefore: currentContent,
            contentAfter: afterContent,
            metadata: metadata,
            conversationID: snapshot.conversationID,
            sequenceNum: seq,
            branch: snapshot.branch
        )
        store.record(revertSnap)
        vmState?.logActivity(.fileModified, appID: appID, title: "Rewound \(snapshot.fileName)")
        vmState?.refreshFileTree()
    }

    private static func apply(
        _ snapshot: EditSnapshot,
        to target: Target,
        bridge: LinuxBridge
    ) async throws -> String? {
        switch target {
        case .before:
            return try await restoreBefore(snapshot, bridge: bridge)
        case .after:
            return try await restoreAfter(snapshot, bridge: bridge)
        }
    }

    private static func restoreBefore(_ snapshot: EditSnapshot, bridge: LinuxBridge) async throws -> String? {
        if snapshot.operation == "move" {
            return try await restoreMoveBefore(snapshot, bridge: bridge)
        }

        if let before = snapshot.contentBefore {
            try await bridge.writeFile(snapshot.filePath, content: before)
            return before
        }

        if snapshot.operation == "create" {
            if await bridge.exists(snapshot.filePath) {
                try await bridge.deleteFile(snapshot.filePath)
            }
            return nil
        }

        throw RevertError.noContent
    }

    private static func restoreAfter(_ snapshot: EditSnapshot, bridge: LinuxBridge) async throws -> String? {
        if snapshot.operation == "move", let newPath = snapshot.metadataValue("newPath") {
            if await bridge.exists(snapshot.filePath) {
                try await bridge.moveFile(from: snapshot.filePath, to: newPath)
            } else if let after = snapshot.contentAfter {
                try await bridge.writeFile(newPath, content: after)
            }
            return snapshot.contentAfter
        }

        if let after = snapshot.contentAfter {
            try await bridge.writeFile(snapshot.filePath, content: after)
            return after
        }

        if snapshot.operation == "delete" {
            if await bridge.exists(snapshot.filePath) {
                try await bridge.deleteFile(snapshot.filePath)
            }
            return nil
        }

        throw RevertError.noContent
    }

    private static func restoreMoveBefore(_ snapshot: EditSnapshot, bridge: LinuxBridge) async throws -> String? {
        guard let newPath = snapshot.metadataValue("newPath") else {
            if let before = snapshot.contentBefore {
                try await bridge.writeFile(snapshot.filePath, content: before)
                return before
            }
            throw RevertError.noContent
        }

        if await bridge.exists(newPath) {
            if await bridge.exists(snapshot.filePath), let before = snapshot.contentBefore {
                try await bridge.writeFile(snapshot.filePath, content: before)
                try? await bridge.deleteFile(newPath)
            } else {
                try await bridge.moveFile(from: newPath, to: snapshot.filePath)
            }
            return try? await bridge.readFile(snapshot.filePath)
        }

        if let before = snapshot.contentBefore {
            try await bridge.writeFile(snapshot.filePath, content: before)
            return before
        }

        throw RevertError.noContent
    }
}

extension EditSnapshot {
    func metadataValue(_ key: String) -> String? {
        guard let metadata,
              let data = metadata.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return nil }
        return decoded[key]
    }
}
