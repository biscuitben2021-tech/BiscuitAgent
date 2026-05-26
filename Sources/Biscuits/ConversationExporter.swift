import Foundation
import AppKit
import PDFKit

// MARK: - Conversation Exporter

/// Pure rendering layer behind `ConversationStore.export(id:format:)`. Lives
/// here (not on the store) so the markdown/PDF code paths can be exercised
/// without a backing actor — and so PDFKit/AppKit imports stay out of the
/// data model.
///
/// Markdown reuses `ChatAutoSaver.renderMarkdown` so the on-disk auto-save
/// transcript and a one-click export look identical.
enum ConversationExporter {
    enum ExportError: Error {
        case pdfRenderFailed
    }

    // MARK: - Filename

    /// Build a filesystem-safe filename for an exported conversation. Uses the
    /// same date+slug shape as `ChatAutoSaver` so a user with both auto-save
    /// and a manual export sees consistent naming.
    static func filename(for conversation: Conversation, format: ConversationStore.ExportFormat) -> String {
        let date = filenameDateFormatter.string(from: conversation.createdAt)
        let slug = ChatAutoSaver.slugify(conversation.title)
        return "\(date)_\(slug).\(format.fileExtension)"
    }

    // MARK: - Sensitive content scrubbing

    /// Maximum length for tool result content in exports. Results longer than
    /// this are truncated to prevent sensitive data (file contents, command
    /// outputs, database results) from leaking through exports or phone sync.
    private static let maxToolResultLength = 2000

