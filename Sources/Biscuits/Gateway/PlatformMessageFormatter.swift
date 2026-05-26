import Foundation

// MARK: - Platform Message Formatter
// Converts between Biscuits AssistantMessage <-> PlatformMessage/PlatformResponse.
// Handles markdown dialect differences and message splitting per platform limits.

struct PlatformMessageFormatter {

    // MARK: - Inbound: Platform -> AssistantMessage

    func toAssistantMessage(_ msg: PlatformMessage) -> AssistantMessage {
        AssistantMessage(
            role: .user,
            text: msg.text,
            metadata: MessageMetadata(
                sourcePlatform: msg.platform,
                platformMessageID: msg.platformMessageID
            )
        )
    }

    // MARK: - Outbound: AssistantMessage -> Platform text

    /// Extract the displayable text from an assistant message, stripping tool call details.
    func formatForPlatform(_ message: AssistantMessage, platform: String) -> String {
        var text = message.text

        // Strip empty or whitespace-only responses
        if text.trimmedBiscuitsValue.isEmpty {
            return "(No response)"
        }

        // Convert markdown dialect
        text = convertMarkdown(text, to: platform)

        return text
    }

    /// Format a full conversation response (may include multiple assistant messages after tool calls).
    func formatResponse(messages: [AssistantMessage], platform: String) -> String {
        let assistantMessages = messages.filter { $0.role == .assistant && !$0.text.trimmedBiscuitsValue.isEmpty }
        guard let lastAssistant = assistantMessages.last else {
            return "(No response)"
        }
        return formatForPlatform(lastAssistant, platform: platform)
    }

    // MARK: - Message Splitting

    /// Split a long message into chunks that fit within the platform's character limit.
    ///
    /// Telegram (4096) and Discord (2000) specify their caps in **UTF-16 code
    /// units**, not Swift grapheme clusters. A message that has `text.count`
    /// below the limit can still be rejected if it contains emoji,
    /// combining marks, or astral-plane characters, because each extended
    /// grapheme can occupy 2+ UTF-16 units. We therefore measure length with
    /// `.utf16.count` throughout and still slice on `String.Index` boundaries
    /// so we never cut mid-grapheme.
    func splitMessage(_ text: String, maxLength: Int) -> [String] {
        guard text.utf16.count > maxLength else { return [text] }

        var chunks: [String] = []
        var remaining = text

        while !remaining.isEmpty {
            if remaining.utf16.count <= maxLength {
                chunks.append(remaining)
                break
            }

            // Compute the largest prefix whose UTF-16 length <= maxLength. We
            // step backwards grapheme-by-grapheme from an upper bound, so the
            // resulting `searchRange` is a safe substring to split within.
            let searchRange = Self.largestPrefixUnderUTF16Limit(of: remaining, limit: maxLength)

            // Try to split at a paragraph boundary
            if let paraRange = searchRange.range(of: "\n\n", options: .backwards) {
                let chunk = String(remaining[remaining.startIndex..<paraRange.lowerBound])
                chunks.append(chunk.trimmedBiscuitsValue)
                remaining = String(remaining[paraRange.upperBound...]).trimmedBiscuitsValue
                continue
            }

            // Try to split at a single newline
            if let splitIndex = searchRange.lastIndex(of: Character("\n")) {
                let chunk = String(remaining[remaining.startIndex...splitIndex])
                chunks.append(chunk.trimmedBiscuitsValue)
                remaining = String(remaining[remaining.index(after: splitIndex)...]).trimmedBiscuitsValue
                continue
            }

            // Try to split at a sentence boundary
            if let splitIndex = searchRange.lastIndex(of: ".") {
                let nextIndex = remaining.index(after: splitIndex)
                let chunk = String(remaining[remaining.startIndex..<nextIndex])
                chunks.append(chunk.trimmedBiscuitsValue)
                remaining = String(remaining[nextIndex...]).trimmedBiscuitsValue
                continue
            }

            // Hard split at a space boundary
            if let splitIndex = searchRange.lastIndex(of: " ") {
                let chunk = String(remaining[remaining.startIndex..<splitIndex])
                chunks.append(chunk)
                remaining = String(remaining[remaining.index(after: splitIndex)...])
                continue
            }

            // Absolute last resort: hard split at the prefix boundary we
            // already computed to satisfy the UTF-16 limit.
            // BUG FIX: if `searchRange` is empty (single grapheme wider than
            // the UTF-16 limit — pathological but possible with a giant emoji
            // composition), `splitIndex == remaining.startIndex` and the
            // assignment to `remaining` would not advance, infinite-looping
            // and saturating the main actor. Skip past the first character
            // when this happens so we always make forward progress.
            var splitIndex = searchRange.endIndex
            if splitIndex == remaining.startIndex {
                splitIndex = remaining.index(after: remaining.startIndex)
            }
            chunks.append(String(remaining[remaining.startIndex..<splitIndex]))
            remaining = String(remaining[splitIndex...])
        }

        return chunks.filter { !$0.isEmpty }
    }

