import Foundation

extension ChatViewModel {
    // MARK: - Export

    /// Result of an export attempt — surfaced via `lastExportResult` so the
    /// sidebar/header menu can show a transient confirmation toast.
    struct ExportFeedback: Identifiable, Equatable {
        let id = UUID()
        let success: Bool
        let message: String
    }

    /// Render `conversation` in `format` and persist it to
    /// `/root/Workspace/Exports/` via `WorkspaceOrganizer`. The actual write
    /// happens off the main actor; the result is published back through
    /// `lastExportResult` for the UI to display.
    func exportConversation(_ conversation: Conversation, format: ConversationStore.ExportFormat) {
        guard let organizer = workspaceOrganizer else {
            lastExportResult = ExportFeedback(success: false, message: "Workspace is not ready yet")
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let payload = try await self.conversationStore.export(id: conversation.id, format: format)
                let vmPath: String
                switch format {
                case .markdown, .json:
                    let text = String(data: payload.data, encoding: .utf8) ?? ""
                    vmPath = try await organizer.saveText(
                        kind: .export,
                        filename: payload.filename,
                        content: text
                    )
                case .pdf:
                    vmPath = try await organizer.save(
                        kind: .export,
                        filename: payload.filename,
                        data: payload.data
                    )
                }
                self.lastExportResult = ExportFeedback(
                    success: true,
                    message: "Exported to \(vmPath)"
                )
            } catch {
                self.lastExportResult = ExportFeedback(
                    success: false,
                    message: "Export failed: \(error.localizedDescription)"
                )
            }
        }
    }
}