    /// Scrub a conversation for export by redacting potentially sensitive
    /// tool results. Returns a copy with tool results truncated and
    /// sensitive patterns masked. Since `AssistantMessage.toolResult` is
    /// immutable (`let`), we reconstruct messages that need scrubbing.
    ///
    /// Credentials-gated redaction: any message whose result came from a
    /// `Redactor.isCredentialsGatedTool` tool is redacted whole. We cannot
    /// identify the originating tool from `toolResult.content` alone, so we
    /// look at assistant `toolCalls` — the conversation history pairs calls
    /// with their results by ID.
    ///
    /// History-read redaction (April 2026 Task 3): `history_read` returns
    /// decrypted bodies of past conversations (pulled from the workspace
    /// Credentials vault). Those bodies live at rest only as AES-256-GCM
    /// sealed blobs under `<workspace>/Credentials/ChatHistory/`; any
    /// plaintext transcript we export from the current session must NOT
    /// leak that content sideways. The same policy covers browser, host,
    /// history diff/snapshot, and self-learn credential request tools.
    static func scrubSensitiveContent(_ conversation: Conversation) -> Conversation {
        var scrubbed = conversation

        // First pass: build a lookup from toolCallID → tool name so we can
        // identify credential-returning results in the second pass. The
        // same scan catches credential calls in earlier assistant turns
        // even when the call and the result message aren't adjacent.
        var toolNameByCallID: [String: String] = [:]
        for msg in conversation.messages {
            for call in msg.toolCalls ?? [] {
                toolNameByCallID[call.id] = call.name
            }
        }

        // Determine whether any credential-returning tool ever fired in
        // this conversation. Use the canonical `Redactor.isCredentialsGatedTool`
        // predicate so this stays in sync with every other persistence sink
        // (router, ReplayStore, ConversationSearchIndex, MemoryIngestionPipeline,
        // ContextCompactor, SkillReflector, SelfLearningCoordinator). The
        // hardcoded list used to drift — missing browseruse_evaluate,
        // history_diff, history_snapshot, self_learn_request_credential,
        // host_read_window, etc.
        let conversationTouchedCredentials: Bool = conversation.messages.contains { msg in
            (msg.toolCalls ?? []).contains { call in
                Redactor.isCredentialsGatedTool(call.name) && call.name != "credentials_list"
            }
        }

        scrubbed.messages = conversation.messages.map { msg -> AssistantMessage in
            // Always run the canonical token scrubber on text. This catches
            // sk-ant-…, ghp_…, AKIA…, JWTs, etc. regardless of whether the
            // conversation explicitly touched a credentials_* tool — a user
            // may have pasted a key by accident, or the model may have echoed
            // one back from a web fetch.
            var scrubbedText = Redactor.scrub(msg.text)

            // Wholesale replace assistant text if (a) the conversation
            // touched credentials AND (b) a sensitive pattern still hit after
            // scrub. The token scrubber catches modern access-token shapes;
            // the legacy keyword list catches PEM blocks and the
            // "password", "Authorization: Bearer" surface that doesn't
            // match a discrete token regex.
            if conversationTouchedCredentials, !scrubbedText.isEmpty {
                scrubbedText = Redactor.scrubOrRedactSensitiveText(
                    msg.text,
                    replacement: "[Assistant text redacted: conversation handled credentials and this reply matched a sensitive pattern]"
                )
            }

            var scrubbedReasoning = msg.reasoningContent.map(Redactor.scrub)
            if conversationTouchedCredentials, let reasoning = scrubbedReasoning, !reasoning.isEmpty {
                scrubbedReasoning = Redactor.scrubOrRedactSensitiveText(
                    msg.reasoningContent ?? "",
                    replacement: "[Reasoning redacted: conversation handled credentials and this trace matched a sensitive pattern]"
                )
            }
            let reasoningChanged = scrubbedReasoning != msg.reasoningContent

            // Always scrub outbound tool-call args through the canonical
            // Redactor. Non-gated tools keep their shape with nested tokens
            // scrubbed; credentials-gated tools drop arguments entirely.
            let scrubbedCalls: [ToolCall] = (msg.toolCalls ?? []).map { call in
                ToolCall(
                    id: call.id,
                    name: call.name,
                    arguments: Redactor.scrubToolCallArguments(
                        toolName: call.name,
                        arguments: call.arguments
                    )
                )
            }

            guard let toolResult = msg.toolResult else {
                let callsChanged = !scrubbedCalls.isEmpty
                    && zip(scrubbedCalls, msg.toolCalls ?? []).contains { $0.arguments != $1.arguments }
                if scrubbedText != msg.text || callsChanged || reasoningChanged {
                    return AssistantMessage(
                        id: msg.id,
                        role: msg.role,
                        text: scrubbedText,
                        toolCalls: callsChanged ? scrubbedCalls : msg.toolCalls,
                        toolResult: msg.toolResult,
                        timestamp: msg.timestamp,
                        metadata: msg.metadata,
                        reasoningContent: scrubbedReasoning,
                        provenance: msg.provenance
                    )
                }
                return msg
            }

            // Floor scrub on tool result content — catches API-key strings
            // returned from any tool (web_fetch result, terminal output, etc.)
            // independent of whether that tool is credentials-gated.
            var content = Redactor.scrub(toolResult.content)

            // Credentials-gated scrub — takes precedence over both pattern
            // and length checks so short cookies/passwords cannot slip
            // through just because they do not match a token regex.
            if let name = toolNameByCallID[toolResult.toolCallID],
               Redactor.isCredentialsGatedTool(name),
               name != "credentials_list" {
                content = "[Content redacted: \(name) tool result — credential-gated output is never exported]"
            } else if let name = toolNameByCallID[toolResult.toolCallID],
                      name.hasPrefix("contacts_") {
                // Tier 2 §2.2: Contacts results are PII (names, emails,
                // phone numbers, addresses). Redact wholesale in exports —
                // `contacts_search`, `contacts_get`, `contacts_by_email`
                // all return fields that belong in the user's address
                // book, not in an exported chat transcript.
                content = "[Content redacted: \(name) tool result — Contacts records contain PII and are never exported]"
            } else {
                // Check for sensitive patterns and redact
                content = Redactor.scrubOrRedactSensitiveText(
                    content,
                    replacement: "[Content redacted: contains sensitive data]"
                )
            }

            // Truncate long tool results
            if content.count > maxToolResultLength {
                content = String(content.prefix(maxToolResultLength))
                    + "\n... [truncated for export — \(toolResult.content.count) chars total]"
            }

            // Tool-role messages duplicate result content in `text` for UI
            // rendering and JSON persistence. Keep that mirror scrubbed too.
            let finalText = msg.role == .tool ? content : scrubbedText

            // If nothing changed, return the original message unchanged
            let toolCallsChanged = scrubbedCalls.count == (msg.toolCalls?.count ?? 0)
                && zip(scrubbedCalls, msg.toolCalls ?? []).contains { $0.arguments != $1.arguments }
            if content == toolResult.content && finalText == msg.text && !toolCallsChanged && !reasoningChanged { return msg }

            // Reconstruct the message with the scrubbed tool result + args.
            return AssistantMessage(
                id: msg.id,
                role: msg.role,
                text: finalText,
                toolCalls: scrubbedCalls.isEmpty ? msg.toolCalls : scrubbedCalls,
                toolResult: ToolResultPayload(
                    toolCallID: toolResult.toolCallID,
                    content: content,
                    isError: toolResult.isError
                ),
                timestamp: msg.timestamp,
                metadata: msg.metadata,
                reasoningContent: scrubbedReasoning,
                provenance: msg.provenance
            )
        }
        return scrubbed
    }

