import XCTest
@testable import Biscuits

/// Codable round-trip + value-semantics tests for the pure model structs in
/// `Sources/Biscuits/AgentNetwork/`:
///   - `NetworkMessage`
///   - `NetworkMessageDirection`
///   - `AgentNetworkPeerConfig`
///   - `AgentNetworkPeerRole`
///   - `AgentNetworkPeerPermissions`
///
/// These models are persisted in the settings JSON and exchanged between
/// versions of the app, so a silent encode/decode mismatch would manifest as
/// peers disappearing from the settings panel or inbox messages dropping their
/// metadata. Tests verify exact field preservation across a JSON round trip.
final class NetworkMessageCodableTests: XCTestCase {

    // MARK: - NetworkMessage

    func testNetworkMessage_roundTripPreservesAllFields() throws {
        let original = NetworkMessage(
            id: UUID(),
            direction: .incoming,
            peerID: UUID(),
            text: "Hello peer 🌟",
            filePath: "/workspace/foo.txt",
            fileName: "foo.txt",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            platformMessageID: "telegram-msg-42"
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let data = try encoder.encode(original)
        let decoded = try decoder.decode(NetworkMessage.self, from: data)

        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.direction, .incoming)
        XCTAssertEqual(decoded.peerID, original.peerID)
        XCTAssertEqual(decoded.text, original.text)
        XCTAssertEqual(decoded.filePath, original.filePath)
        XCTAssertEqual(decoded.fileName, original.fileName)
        XCTAssertEqual(decoded.timestamp, original.timestamp)
        XCTAssertEqual(decoded.platformMessageID, original.platformMessageID)
    }

    func testNetworkMessage_outgoingDirection() throws {
        let original = NetworkMessage(
            direction: .outgoing,
            peerID: UUID(),
            text: "Reply"
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(NetworkMessage.self, from: data)
        XCTAssertEqual(decoded.direction, .outgoing)
    }

    func testNetworkMessage_optionalFieldsRoundTripAsNil() throws {
        // All-optional-nil case — the defaults from the convenience init.
        let original = NetworkMessage(
            direction: .incoming,
            peerID: UUID(),
            text: "no attachments"
        )
        XCTAssertNil(original.filePath)
        XCTAssertNil(original.fileName)
        XCTAssertNil(original.platformMessageID)

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(NetworkMessage.self, from: data)
        XCTAssertNil(decoded.filePath)
        XCTAssertNil(decoded.fileName)
        XCTAssertNil(decoded.platformMessageID)
        XCTAssertEqual(decoded.text, "no attachments")
    }

    func testNetworkMessageDirection_rawValues() {
        // The raw string is the wire format; keep it stable.
        XCTAssertEqual(NetworkMessageDirection.incoming.rawValue, "incoming")
        XCTAssertEqual(NetworkMessageDirection.outgoing.rawValue, "outgoing")
        XCTAssertEqual(NetworkMessageDirection(rawValue: "incoming"), .incoming)
        XCTAssertEqual(NetworkMessageDirection(rawValue: "outgoing"), .outgoing)
        XCTAssertNil(NetworkMessageDirection(rawValue: "sideways"))
    }

    // MARK: - AgentNetworkPeerConfig

    func testAgentNetworkPeerConfig_roundTripPreservesAllFields() throws {
        var perms = AgentNetworkPeerPermissions()
        perms.canSendMessages = true
        perms.canSendFiles = true
        perms.canShareCode = false
        perms.canSharePaths = true
        perms.canReceiveMessages = true
        perms.canReceiveFiles = false
        perms.maxMessageLength = 2000

        let original = AgentNetworkPeerConfig(
            id: UUID(),
            displayName: "Alice",
            platform: "telegram",
            identifier: "@alice",
            role: .client,
            permissions: perms,
            isActive: true
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AgentNetworkPeerConfig.self, from: data)

        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.displayName, "Alice")
        XCTAssertEqual(decoded.platform, "telegram")
        XCTAssertEqual(decoded.identifier, "@alice")
        XCTAssertEqual(decoded.role, .client)
        XCTAssertEqual(decoded.permissions.maxMessageLength, 2000)
        XCTAssertTrue(decoded.permissions.canSendFiles)
        XCTAssertFalse(decoded.permissions.canShareCode)
        XCTAssertTrue(decoded.isActive)
    }

