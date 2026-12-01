import Foundation
#if canImport(Security)
import Security

/// Generic-password items under the service "site.ai-gym.connection", one per connection Id.
enum KeychainStore {
    static let service = "site.ai-gym.connection"
    static let available = true

    static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id]
    }

    static func read(_ id: String) -> String? {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ id: String, _ key: String) {
        delete(id)
        var q = query(id)
        q[kSecValueData as String] = Data(key.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete(_ id: String) { SecItemDelete(query(id) as CFDictionary) }
}
#else
/// No keychain on this platform (used only for Linux contract checks): keys stay in memory.
enum KeychainStore {
    static let available = false
    static func read(_ id: String) -> String? { nil }
    static func write(_ id: String, _ key: String) {}
    static func delete(_ id: String) {}
}
#endif