    /// Returns the largest prefix substring of `text` whose UTF-16 length is
    /// <= `limit`. Never cuts a grapheme cluster — walks back to the previous
    /// `Character` boundary if the hard UTF-16 offset would land mid-grapheme.
    private static func largestPrefixUnderUTF16Limit(of text: String, limit: Int) -> Substring {
        if text.utf16.count <= limit { return Substring(text) }
        // Start at the UTF-16 offset and map it to a String.Index. If that
        // index is not aligned to a Character boundary (e.g., split a surrogate
        // pair or a grapheme cluster), walk back one grapheme at a time.
        let utf16 = text.utf16
        let targetUTF16 = utf16.index(utf16.startIndex, offsetBy: limit)
        var idx: String.Index = targetUTF16.samePosition(in: text) ?? text.startIndex
        // Walk back until we either land on startIndex or a valid Character
        // boundary that yields a prefix still within the UTF-16 limit.
        while idx > text.startIndex {
            let slice = text[text.startIndex..<idx]
            if slice.utf16.count <= limit { return slice }
            idx = text.index(before: idx)
        }
        return text[text.startIndex..<text.startIndex]
    }

    // MARK: - Markdown Conversion

    /// Convert standard markdown to platform-specific flavor.
    func convertMarkdown(_ text: String, to platform: String) -> String {
        switch platform {
        case "telegram":
            return convertToTelegramMarkdown(text)
        case "discord":
            return text // Discord supports standard markdown
        case "slack":
            return convertToSlackMarkdown(text)
        case "whatsapp":
            return convertToWhatsAppMarkdown(text)
        default:
            return text
        }
    }

    // Telegram uses MarkdownV2 with different escaping rules.
    // For simplicity, we convert to Telegram's HTML mode instead.
    private func convertToTelegramMarkdown(_ text: String) -> String {
        // Telegram's MarkdownV2 requires escaping many special characters.
        // It's simpler to just pass through standard markdown — Telegram
        // handles basic *bold*, _italic_, `code`, ```pre``` natively.
        text
    }

    // Slack uses mrkdwn (its own markdown variant)
    private func convertToSlackMarkdown(_ text: String) -> String {
        var result = text
        // Bold: **text** -> *text*
        result = result.replacingOccurrences(
            of: "\\*\\*(.+?)\\*\\*",
            with: "*$1*",
            options: .regularExpression
        )
        // Italic: _text_ stays the same in Slack
        // Code blocks: ```lang\n -> ```\n (Slack doesn't support language hints)
        result = result.replacingOccurrences(
            of: "```\\w+\\n",
            with: "```\n",
            options: .regularExpression
        )
        return result
    }

    // WhatsApp supports limited markdown
    private func convertToWhatsAppMarkdown(_ text: String) -> String {
        var result = text
        // Bold: **text** -> *text*
        result = result.replacingOccurrences(
            of: "\\*\\*(.+?)\\*\\*",
            with: "*$1*",
            options: .regularExpression
        )
        // Code blocks: ``` -> ``` (WhatsApp supports these)
        // Inline code: `code` -> ```code``` in WhatsApp
        // Actually WhatsApp now supports `code` natively, so leave it
        return result
    }
}
