//  Keychain.swift — relay tokens and, in Relay mode, the LLM API key.

import Foundation
import Security

/// Short texts in the Keychain, by name. A call iOS refuses is not reported: the value is then missing.
enum Keychain {
    private static let service = "dev.askrelay"

    /// Names one entry, as every call to the Keychain wants it.
    ///
    /// - Parameter key: `String`.
    /// - Returns: `[String: Any]`, the attributes that find it.
    private static func query(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    /// Stores a value in place of the one before. An empty value only removes that one.
    ///
    /// The one before goes first: when iOS refuses the new one, neither is left. After a restart of the phone a value
    /// can be read once it was unlocked, also while it is locked again.
    ///
    /// - Parameters:
    ///   - value: `String`.
    ///   - key: `String`.
    static func set(_ value: String, for key: String) {
        SecItemDelete(query(key) as CFDictionary)
        guard !value.isEmpty else { return }
        var attributes = query(key)
        attributes[kSecValueData as String] = Data(value.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attributes as CFDictionary, nil)
    }

    /// Reads a value.
    ///
    /// - Parameter key: `String`.
    /// - Returns: `String?`, nil when there is none, or iOS refuses it.
    static func get(_ key: String) -> String? {
        var request = query(key)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Removes a value, if there is one.
    ///
    /// - Parameter key: `String`.
    static func delete(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}