    func testAgentNetworkPeerConfig_defaultInitMatchesDocumentedDefaults() {
        let config = AgentNetworkPeerConfig(
            displayName: "Bob",
            platform: "slack",
            identifier: "C-456"
        )
        XCTAssertEqual(config.role, .collaborator)
        XCTAssertTrue(config.isActive)
        XCTAssertTrue(config.permissions.canSendMessages)
        XCTAssertFalse(config.permissions.canSendFiles)
        XCTAssertFalse(config.permissions.canShareCode)
        XCTAssertFalse(config.permissions.canSharePaths)
        XCTAssertTrue(config.permissions.canReceiveMessages)
        XCTAssertFalse(config.permissions.canReceiveFiles)
        XCTAssertEqual(config.permissions.maxMessageLength, 0)
    }

    // MARK: - AgentNetworkPeerRole

    func testAgentNetworkPeerRole_allCasesRoundTrip() throws {
        for role in AgentNetworkPeerRole.allCases {
            let data = try JSONEncoder().encode(role)
            let decoded = try JSONDecoder().decode(AgentNetworkPeerRole.self, from: data)
            XCTAssertEqual(decoded, role, "Role \(role) failed Codable round trip")
        }
    }

    func testAgentNetworkPeerRole_rawValuesStable() {
        // The raw string IS the wire format and is also what gets read back from
        // user-edited settings JSON. Keep it stable across releases.
        XCTAssertEqual(AgentNetworkPeerRole.client.rawValue, "client")
        XCTAssertEqual(AgentNetworkPeerRole.collaborator.rawValue, "collaborator")
        XCTAssertEqual(AgentNetworkPeerRole.observer.rawValue, "observer")
    }

    func testAgentNetworkPeerRole_displayMetadataNotEmpty() {
        for role in AgentNetworkPeerRole.allCases {
            XCTAssertFalse(role.displayName.isEmpty, "\(role) has empty displayName")
            XCTAssertFalse(role.description.isEmpty, "\(role) has empty description")
        }
    }

    // MARK: - AgentNetworkPeerPermissions

    func testAgentNetworkPeerPermissions_defaultsLockedDown() {
        // The defaults are deliberately conservative: allow text in/out, but
        // EVERY file/code/path channel ships off. Confirm this hasn't drifted.
        let perms = AgentNetworkPeerPermissions()
        XCTAssertTrue(perms.canSendMessages)
        XCTAssertTrue(perms.canReceiveMessages)
        XCTAssertFalse(perms.canSendFiles)
        XCTAssertFalse(perms.canShareCode)
        XCTAssertFalse(perms.canSharePaths)
        XCTAssertFalse(perms.canReceiveFiles)
        XCTAssertEqual(perms.maxMessageLength, 0)
    }

    func testAgentNetworkPeerPermissions_roundTrip() throws {
        var original = AgentNetworkPeerPermissions()
        original.canSendMessages = false
        original.canSendFiles = true
        original.canShareCode = true
        original.canSharePaths = true
        original.canReceiveMessages = false
        original.canReceiveFiles = true
        original.maxMessageLength = 4096

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AgentNetworkPeerPermissions.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    // MARK: - PeerConnectionStatus

    func testPeerConnectionStatus_isConnected() {
        XCTAssertFalse(PeerConnectionStatus.disconnected.isConnected)
        XCTAssertFalse(PeerConnectionStatus.connecting.isConnected)
        XCTAssertTrue(PeerConnectionStatus.connected.isConnected)
        XCTAssertFalse(PeerConnectionStatus.error("boom").isConnected)
    }

    func testPeerConnectionStatus_displayNames() {
        XCTAssertEqual(PeerConnectionStatus.disconnected.displayName, "Disconnected")
        XCTAssertEqual(PeerConnectionStatus.connecting.displayName, "Connecting")
        XCTAssertEqual(PeerConnectionStatus.connected.displayName, "Connected")
        XCTAssertEqual(PeerConnectionStatus.error("oops").displayName, "Error: oops")
    }
}
