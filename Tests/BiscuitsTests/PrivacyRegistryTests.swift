import XCTest
@testable import Biscuits

/// Tests for PrivacyRegistry — the process-wide map of conversation privacy modes.
/// Priority: HIGH. If this fails, ephemeral/incognito data can leak to disk.
final class PrivacyRegistryTests: XCTestCase {

    private var registry: PrivacyRegistry!

    override func setUp() {
        registry = PrivacyRegistry()
    }

    // MARK: - Basic Registration

    func testUnregisteredIDReturnsNormal() {
        let id = UUID()
        XCTAssertEqual(registry.privacy(for: id), .normal)
    }

    func testRegisterEphemeral() {
        let id = UUID()
        registry.register(id, privacy: .ephemeral)
        XCTAssertEqual(registry.privacy(for: id), .ephemeral)
        XCTAssertTrue(registry.isPrivate(id))
        XCTAssertFalse(registry.isIncognito(id))
    }

    func testRegisterIncognito() {
        let id = UUID()
        registry.register(id, privacy: .incognito)
        XCTAssertEqual(registry.privacy(for: id), .incognito)
        XCTAssertTrue(registry.isPrivate(id))
        XCTAssertTrue(registry.isIncognito(id))
    }

    func testRegisterNormalClearsEntry() {
        let id = UUID()
        registry.register(id, privacy: .ephemeral)
        XCTAssertTrue(registry.isPrivate(id))

        registry.register(id, privacy: .normal)
        XCTAssertFalse(registry.isPrivate(id))
        XCTAssertEqual(registry.privacy(for: id), .normal)
    }

    func testUnregister() {
        let id = UUID()
        registry.register(id, privacy: .incognito)
        registry.unregister(id)
        XCTAssertEqual(registry.privacy(for: id), .normal)
        XCTAssertFalse(registry.isPrivate(id))
    }

    // MARK: - Nil Handling

    func testIsPrivateNilReturnsFalse() {
        XCTAssertFalse(registry.isPrivate(nil))
    }

    func testIsIncognitoNilReturnsFalse() {
        XCTAssertFalse(registry.isIncognito(nil))
    }

    // MARK: - String-Keyed

    func testIsPrivateWithValidUUIDString() {
        let id = UUID()
        registry.register(id, privacy: .ephemeral)
        XCTAssertTrue(registry.isPrivate(idString: id.uuidString))
    }

    func testIsPrivateWithInvalidString() {
        XCTAssertFalse(registry.isPrivate(idString: "not-a-uuid"))
    }

    func testIsPrivateWithNilString() {
        XCTAssertFalse(registry.isPrivate(idString: nil))
    }

    func testIsIncognitoWithValidString() {
        let id = UUID()
        registry.register(id, privacy: .incognito)
        XCTAssertTrue(registry.isIncognito(idString: id.uuidString))
    }

    func testIsIncognitoWithEphemeralReturnsFalse() {
        let id = UUID()
        registry.register(id, privacy: .ephemeral)
        XCTAssertFalse(registry.isIncognito(idString: id.uuidString))
    }

    // MARK: - Active Conversation

    func testSetActiveConversation() {
        let id = UUID()
        registry.register(id, privacy: .incognito)
        registry.setActiveConversation(id)
        XCTAssertTrue(registry.isActiveIncognito())
        XCTAssertTrue(registry.isActivePrivate())
    }

    func testSetActiveConversationNilClears() {
        let id = UUID()
        registry.register(id, privacy: .incognito)
        registry.setActiveConversation(id)
        XCTAssertTrue(registry.isActiveIncognito())

        registry.setActiveConversation(nil)
        XCTAssertFalse(registry.isActiveIncognito())
        XCTAssertFalse(registry.isActivePrivate())
    }

    func testActiveNormalIsNotPrivate() {
        let id = UUID()
        // Don't register (defaults to .normal)
        registry.setActiveConversation(id)
        XCTAssertFalse(registry.isActiveIncognito())
        XCTAssertFalse(registry.isActivePrivate())
    }

    func testActiveEphemeralIsPrivateNotIncognito() {
        let id = UUID()
        registry.register(id, privacy: .ephemeral)
        registry.setActiveConversation(id)
        XCTAssertTrue(registry.isActivePrivate())
        XCTAssertFalse(registry.isActiveIncognito())
    }

    // MARK: - Reset

    func testResetClearsEverything() {
        let id1 = UUID()
        let id2 = UUID()
        registry.register(id1, privacy: .incognito)
        registry.register(id2, privacy: .ephemeral)
        registry.setActiveConversation(id1)

        registry.reset()

        XCTAssertFalse(registry.isPrivate(id1))
        XCTAssertFalse(registry.isPrivate(id2))
        XCTAssertFalse(registry.isActiveIncognito())
    }

    // MARK: - Multiple Conversations

    func testMultipleConversationsIndependent() {
        let normal = UUID()
        let ephemeral = UUID()
        let incognito = UUID()

        registry.register(ephemeral, privacy: .ephemeral)
        registry.register(incognito, privacy: .incognito)

        XCTAssertFalse(registry.isPrivate(normal))
        XCTAssertTrue(registry.isPrivate(ephemeral))
        XCTAssertFalse(registry.isIncognito(ephemeral))
        XCTAssertTrue(registry.isPrivate(incognito))
        XCTAssertTrue(registry.isIncognito(incognito))
    }
}
