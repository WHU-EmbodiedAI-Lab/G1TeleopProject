import Foundation
import Security

/// Keep credentials outside preferences, logs and the PC2 control session.
/// Keychain access can prompt the operator, so never do it on the control UI thread.
actor ChatKeychain {
    struct Failure: LocalizedError {
        var errorDescription: String? { "无法访问 Mac 钥匙串，请检查 G1 Controller 的访问权限。" }
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.mesakas.G1Controller.deepseek.chat",
         kSecAttrAccount as String: "api.deepseek.com"]
    }

    func read() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let result = SecItemCopyMatching(request as CFDictionary, &value)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let data = value as? Data,
              let key = String(data: data, encoding: .utf8) else { throw Failure() }
        return key
    }

    func save(_ key: String) throws {
        let attributes = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query.merging(attributes) { _, new in new }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Failure() }
        } else if status != errSecSuccess { throw Failure() }
    }

    func remove() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw Failure() }
    }
}