    // MARK: - Render

    static func render(_ conversation: Conversation, as format: ConversationStore.ExportFormat) async throws -> Data {
        let safe = scrubSensitiveContent(conversation)
        switch format {
        case .markdown:
            return Data(ChatAutoSaver.renderMarkdown(safe).utf8)
        case .json:
            return try BiscuitsStorage.makeEncoder().encode(safe)
        case .pdf:
            // AppKit drawing APIs (NSImage.lockFocus, NSGraphicsContext,
            // NSLayoutManager.drawGlyphs) must run on the main thread.
            // ConversationStore is an actor, so callers reach here on a
            // background cooperative thread — hop to MainActor.
            return try await MainActor.run { try renderPDF(safe) }
        }
    }

    // MARK: - PDF rendering

    /// Minimal PDF template: title page-style header, then each message in
    /// chronological order. Built by paginating an `NSAttributedString` into
    /// US Letter pages — keeps the dependency surface to PDFKit + AppKit and
    /// avoids pulling in a heavyweight layout library for what is a single
    /// "Export this conversation" button.
    private static func renderPDF(_ conversation: Conversation) throws -> Data {
        let attributed = makeAttributedTranscript(conversation)
        let pageSize = NSSize(width: 612, height: 792) // US Letter, 72 dpi
        let margin: CGFloat = 54
        let textRect = NSRect(
            x: margin,
            y: margin,
            width: pageSize.width - margin * 2,
            height: pageSize.height - margin * 2
        )

        // Build a PDFDocument page-by-page using NSImage as the drawing target.
        // Each page is one image-backed PDFPage so PDFView can scroll/search
        // without us writing a full Core Text typesetter from scratch.
        let textStorage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(size: textRect.size)
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        let document = PDFDocument()
        var glyphIndex = 0
        let glyphCount = layoutManager.numberOfGlyphs
        var pageIndex = 0

        // Hard cap so a runaway transcript can't loop forever — 500 pages is
        // far beyond any conversation a human will paste in here, but small
        // enough that PDFKit won't OOM.
        let maxPages = 500

        repeat {
            let pageImage = NSImage(size: pageSize)
            pageImage.lockFocus()
            NSColor.white.setFill()
            NSRect(origin: .zero, size: pageSize).fill()

            // Re-bind the container to the remaining glyph range so we draw
            // exactly one page worth of text per loop iteration.
            textContainer.size = textRect.size
            let glyphRange = layoutManager.glyphRange(for: textContainer)

            // We need to flip the y-coordinate because NSImage origin is
            // bottom-left while text layout is top-left.
            NSGraphicsContext.current?.saveGraphicsState()
            let origin = NSPoint(x: textRect.origin.x, y: pageSize.height - textRect.origin.y - textRect.height)
            layoutManager.drawBackground(forGlyphRange: glyphRange, at: origin)
            layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: origin)
            NSGraphicsContext.current?.restoreGraphicsState()
            pageImage.unlockFocus()

            guard let page = PDFPage(image: pageImage) else {
                throw ExportError.pdfRenderFailed
            }
            document.insert(page, at: pageIndex)
            pageIndex += 1

            // Advance past the glyphs we just drew. If the layout manager
            // didn't make any forward progress, bail out — otherwise we'd loop
            // forever on a glyph the container can't fit (e.g. an oversize
            // image attachment we don't yet handle).
            let nextGlyph = NSMaxRange(glyphRange)
            if nextGlyph <= glyphIndex { break }
            glyphIndex = nextGlyph

            // Remove the glyphs we already drew so the next call gives us the
            // next page. Build `remaining` from `textStorage` (the current,
            // already-truncated storage) — NOT from `attributed` (the original).
            // Using the original would reset to "after page 1" on every iteration,
            // producing duplicate pages 2..N.
            if glyphIndex < layoutManager.numberOfGlyphs {
                let charRange = layoutManager.characterRange(forGlyphRange: NSRange(location: 0, length: glyphIndex), actualGlyphRange: nil)
                let remaining = NSMutableAttributedString(attributedString: textStorage)
                remaining.deleteCharacters(in: NSRange(location: 0, length: charRange.location + charRange.length))
                textStorage.setAttributedString(remaining)
                glyphIndex = 0
            }
        } while glyphIndex < layoutManager.numberOfGlyphs && pageIndex < maxPages

