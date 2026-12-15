//  ModelSettings.swift — which model this device asks by itself, and the key for it: what Relay mode and direct mode
//  read before a model call. One choice for the device, so a key typed for one of them serves the other.

import Foundation

/// The provider, the model and the key, as `ModelSection` edits them and `LLMClient` uses them.
struct ModelSettings: Equatable, Sendable {
    var llm = LLMSettings()
    var apiKey = ""

    /// Reads the stored choice.
    ///
    /// Called by `DirectTransport` before each request of direct mode, so a change is used from the next question
    /// without anybody being told, and once by `RelayHost` and `DirectModeSection`, which then keep a copy to edit. Safe
    /// from any thread: both stores are.
    ///
    /// - Parameters:
    ///   - defaults: `UserDefaults`, for everything but the key. A test has one of its own.
    ///   - secrets: `any SecretStore`, for the key: the Keychain.
    /// - Returns: `ModelSettings`, Claude without a key on a new install.
    static func load(defaults: UserDefaults = .standard, secrets: any SecretStore = KeychainSecrets()) -> ModelSettings
    {
        let llm = defaults.data(forKey: "relay.settings").flatMap {
            try? JSONDecoder().decode(LLMSettings.self, from: $0)
        }
        return ModelSettings(llm: llm ?? LLMSettings(), apiKey: secrets.get("relay-mode.api-key") ?? "")
    }

    /// Stores the choice, the key in the Keychain and the rest in UserDefaults, in place of the one before.
    ///
    /// Called at every change on screen, by `RelayHost.applySettings` in Relay mode and by `DirectModeSection` in direct
    /// mode. The next `load` gives it back.
    ///
    /// - Parameters:
    ///   - defaults: `UserDefaults`.
    ///   - secrets: `any SecretStore`.
    func save(defaults: UserDefaults = .standard, secrets: any SecretStore = KeychainSecrets()) {
        defaults.set(try? JSONEncoder().encode(llm), forKey: "relay.settings")
        secrets.set(apiKey, for: "relay-mode.api-key")
    }
}
