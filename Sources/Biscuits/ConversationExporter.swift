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

    /// Patterns that suggest sensitive content in tool results.
    private static let sensitivePatterns: [String] = [
        "-----BEGIN", "-----END",          // PEM keys / certificates
        "PRIVATE KEY", "SECRET",
        "password", "passwd", "api_key", "apikey", "token",
        "AWS_SECRET", "AWS_ACCESS",
        "Authorization: Bearer",
    ]

    /// Scrub a conversation for export by redacting potentially sensitive
    /// tool results. Returns a copy with tool results truncated and
    /// sensitive patterns masked. Since `AssistantMessage.toolResult` is
    /// immutable (`let`), we reconstruct messages that need scrubbing.
    static func scrubSensitiveContent(_ conversation: Conversation) -> Conversation {
        var scrubbed = conversation
        scrubbed.messages = conversation.messages.map { msg in
            guard let toolResult = msg.toolResult else { return msg }

            var content = toolResult.content
            // Check for sensitive patterns and redact
            let lowerContent = content.lowercased()
            for pattern in sensitivePatterns {
                if lowerContent.contains(pattern.lowercased()) {
                    content = "[Content redacted: contains sensitive data (\(pattern))]"
                    break
                }
            }
            // Truncate long tool results
            if content.count > maxToolResultLength {
                content = String(content.prefix(maxToolResultLength))
                    + "\n... [truncated for export — \(toolResult.content.count) chars total]"
            }

            // If nothing changed, return the original message unchanged
            if content == toolResult.content { return msg }

            // Reconstruct the message with the scrubbed tool result
            return AssistantMessage(
                id: msg.id,
                role: msg.role,
                text: msg.text,
                toolCalls: msg.toolCalls,
                toolResult: ToolResultPayload(
                    toolCallID: toolResult.toolCallID,
                    content: content,
                    isError: toolResult.isError
                ),
                timestamp: msg.timestamp,
                metadata: msg.metadata
            )
        }
        return scrubbed
    }

    // MARK: - Render

    static func render(_ conversation: Conversation, as format: ConversationStore.ExportFormat) throws -> Data {
        let safe = scrubSensitiveContent(conversation)
        switch format {
        case .markdown:
            return Data(ChatAutoSaver.renderMarkdown(safe).utf8)
        case .json:
            return try BiscuitsStorage.makeEncoder().encode(safe)
        case .pdf:
            return try renderPDF(safe)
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
            // next page. Easiest way is to swap the text storage on each pass.
            if glyphIndex < glyphCount {
                let remaining = NSMutableAttributedString(attributedString: attributed)
                let charRange = layoutManager.characterRange(forGlyphRange: NSRange(location: 0, length: glyphIndex), actualGlyphRange: nil)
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
