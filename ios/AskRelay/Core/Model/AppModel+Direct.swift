//  AppModel+Direct.swift — direct mode: this device asks the model itself, with the user's own key and no relay.
//
//  To the app model it is one more relay, `RelayProfile.direct`, at an address that never leaves the app. Everything
//  after the switch is the code of a real relay:
//
//    answerDirectly → relayChanged → prepare → RelayClient → DirectTransport → RelayCore → LLMClient → the provider
//    (DirectModeSection calls it)              (as always)   (Relay/: an `http` address goes to URLSession instead)
//
//  Core knows the address only. Who answers there is the transport's business (Platform/LiveEnvironment.swift).

import Foundation

extension RelayProfile {
    /// This device as its own relay. `AppModel.activeRelay` returns it while direct mode is on.
    ///
    /// It is never in the list of saved relays. `DirectTransport` recognises its requests by the scheme of its address.
    static let direct = RelayProfile(
        id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)), name: "Direct mode", kind: "direct",
        baseURL: URL(string: "direct://this-device")!)

    /// The token that `RelayClient` sends and `RelayCore` compares on the way inside the app. No secret: nothing
    /// outside the app can reach that address. The secret is the provider's key, in the Keychain (`ModelSettings`).
    static let directToken = "this-device"
}

extension AppModel {
    /// Switches direct mode on or off: the next question goes from this device to the model, or through a relay again.
    ///
    /// Called by the switch of `DirectModeSection` in Settings and by a button of the welcome screen. It gives up a first contact
    /// that still runs (`contact`), whose end could open a sign-in screen over the camera, then hands over to
    /// `relayChanged`, as `select` does for a saved relay. The relay in use before is remembered: off brings it back. An
    /// ask still running elsewhere goes on there, and its events find no card any more.
    ///
    /// - Parameter on: `Bool`. The choice already made changes nothing: the session and its cards stay.
    /// - Returns: `Task<Void, Never>`, ends when the new session is open and the connection to the model is warming up.
    @discardableResult
    func answerDirectly(_ on: Bool) -> Task<Void, Never> {
        guard on != isDirect else { return Self.nothing }
        contactTask?.cancel()
        isConnecting = false
        pendingContact = nil
        isDirect = on
        return relayChanged()
    }

    /// Takes note that the user chose another provider, model or key for this device.
    ///
    /// Called by `DirectModeSection` after `ModelSettings.save`, at every key typed, so it only forgets the session: the
    /// next `prepare` or ask opens one (`ensureSession`), which brings the names of the new models. The asks that run
    /// keep the model they started with, and the cards stay. `setSubject` does the same for a new subject.
    func modelSettingsChanged() {
        sessionID = nil
    }

    /// Says under the list of models who chooses them: the footer of "Model (read only)" in `LLMSettingsView`.
    ///
    /// The kind of `activeRelay` decides the words: in direct mode the model is chosen under Direct mode in Settings, a
    /// device in Relay mode chooses it on its own screen, and the Mac in its `.env`. The time limit itself is set in
    /// `SettingsView`, on the screen before LLM settings.
    var modelChoiceNote: String {
        switch activeRelay?.kind {
        case "direct": "You choose the model in Settings, under Direct mode."
        case "ipad", "iphone":
            "This relay chooses the model on its own screen. On the phone you choose the time limit."
        default:
            "The Mac chooses the model for each time limit: PROFILE_5, PROFILE_10, PROFILE_30, PROFILE_60 in .env, "
                + "then restart both relays. On the phone you choose the time limit."
        }
    }
}
