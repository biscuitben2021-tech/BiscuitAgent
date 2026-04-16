import Foundation
import CryptoKit

// MARK: - Device Pairing Manager
// Manages PIN-based pairing and session tokens for cross-device local access.

struct PairedDevice: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    /// The raw token returned to the client at pairing time. Only populated
    /// transiently during the `pair()` call — NOT persisted to disk. On
    /// disk, we store `tokenHash` instead so a compromised JSON file does
    /// not leak usable bearer credentials.
    var pairingToken: String
    /// SHA-256 hash of the pairing token (hex-encoded). Persisted to disk
    /// instead of the raw token. Token validation compares the incoming
    /// token's hash against this value.
    var tokenHash: String
    var pairedAt: Date
    var lastSeen: Date

    init(name: String) {
        self.id = UUID()
        self.name = name
        let raw = PairedDevice.generateToken()
        self.pairingToken = raw
        self.tokenHash = PairedDevice.hashToken(raw)
        self.pairedAt = Date()
        self.lastSeen = Date()
    }

    private static func generateToken() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// One-way hash of a pairing token. Used for storage and comparison so
    /// the raw token never sits at rest on disk.
    static func hashToken(_ token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Codable (exclude raw pairingToken from disk)

    enum CodingKeys: String, CodingKey {
        case id, name, pairingToken, tokenHash, pairedAt, lastSeen
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        pairedAt = try c.decode(Date.self, forKey: .pairedAt)
        lastSeen = try c.decode(Date.self, forKey: .lastSeen)
        // Backward compat: old files have pairingToken but no tokenHash.
        // Migrate by hashing the legacy plaintext token, then clear it.
        let legacyToken = try c.decodeIfPresent(String.self, forKey: .pairingToken) ?? ""
        let existingHash = try c.decodeIfPresent(String.self, forKey: .tokenHash) ?? ""
        if !existingHash.isEmpty {
            tokenHash = existingHash
            pairingToken = "" // never expose raw token after load
        } else if !legacyToken.isEmpty {
            tokenHash = PairedDevice.hashToken(legacyToken)
            pairingToken = "" // migrated — clear plaintext
        } else {
            tokenHash = ""
            pairingToken = ""
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        // SECURITY: Write an empty string for pairingToken so the raw
        // credential never persists on disk. Only the hash is stored.
        try c.encode("", forKey: .pairingToken)
        try c.encode(tokenHash, forKey: .tokenHash)
        try c.encode(pairedAt, forKey: .pairedAt)
        try c.encode(lastSeen, forKey: .lastSeen)
    }
}

@MainActor
final class DevicePairingManager: ObservableObject {
    @Published var pairedDevices: [PairedDevice] = []
    @Published private(set) var currentPIN: String = ""

    private let storageURL: URL

    init() {
        self.storageURL = BiscuitsStorage.directory(named: "v2").appendingPathComponent("paired_devices.json")
        loadDevices()
        regeneratePIN()
    }

    // MARK: - PIN Management

    /// Generate a new 6-digit PIN.
    func regeneratePIN() {
        currentPIN = String(format: "%06d", Int.random(in: 0..<1_000_000))
    }

    /// Validate a PIN submitted by a phone.
    func validatePIN(_ pin: String) -> Bool {
        pin == currentPIN
    }

    // MARK: - Pairing

    /// Pair a new device. Returns the device with its pairing token.
    func pair(deviceName: String) -> PairedDevice {
        let device = PairedDevice(name: deviceName)
        pairedDevices.append(device)
        saveDevices()
        regeneratePIN() // Invalidate the used PIN
        return device
    }

    /// Unpair a device by ID.
    func unpair(deviceID: UUID) {
        pairedDevices.removeAll { $0.id == deviceID }
        saveDevices()
    }

    /// Check if a token belongs to a paired device. The incoming raw token
    /// is hashed and compared against the stored hash — the raw token is
    /// never kept on disk, so even a compromised paired_devices.json file
    /// cannot be used to authenticate.
    func isValidToken(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let hash = PairedDevice.hashToken(token)
        if let index = pairedDevices.firstIndex(where: { $0.tokenHash == hash }) {
            pairedDevices[index].lastSeen = Date()
            return true
        }
        return false
    }

    // MARK: - Persistence

    private func loadDevices() {
        guard let data = try? Data(contentsOf: storageURL),
              let devices = try? BiscuitsStorage.makeDecoder().decode([PairedDevice].self, from: data) else { return }
        pairedDevices = devices
        // Re-save immediately to persist any backward-compat migration
        // (legacy plaintext tokens are hashed and cleared on decode).
        // This ensures the raw tokens are scrubbed from disk on first load.
        saveDevices()
    }

    private func saveDevices() {
        guard let data = try? BiscuitsStorage.makeEncoder().encode(pairedDevices) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }
}
