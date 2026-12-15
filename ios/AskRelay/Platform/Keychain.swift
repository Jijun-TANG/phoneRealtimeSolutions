//  Keychain.swift — relay tokens and, in Relay mode, the LLM API key.

import Foundation
import Security

/// Short texts in the Keychain, by name. A call iOS refuses is not reported: the value is then missing.
enum Keychain {
    private static let service = "dev.askrelay"

    /// Names one entry, as every call to the Keychain wants it.
    ///
    /// The Keychain is the place where iOS keeps secrets for an app, each under a name. `set`, `get` and `delete` all
    /// start from this dictionary, so a value is found again under the name it was stored with. `set` and `get` add
    /// what they need to a copy of their own. The names come from two sides of the app: `StoredState.tokenKey` makes
    /// one for each relay the phone knows, and `RelayHost` has fixed ones for Relay mode.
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
    /// The scanner comes here through `KeychainSecrets.set`, when `AppModel.setToken` stores the token of a relay.
    /// Relay mode comes here directly: `RelayHost.init` stores the token it has just made, and
    /// `RelayHost.applySettings` stores the key for the model each time it is called. All of them run on the main
    /// actor, where one call ends before the next begins, so nobody can read between the removal of the old value and
    /// the arrival of the new one.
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
    /// The Keychain is read when things start, and not again: `KeychainSecrets.get` asks for the token of each saved
    /// relay while `AppModel` is made, and `RelayHost.init` asks for the token and the API key of Relay mode. From then
    /// on both keep the values in memory. When the token of a saved relay is missing, the user has to sign in again.
    /// When the token of Relay mode is missing, a new one is made, and phones that were paired with the old one are
    /// refused.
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
    /// `KeychainSecrets.delete` is the way here, when `AppModel.setToken` is told to forget a token. That happens when
    /// the user signs out or removes the relay, and when the relay no longer accepts the token. Relay mode does not
    /// call it: an API key that was emptied is removed by `set`.
    ///
    /// - Parameter key: `String`.
    static func delete(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}