        guard let data = document.dataRepresentation() else {
            throw ExportError.pdfRenderFailed
        }
        return data
    }

    private static func makeAttributedTranscript(_ conversation: Conversation) -> NSAttributedString {
        let result = NSMutableAttributedString()

        // Header — title + metadata block
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 20, weight: .bold),
            .foregroundColor: NSColor.labelColor
        ]
        let metaAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        result.append(NSAttributedString(string: conversation.title + "\n", attributes: titleAttrs))
        let dateString = displayDateFormatter.string(from: conversation.createdAt)
        result.append(NSAttributedString(string: "Started \(dateString)\n", attributes: metaAttrs))
        if let platform = conversation.sourcePlatform {
            result.append(NSAttributedString(string: "Source: \(platform)\n", attributes: metaAttrs))
        }
        result.append(NSAttributedString(string: "\n", attributes: metaAttrs))

        // Messages
        let roleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.tertiaryLabelColor
        ]
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.labelColor
        ]
        let codeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]

        for msg in conversation.messages {
            let label: String
            switch msg.role {
            case .user:      label = "USER"
            case .assistant: label = "ASSISTANT"
            case .system:    label = "SYSTEM"
            case .tool:      label = "TOOL"
            }
            let timestamp = displayDateFormatter.string(from: msg.timestamp)
            result.append(NSAttributedString(string: "\(label) · \(timestamp)\n", attributes: roleAttrs))

            let body = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                result.append(NSAttributedString(string: body + "\n", attributes: bodyAttrs))
            }
            if let toolResult = msg.toolResult {
                result.append(NSAttributedString(
                    string: "\(toolResult.isError ? "Tool error" : "Tool result"):\n\(toolResult.content)\n",
                    attributes: codeAttrs
                ))
            }
            result.append(NSAttributedString(string: "\n", attributes: bodyAttrs))
        }

        return result
    }

    // MARK: - Formatters

    private static let filenameDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let displayDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
}
