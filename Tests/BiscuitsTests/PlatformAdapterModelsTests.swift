import XCTest
@testable import Biscuits

final class PlatformAdapterModelsTests: XCTestCase {

    // MARK: - PlatformMessage command parsing

    func testIsCommandRecognisedBySlashPrefix() {
        let msg = makeMessage(text: "/new")
        XCTAssertTrue(msg.isCommand)
        XCTAssertEqual(msg.commandName, "new")
        XCTAssertNil(msg.commandArgs)
    }

    func testCommandArgsExtraction() {
        let msg = makeMessage(text: "/status verbose all")
        XCTAssertEqual(msg.commandName, "status")
        XCTAssertEqual(msg.commandArgs, "verbose all")
    }

    func testNonCommandReturnsNilCommandName() {
        let msg = makeMessage(text: "hello there")
        XCTAssertFalse(msg.isCommand)
        XCTAssertNil(msg.commandName)
        XCTAssertNil(msg.commandArgs)
    }

    func testJustSlashIsCommandWithEmptyName() {
        // "/" splits to one empty token; commandName returns "" which is
        // technically nil-safe behaviour but exposes the surface.
        let msg = makeMessage(text: "/")
        XCTAssertTrue(msg.isCommand)
        // commandName is the first split component of "" (after dropFirst),
        // which is nil. Either nil or empty-string is acceptable.
        if let name = msg.commandName {
            XCTAssertTrue(name.isEmpty)
        }
    }

    // MARK: - PlatformFileKind classification

    func testFileKindFromImageExtensions() {
        for name in ["foo.png", "bar.JPG", "baz.heic", "qux.webp", "anim.gif"] {
            XCTAssertEqual(PlatformFileKind.fromFilename(name), .image, "\(name) should classify as image")
        }
    }

    func testFileKindFromAudioExtensions() {
        for name in ["a.mp3", "b.M4A", "c.wav", "d.ogg", "e.opus", "f.flac"] {
            XCTAssertEqual(PlatformFileKind.fromFilename(name), .audio, "\(name) should classify as audio")
        }
    }

    func testFileKindFromVideoExtensions() {
        for name in ["m.mp4", "n.mov", "o.webm", "p.mkv"] {
            XCTAssertEqual(PlatformFileKind.fromFilename(name), .video, "\(name) should classify as video")
        }
    }

    func testFileKindFallsBackToDocumentForUnknown() {
        XCTAssertEqual(PlatformFileKind.fromFilename("notes.txt"), .document)
        XCTAssertEqual(PlatformFileKind.fromFilename("data.parquet"), .document)
        XCTAssertEqual(PlatformFileKind.fromFilename("noext"), .document)
        XCTAssertEqual(PlatformFileKind.fromFilename("archive.zip"), .document)
    }

    func testMimeTypeForKnownExtensions() {
        XCTAssertEqual(PlatformFileKind.image.mimeType(for: "x.png"), "image/png")
        XCTAssertEqual(PlatformFileKind.image.mimeType(for: "y.jpg"), "image/jpeg")
        XCTAssertEqual(PlatformFileKind.document.mimeType(for: "doc.pdf"), "application/pdf")
        XCTAssertEqual(PlatformFileKind.audio.mimeType(for: "song.mp3"), "audio/mpeg")
        XCTAssertEqual(PlatformFileKind.video.mimeType(for: "clip.mp4"), "video/mp4")
    }

    func testMimeTypeFallsBackToOctetStreamForUnknown() {
        XCTAssertEqual(PlatformFileKind.document.mimeType(for: "weird.xyz"), "application/octet-stream")
        XCTAssertEqual(PlatformFileKind.document.mimeType(for: "noext"), "application/octet-stream")
    }

    // MARK: - PlatformAdapterStatus Codable round-trip

    func testAdapterStatusCodableRoundTrip() throws {
        let cases: [PlatformAdapterStatus] = [.disconnected, .connecting, .connected, .error]
        for status in cases {
            let data = try JSONEncoder().encode(status)
            let decoded = try JSONDecoder().decode(PlatformAdapterStatus.self, from: data)
            XCTAssertEqual(status, decoded)
        }
    }

    func testAdapterStatusRawValues() {
        XCTAssertEqual(PlatformAdapterStatus.disconnected.rawValue, "disconnected")
        XCTAssertEqual(PlatformAdapterStatus.connecting.rawValue, "connecting")
        XCTAssertEqual(PlatformAdapterStatus.connected.rawValue, "connected")
        XCTAssertEqual(PlatformAdapterStatus.error.rawValue, "error")
    }

    // MARK: - PlatformResponse construction

    func testPlatformResponseDefaults() {
        let resp = PlatformResponse(text: "hi", targetPlatform: "telegram", targetChatID: "c1")
        XCTAssertEqual(resp.text, "hi")
        XCTAssertEqual(resp.targetPlatform, "telegram")
        XCTAssertEqual(resp.targetChatID, "c1")
        XCTAssertNil(resp.replyToMessageID)
    }

    func testPlatformResponseWithReplyTarget() {
        let resp = PlatformResponse(
            text: "ack",
            targetPlatform: "discord",
            targetChatID: "ch",
            replyToMessageID: "msg-42"
        )
        XCTAssertEqual(resp.replyToMessageID, "msg-42")
    }

    // MARK: - Helpers

    private func makeMessage(text: String) -> PlatformMessage {
        PlatformMessage(
            platform: "telegram",
            platformUserID: "u",
            platformChatID: "c",
            platformMessageID: "m",
            text: text,
            attachments: [],
            replyToMessageID: nil,
            timestamp: Date(),
            userName: nil
        )
    }
}
