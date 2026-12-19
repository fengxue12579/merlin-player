import Foundation
import Security

// P0-2：凭据只进 Keychain。get 时自动迁移 UserDefaults 旧明文并删除旧键，
// 迁移失败（Keychain 写不进）保留旧值不丢账号，下次再试。
enum CredentialStore {
    private static let service = "com.merlin.player.credentials"

    static func get(_ key: String) -> String? {
        if let v = keychainRead(key), !v.isEmpty { return v }
        if let legacy = UserDefaults.standard.string(forKey: key), !legacy.isEmpty {
            if keychainWrite(key, legacy) {
                UserDefaults.standard.removeObject(forKey: key)
            }
            return legacy
        }
        return nil
    }

    @discardableResult
    static func set(_ key: String, _ value: String) -> Bool {
        if value.isEmpty { delete(key); return true }
        let ok = keychainWrite(key, value)
        if ok { UserDefaults.standard.removeObject(forKey: key) }
        else { NSLog("[CredentialStore] keychain write failed key=%@", key) } // 写失败可见化，不静默丢 token
        return ok
    }

    static func delete(_ key: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: key]
        SecItemDelete(q as CFDictionary)
        UserDefaults.standard.removeObject(forKey: key)
    }

    private static func keychainRead(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: key,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func keychainWrite(_ key: String, _ value: String) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: key]
        let attrs: [String: Any] = [kSecValueData as String: Data(value.utf8),
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound {
            var add = base; add.merge(attrs) { _, new in new }
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return false
    }
}
