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
    /// Splits at paragraph boundaries first, then sentence boundaries, then hard limit.
    func splitMessage(_ text: String, maxLength: Int) -> [String] {
        guard text.count > maxLength else { return [text] }

        var chunks: [String] = []
        var remaining = text

        while !remaining.isEmpty {
            if remaining.count <= maxLength {
                chunks.append(remaining)
                break
            }

            // Try to split at a paragraph boundary
            let searchRange = remaining.prefix(maxLength)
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

            // Absolute last resort: hard split at max length
            let splitIndex = remaining.index(remaining.startIndex, offsetBy: maxLength)
            chunks.append(String(remaining[remaining.startIndex..<splitIndex]))
            remaining = String(remaining[splitIndex...])
        }

        return chunks.filter { !$0.isEmpty }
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
