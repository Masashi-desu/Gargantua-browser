import Foundation
import Security

/// Sync credentials are device-only. Registering a second device must
/// always go through the PC, even under the same Apple Account.
protocol CloudSecrets: Sendable {
    func value(_ id: UUID) throws -> String?
    func create(_ id: UUID, value: String) throws
    func remove(_ id: UUID) throws
}

struct SystemCloudSecrets: CloudSecrets {
    private func fields(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "org.gargantua.browser.sync.v1",
            kSecAttrAccount as String: account
        ]
    }

    private func read(_ fields: [String: Any]) throws -> String? {
        var query = fields
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let secret = String(data: data, encoding: .utf8)
        else { throw SyncError.credential }
        return secret
    }

    func value(_ id: UUID) throws -> String? { try read(fields(id.uuidString)) }

    func create(_ id: UUID, value: String) throws {
        var query = fields(id.uuidString)
        query[kSecValueData as String] = Data(value.utf8)
        #if os(iOS)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw SyncError.credential }
    }

    func remove(_ id: UUID) throws {
        let result = SecItemDelete(fields(id.uuidString) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw SyncError.credential }
    }
}
