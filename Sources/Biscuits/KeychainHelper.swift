import Foundation
import Security

/// Thin wrapper around the macOS Keychain for storing API keys and OAuth tokens securely.
/// All items are stored under the app's bundle identifier with kSecClassGenericPassword.
final class KeychainHelper {
    static let shared = KeychainHelper()

    private let service: String

    init(service: String = "com.biscuits.app") {
        self.service = service
    }

    // MARK: - Save

    @discardableResult
    func save(key: String, data: Data) -> Bool {
        // Delete any existing item first
        delete(key: key)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]

        let status = SecItemAdd(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    @discardableResult
    func save(key: String, string: String) -> Bool {
        guard let data = string.data(using: .utf8) else { return false }
        return save(key: key, data: data)
    }

    // MARK: - Load

    func load(key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    func loadString(key: String) -> String? {
        guard let data = load(key: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Delete

    @discardableResult
    func delete(key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]

        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - Exists

    func exists(key: String) -> Bool {
        load(key: key) != nil
    }

    // MARK: - API Key Convenience

    func saveAPIKey(_ apiKey: String, for provider: String) {
        save(key: "api_key_\(provider)", string: apiKey)
    }

    func loadAPIKey(for provider: String) -> String? {
        loadString(key: "api_key_\(provider)")
    }

    func deleteAPIKey(for provider: String) {
        delete(key: "api_key_\(provider)")
    }
}
