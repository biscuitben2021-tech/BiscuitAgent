import Foundation

// MARK: - Platform Adapter Protocol
// Defines the contract every chat platform adapter must implement.
// Each adapter handles a single platform (Telegram, Discord, Slack, etc.)
// and normalizes messages into the common PlatformMessage format.
//
// NOTE (Swift 6 migration): Under Swift 6 strict concurrency, adapters that
// store the `onMessage` callback and call it from non-isolated contexts should
// be audited. The callback is `@Sendable` but the adapters themselves are
// `final class` (reference types) without `Sendable` conformance. The
// `[weak self]` in Tasks that cross isolation boundaries is technically
// a violation if `self` is not Sendable.
//
// TODO(Swift 6): When migrating to Swift 6 strict concurrency, either:
// 1. Convert adapter implementations to `actor` types, OR
// 2. Add `@unchecked Sendable` conformance with documented synchronization
//    invariants for each adapter's mutable state.
// The current code works correctly because all adapters hop to @MainActor
// for their callback dispatch, but the compiler will flag this under strict
// concurrency checking.

@preconcurrency
protocol PlatformAdapter: AnyObject {
    /// Unique identifier: "telegram", "discord", "slack", "whatsapp"
    var platformID: String { get }

    /// Human-readable name for settings UI
    var displayName: String { get }

    /// Current connection status
    var status: PlatformAdapterStatus { get }

    /// Whether this adapter needs a public webhook URL (vs. polling/WebSocket)
    var requiresWebhook: Bool { get }

    /// Whether the platform supports editing sent messages (for streaming updates)
    var supportsMessageEditing: Bool { get }

    /// Maximum characters per message on this platform
    var maxMessageLength: Int { get }

    /// Markdown flavor: "standard", "telegram", "discord", "slack", "none"
    var markdownFlavor: String { get }

    /// Start the adapter. webhookURL is provided if requiresWebhook is true.
    /// onMessage is called for each incoming message from the platform.
    func start(webhookURL: String?,
               onMessage: @escaping @Sendable (PlatformMessage) async -> Void) async throws

    /// Gracefully shut down the adapter.
    func stop() async

    /// Send a text message to a platform chat. Returns the sent message ID.
    func sendMessage(chatID: String, text: String) async throws -> String

    /// Edit a previously sent message (for streaming updates).
    func editMessage(id: String, chatID: String, newText: String) async throws

    /// Send a typing/action indicator to show the agent is working.
    func sendTypingIndicator(chatID: String) async throws

    /// Whether this adapter implements file uploads. The gateway uses this to
    /// decide whether to attempt artifact delivery at all — saves a useless
    /// try-catch on platforms that don't support it.
    var supportsFileAttachments: Bool { get }

    /// Send a file artifact produced by the agent (image, document, audio, etc.)
    /// back to the user. Callers MUST resolve `fileURL` via
    /// `WorkspaceHandle.resolveSubpath` before calling this — adapters trust
    /// the URL is workspace-contained and do not re-validate. `caption` is
    /// rendered as a caption on platforms that support one (Telegram,
    /// Discord, Slack, WhatsApp); ignored otherwise.
    /// Default implementation is a no-op so platforms can opt in.
    func sendFile(chatID: String, fileURL: URL, caption: String?, kind: PlatformFileKind) async throws

    /// Validate that stored credentials are working.
    func testConnection() async throws -> Bool
}

// Default implementations for optional capabilities
extension PlatformAdapter {
    func editMessage(id: String, chatID: String, newText: String) async throws {
        // No-op for platforms that don't support editing
    }

    func sendTypingIndicator(chatID: String) async throws {
        // No-op by default
    }

    var supportsFileAttachments: Bool { false }

    func sendFile(chatID: String, fileURL: URL, caption: String?, kind: PlatformFileKind) async throws {
        // No-op default — opt-in per adapter.
    }
}

// MARK: - File Kind

