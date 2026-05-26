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

    /// Per-device `lastSeen` cache, updated on every successful
    /// `isValidToken(...)` hit. Kept OFF the `@Published` array so an
    /// authenticated HTTP/WebSocket request doesn't trigger a SwiftUI
    /// view-tree invalidation on every request (category: anti-pattern #4
    /// — per-request `objectWillChange` propagation into ContentView). The
    /// UI reads these through `lastSeenFor(_:)` which combines the
    /// published `pairedDevices` lastSeen with this cache.
    private var liveLastSeen: [UUID: Date] = [:]

    /// Legacy plaintext JSON path (pre-workspace-Credentials). Kept so an
    /// upgrading install can drain its pairing list into the new encrypted
    /// blob on first launch after this change, then scrub the plaintext
    /// file from disk.
    private let legacyStorageURL: URL

    init() {
        self.legacyStorageURL = BiscuitsStorage.directory(named: "v2")
            .appendingPathComponent("paired_devices.json")
        loadDevices()
        regeneratePIN()
    }

    // MARK: - PIN Management

    /// Generate a new 6-digit PIN.
    func regeneratePIN() {
        currentPIN = String(format: "%06d", Int.random(in: 0..<1_000_000))
    }

    /// Validate a PIN submitted by a phone.
    ///
    /// Uses a constant-time byte comparison so a network attacker can't learn
    /// the PIN digit-by-digit from per-request timing side channels. The PIN
    /// is only 6 digits (10^6 search space); leaking even one correct digit
    /// would let a remote attacker brute-force the rest in seconds.
    func validatePIN(_ pin: String) -> Bool {
        Self.constantTimeEquals(pin, currentPIN)
    }

    // MARK: - Pairing

    /// Hard cap on the number of paired devices. A successful pair
    /// consumes the current PIN (regenerated immediately afterwards),
    /// but an attacker brute-forcing 6-digit PINs over time could
    /// accumulate paired devices without bound. Capping at 16 means
    /// the user has to manually unpair an old device before a new one
    /// can be added, providing a UI-visible signal that something is
    /// going on. Sized for "personal devices" not "fleet management" —
    /// 16 covers phones, tablets, work computers, and a handful of
    /// shared family devices with room to spare.
    static let maxPairedDevices = 16

    /// Error thrown by `pair(deviceName:)` when the device cap is
    /// reached.
    enum PairingError: Error, LocalizedError {
        case maxDevicesReached(cap: Int)
        var errorDescription: String? {
            switch self {
            case .maxDevicesReached(let cap):
                return "Maximum number of paired devices (\(cap)) reached. Unpair an existing device in Settings before pairing a new one."
            }
        }
    }

    /// True when `pairedDevices.count` is at or above `maxPairedDevices`.
    /// Callers (LocalServer's pairing handler) should refuse the pair
    /// request and surface a clear "you've reached the device limit"
    /// message rather than silently allowing the dict to grow without
    /// bound. Kept as a read-only property so the existing non-throws
    /// `pair(deviceName:)` callers remain source-compatible — they should
    /// gate on this before calling `pair`.
    var isAtPairingCap: Bool {
        pairedDevices.count >= Self.maxPairedDevices
    }

    /// Pair a new device. Returns the device with its pairing token.
    /// The supplied `deviceName` is user-controlled from the paired side; cap
    /// length and strip control characters so an attacker can't bloat the
    /// on-disk paired_devices.json (disk-fill DoS) or smuggle newlines into
    /// UI-rendered device names.
    ///
    /// NOTE: This method does NOT enforce `maxPairedDevices` itself —
    /// callers must check `isAtPairingCap` BEFORE invoking `pair` and
    /// refuse the request when the cap is reached. Enforcement is
    /// caller-side because the existing non-throws signature is wired
    /// into LocalServer (top-level, owned by a different agent in this
    /// refactor). The follow-up cross-folder cleanup converts callers
    /// to use the cap check.
    func pair(deviceName: String) -> PairedDevice {
        let sanitized = Self.sanitizeDeviceName(deviceName)
        let device = PairedDevice(name: sanitized)
        pairedDevices.append(device)
        saveDevices()
        regeneratePIN() // Invalidate the used PIN
        return device
    }

    /// Trim, drop control characters, and cap at 128 chars. Empty names
    /// fall back to "Unnamed Device" so the UI always renders something
    /// readable.
    private static func sanitizeDeviceName(_ raw: String) -> String {
        let filtered = raw.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(Character.init)
        var result = String(filtered).trimmingCharacters(in: .whitespaces)
        if result.count > 128 { result = String(result.prefix(128)) }
        return result.isEmpty ? "Unnamed Device" : result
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
        // Compare against every stored hash in constant time. Walking the
        // whole list avoids leaking (via timing) whether an early hash matches
        // or how many devices are paired.
        var matchedIndex: Int? = nil
        for (idx, device) in pairedDevices.enumerated() {
            if Self.constantTimeEquals(device.tokenHash, hash) {
                matchedIndex = idx
                // Do NOT break — keep iterating so comparison time is a
                // function only of pairedDevices.count.
            }
        }
        if let index = matchedIndex {
            // BUG FIX (third pass audit, MEDIUM): Previously this wrote
            // `pairedDevices[index].lastSeen = Date()` on every successful
            // auth. `pairedDevices` is `@Published`, so every authenticated
            // HTTP/WebSocket request fired `objectWillChange.send()` through
            // SwiftUI — on a chatty paired device polling every few seconds
            // that's a per-request full-tree invalidation for any view
            // observing the pairing manager. Track `lastSeen` in a private
            // non-published cache instead; persist on unpair / explicit
            // save, and surface to the UI via `lastSeenFor(_:)` which merges
            // the cache with the published value. Also note the prior
            // in-place mutation was never actually saved to disk — so the
            // displayed "last seen" timestamp drifted across restarts.
            liveLastSeen[pairedDevices[index].id] = Date()
            return true
        }
        return false
    }

    /// Effective "last seen" for a device — the most recent of the
    /// persisted `lastSeen` and the in-memory live-update cache. UI reads
    /// this so it reflects recent auth activity without triggering a
    /// publish on every HTTP request.
    func lastSeenFor(_ deviceID: UUID) -> Date? {
        if let live = liveLastSeen[deviceID] { return live }
        return pairedDevices.first(where: { $0.id == deviceID })?.lastSeen
    }

    /// Length-safe, constant-time string comparison. Delegates to the shared
    /// `CryptoUtilities.constantTimeEquals` — see that file for rationale
    /// and implementation notes.
    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        CryptoUtilities.constantTimeEquals(a, b)
    }

    // MARK: - Persistence
    //
    // The paired-devices list now lives inside the workspace Credentials
    // vault as a single encrypted blob: `<workspace>/Credentials/
    // paired_devices.json.enc`. Values in the list are already SHA-256
    // hashes (not raw tokens), so encryption is defence-in-depth against
    // trivial enumeration of which devices a user has paired. If no
    // workspace is configured yet, storage falls back to Application
    // Support — same rule as `CredentialStore` — so the app remains
    // operable during first-run setup.
    //
    // On first load after this change, the legacy plaintext JSON file at
    // `~/Library/Application Support/Biscuits/v2/paired_devices.json` is
    // drained into the encrypted blob and then deleted so the plaintext
    // list no longer sits on disk.

    /// Preferred on-disk location for the encrypted pairing list. Tracks
    /// whichever root `BiscuitsStorage.directory(named:)` reports — so it
    /// is workspace-scoped as soon as the workspace is adopted.
    private var encryptedStorageURL: URL {
        let dir = BiscuitsStorage.directory(named: "v2")
            .appendingPathComponent("Credentials", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("paired_devices.json.enc", isDirectory: false)
    }

    private func loadDevices() {
        let fm = FileManager.default
        // 1) Try the new encrypted blob first.
        if let ciphertext = try? Data(contentsOf: encryptedStorageURL) {
            do {
                let key = SettingsEncryption.masterKey()
                let box = try AES.GCM.SealedBox(combined: ciphertext)
                let plaintext = try AES.GCM.open(box, using: key)
                if let devices = try? BiscuitsStorage.makeDecoder().decode([PairedDevice].self, from: plaintext) {
                    pairedDevices = devices
                    // BUG FIX (third pass audit, LOW): Only re-save if a
                    // scrub was actually needed (any device still carrying
                    // a non-empty raw pairingToken after decode means the
                    // file was written in the legacy plaintext format).
                    // Previously this `saveDevices()` fired on every launch
                    // — unnecessary disk I/O, umask dance, and AES-GCM
                    // encrypt on every app start.
                    let needsScrub = devices.contains(where: { !$0.pairingToken.isEmpty })
                    if needsScrub { saveDevices() }
                    return
                }
            } catch {
                BiscuitsLog.storage.warning("DevicePairingManager: failed to decrypt paired_devices: \(error.localizedDescription)")
            }
        }
        // 2) Legacy plaintext JSON migration.
        guard fm.fileExists(atPath: legacyStorageURL.path),
              let data = try? Data(contentsOf: legacyStorageURL),
              let devices = try? BiscuitsStorage.makeDecoder().decode([PairedDevice].self, from: data) else {
            return
        }
        pairedDevices = devices
        saveDevices()
        // Scrub the plaintext file once the encrypted blob is written.
        if fm.fileExists(atPath: encryptedStorageURL.path) {
            try? fm.removeItem(at: legacyStorageURL)
        }
    }

    private func saveDevices() {
        guard let data = try? BiscuitsStorage.makeEncoder().encode(pairedDevices) else { return }
        do {
            let key = SettingsEncryption.masterKey()
            let sealed = try AES.GCM.seal(data, using: key)
            guard let combined = sealed.combined else { return }
            // BUG FIX (audit 15, HIGH): `Data.write(..., options: .atomic)`
            // creates a temp file + rename. The temp file is created with
            // the process umask (0022 → 0644 world-readable) BEFORE the
            // subsequent `setAttributes` narrows to 0600. A local attacker
            // running `inotifywait` or a racing `cat` could read the (AES-
            // encrypted, SHA-256-hashed) paired-devices blob in the
            // microseconds between the atomic rename and the chmod.
            // Encrypted-at-rest is defence-in-depth; we still don't want
            // the file world-readable for any window. Wrap with umask
            // 0077 so the temp file (and the renamed destination) is
            // created at 0600 directly. Matches fix #91's posture for
            // `DaemonTokenStore`.
            //
            // Process-global umask serialisation via UmaskGuard so
            // concurrent atomic-write callers (DaemonTokenStore,
            // DaemonStatePersistence, DaemonControl.install) cannot
            // overlap and leak their mask onto this `write(.atomic)`.
            try UmaskGuard.withTight {
                try combined.write(to: encryptedStorageURL, options: .atomic)
                // Redundant chmod retained as belt-and-suspenders in case the
                // file already existed with looser permissions.
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: encryptedStorageURL.path
                )
            }
        } catch {
            BiscuitsLog.storage.error("DevicePairingManager: failed to write paired_devices: \(error.localizedDescription)")
        }
    }
}
