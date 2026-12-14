import Foundation
import Security

/// Per-Mac device secrets, issued at pairing, kept only in this iPad's
/// Keychain. They key every later session and never cross the network.
enum DeviceSecretStore {
    private static let service = "com.burinlabs.companion.secret"

    static func secret(forHost host: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: host,
            kSecReturnData as String: true
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    /// Returns false when the Keychain did not keep the secret.
    @discardableResult
    static func save(_ secret: Data, forHost host: String) -> Bool {
        remove(forHost: host)
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: host,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: secret
        ]
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    /// Removes the secret only while it is still `secret`, so an older
    /// attempt's cleanup cannot delete a newer pairing with the same Mac.
    static func removeIfMatches(_ secret: Data, forHost host: String) {
        guard self.secret(forHost: host) == secret else { return }
        remove(forHost: host)
    }

    static func remove(forHost host: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: host
        ]
        SecItemDelete(query as CFDictionary)
    }
}