/// Coarse classification of an outbound file artifact. The gateway picks one
/// based on the file extension and the adapter maps it to its native upload
/// type (Telegram sendPhoto vs sendDocument, etc.). We don't expose MIME
/// types directly because platform APIs route on the kind (photo / video /
/// document) more than on the precise MIME.
enum PlatformFileKind: Sendable, Equatable {
    case image      // PNG/JPG/GIF/WebP/HEIC
    case audio      // MP3/M4A/WAV/Ogg
    case video      // MP4/MOV/WebM
    case document   // Anything else (PDF, txt, code, archives)

    /// Best-effort classification from a filename. Bias is towards
    /// `.document` for unknown extensions so the agent's outputs are always
    /// delivered, even at the cost of a generic preview.
    static func fromFilename(_ name: String) -> PlatformFileKind {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif":
            return .image
        case "mp3", "m4a", "wav", "ogg", "oga", "opus", "flac", "aac":
            return .audio
        case "mp4", "mov", "webm", "mkv", "avi", "m4v":
            return .video
        default:
            return .document
        }
    }

    /// Best-effort MIME type for HTTP multipart uploads. Used by adapters
    /// (WhatsApp, WeCom) whose APIs need an explicit Content-Type on the
    /// upload form-part.
    func mimeType(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "png":  return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif":  return "image/gif"
        case "webp": return "image/webp"
        case "pdf":  return "application/pdf"
        case "mp3":  return "audio/mpeg"
        case "m4a":  return "audio/mp4"
        case "wav":  return "audio/wav"
        case "ogg", "oga", "opus": return "audio/ogg"
        case "mp4", "m4v":  return "video/mp4"
        case "mov":  return "video/quicktime"
        case "webm": return "video/webm"
        case "txt", "md", "log", "csv": return "text/plain"
        case "json": return "application/json"
        case "zip":  return "application/zip"
        case "tar":  return "application/x-tar"
        case "gz", "tgz": return "application/gzip"
        default:     return "application/octet-stream"
        }
    }
}

// MARK: - Adapter Status

enum PlatformAdapterStatus: String, Codable, Equatable {
    case disconnected
    case connecting
    case connected
    case error
}

// MARK: - Platform Message (Inbound)

struct PlatformMessage: Sendable {
    let platform: String
    let platformUserID: String
    let platformChatID: String
    let platformMessageID: String
    let text: String
    let attachments: [PlatformAttachment]
    let replyToMessageID: String?
    let timestamp: Date
    let userName: String?

    /// Returns true if this is a bot command (starts with /)
    var isCommand: Bool { text.hasPrefix("/") }

    /// Extracts the command name (e.g., "/new" -> "new")
    var commandName: String? {
        guard isCommand else { return nil }
        let parts = text.dropFirst().split(separator: " ", maxSplits: 1)
        return parts.first.map(String.init)
    }

    /// Extracts the command arguments (everything after the command name)
    var commandArgs: String? {
        guard isCommand else { return nil }
        let parts = text.dropFirst().split(separator: " ", maxSplits: 1)
        return parts.count > 1 ? String(parts[1]) : nil
    }
}

// MARK: - Platform Attachment

struct PlatformAttachment: Sendable {
    enum AttachmentType: String, Sendable {
        case image, file, audio, video
    }

    let type: AttachmentType
    let url: String?
    let data: Data?
    let mimeType: String
    let fileName: String?
}

// MARK: - Platform Response (Outbound)

struct PlatformResponse: Sendable {
    let text: String
    let targetPlatform: String
    let targetChatID: String
    let replyToMessageID: String?

    init(text: String, targetPlatform: String, targetChatID: String, replyToMessageID: String? = nil) {
        self.text = text
        self.targetPlatform = targetPlatform
        self.targetChatID = targetChatID
        self.replyToMessageID = replyToMessageID
    }
}

// MARK: - Active Platform Request (tracks in-flight requests for streaming)

struct ActivePlatformRequest {
    let platform: String
    let chatID: String
    let conversationID: UUID
    let replyToMessageID: String?
    var sentMessageID: String?
}
