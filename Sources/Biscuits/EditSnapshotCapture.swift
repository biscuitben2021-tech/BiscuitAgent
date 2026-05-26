import Foundation

/// Thin helper injected into VMFilesApp, VMIDEApp, and VMNotesApp to capture
/// file snapshots before/after every mutating operation.
@MainActor
final class EditSnapshotCapture: ObservableObject {
    let store: EditSnapshotStore
    let bridge: LinuxBridge
    /// Current conversation-fork branch tag. ChatViewModel updates this every
    /// time the active conversation changes — set to the conversation's UUID
    /// string when the conversation is a fork, nil when it's a root /
    /// parent. Every snapshot recorded while a fork is active inherits the
    /// tag, so reverts can be scoped to a single branch.
    @Published var currentBranch: String?
    /// Active chat conversation. This is set for both root conversations and
    /// forks so the chat surface can show a precise per-chat change timeline.
    @Published var currentConversationID: String?

    init(store: EditSnapshotStore, bridge: LinuxBridge) {
        self.store = store
        self.bridge = bridge
        self.currentBranch = nil
        self.currentConversationID = nil
    }

    /// Read the current content of a file on the Linux filesystem. Returns nil if the file doesn't exist.
    func readBeforeContent(path: String) async -> String? {
        return try? await bridge.readFile(path)
    }

    /// Record an edit snapshot. The branch tag defaults to whatever
    /// `currentBranch` is set to so call sites in VMFilesApp / VMIDEApp /
    /// VMNotesApp don't need to know about branching.
    func record(
        filePath: String,
        operation: String,
        toolName: String,
        appID: String,
        contentBefore: String? = nil,
        contentAfter: String? = nil,
        metadata: [String: String]? = nil,
        conversationID: String? = nil,
        branch: String? = nil
    ) {
        let seq = store.nextSequenceNum()
        let snapshot = EditSnapshot(
            filePath: filePath,
            operation: operation,
            toolName: toolName,
            appID: appID,
            contentBefore: contentBefore,
            contentAfter: contentAfter,
            metadata: metadata,
            conversationID: conversationID ?? currentConversationID,
            sequenceNum: seq,
            branch: branch ?? currentBranch
        )
        store.record(snapshot)
    }
}
