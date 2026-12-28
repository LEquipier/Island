import Foundation
import Security

protocol CompanionSecrets {
    func read(_ id: UUID) throws -> Data
    func insert(_ key: Data, id: UUID) throws
    func remove(_ id: UUID) throws
}

/// Each device gets an independent random PSK. Query only this app's service and a
/// complete device UUID. No Keychain enumeration and no synchronization to iCloud.
struct PairingStore: CompanionSecrets {
    private var service: String { (Bundle.main.bundleIdentifier ?? "local.island") + ".lan-companion.v1" }
    private func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
            kSecAttrSynchronizable as String: false
        ]
    }

    func read(_ id: UUID) throws -> Data {
        var filter = query(id)
        filter[kSecReturnData as String] = true
        filter[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(filter as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, data.count == 32 else { throw CompanionFailure.storage }
        return data
    }

    func insert(_ key: Data, id: UUID) throws {
        guard key.count == 32 else { throw CompanionFailure.storage }
        var item = query(id)
        item[kSecValueData as String] = key
        item[kSecAttrLabel as String] = "Island • " + String(id.uuidString.prefix(8))
        #if os(iOS)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw CompanionFailure.storage }
    }

    func remove(_ id: UUID) throws {
        let result = SecItemDelete(query(id) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw CompanionFailure.storage }
    }
}
