import Foundation
import Security

enum ConnectionKeychain {
    private static let service = "local.opennavi.connection-password"

    static func account(engine: String, profileID: String) -> String {
        "\(engine):\(profileID)"
    }

    static func save(password: String, engine: String, profileID: String) throws {
        let acct = account(engine: engine, profileID: profileID)
        delete(engine: engine, profileID: profileID)
        guard !password.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: acct,
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw DatabaseError(message: (AppLanguage.english ? "Cannot save password to Keychain (status \(status))." : "无法将密码保存到钥匙串（状态码 \(status)）。"))
        }
    }

    static func load(engine: String, profileID: String) -> String? {
        let acct = account(engine: engine, profileID: profileID)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: acct,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func delete(engine: String, profileID: String) {
        let acct = account(engine: engine, profileID: profileID)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: acct
        ]
        SecItemDelete(query as CFDictionary)
    }
}
