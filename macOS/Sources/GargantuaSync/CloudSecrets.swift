import Foundation
import Security

/// Local keys and DAV app passwords are device-only. A properly provisioned
/// Apple pair may also discover the group's first key via iCloud Keychain.
/// Never replace a different iCloud key during pairing or a failed first run.
protocol CloudSecrets: Sendable {
    func value(_ id: UUID) throws -> String?
    func create(_ id: UUID, value: String) throws
    func remove(_ id: UUID) throws
    func sharedKey() -> String?
    func offer(_ key: String)
}

struct SystemCloudSecrets: CloudSecrets {
    private func fields(_ account: String, group: String? = nil) -> [String: Any] {
        var fields: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "org.gargantua.browser.sync.v1",
            kSecAttrAccount as String: account
        ]
        if let group {
            fields[kSecAttrAccessGroup as String] = group
            fields[kSecAttrSynchronizable as String] = true
            #if os(macOS)
            fields[kSecUseDataProtectionKeychain as String] = true
            #endif
        }
        return fields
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

    // Some build configurations expand AppIdentifierPrefix only in the
    // signed entitlements. Prefer that prefix where supplied, then try
    // the modern team-prefixed group. Security verifies the entitlement.
    static func sharedGroup(group: String?, team: String?) -> String? {
        let suffix = ".org.gargantua.browser.sync"
        func valid(_ prefix: String) -> Bool {
            prefix.utf8.count == 10 && prefix.utf8.allSatisfy { (65...90).contains($0) || (48...57).contains($0) }
        }
        if let group, group.hasSuffix(suffix), valid(String(group.dropLast(suffix.count))) { return group }
        guard let team, valid(team) else { return nil }
        return team + suffix
    }

    private var shared: [String: Any]? {
        guard CloudFolder.hasContainer, let group = Self.sharedGroup(
            group: Bundle.main.object(forInfoDictionaryKey: "GargantuaSyncGroup") as? String,
            team: Bundle.main.object(forInfoDictionaryKey: "GargantuaSyncTeam") as? String
        ) else { return nil }
        return fields("iCloud", group: group)
    }
    func sharedKey() -> String? {
        guard let shared else { return nil }
        return try? read(shared)
    }
    func offer(_ key: String) {
        guard var query = shared else { return }
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        query[kSecValueData as String] = Data(key.utf8)
        _ = SecItemAdd(query as CFDictionary, nil)
    }
}
