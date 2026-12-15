//  AppSettings.swift — what the app keeps in UserDefaults: the settings, and the role and relays
//  under the keys (and in the form) the first version of the app used, so a phone that was
//  paired before the update is still paired after it.

import Foundation

/// What this device does: photograph questions, or answer for other phones (Relay mode).
enum AppRole: String, Sendable {
    case scanner, relay
}

/// The language the model writes its explanations in.
enum ExplanationLanguage: String, CaseIterable, Sendable {
    case question  // the language of the question: the relay's own rule, nothing is added to the ask
    case english = "en"
    case french = "fr"

    /// How the ask's note names it; nil when there is nothing to say.
    ///
    /// `AskNote.compose` puts it into the note of a question, in the sentence that asks for the language of the
    /// explanations.
    var nameForTheModel: String? {
        switch self {
        case .question: nil
        case .english: "English"
        case .french: "French"
        }
    }

    /// The row of the language picker in LLM settings.
    ///
    /// `LLMSettingsView` shows it in its picker. The model never sees these words: `nameForTheModel` is there for that.
    var label: String {
        switch self {
        case .question: "Same as the question"
        case .english: "English"
        case .french: "French"
        }
    }
}

/// What the user chose in Settings and LLM settings.
struct AppSettings: Equatable, Sendable {
    static let photoSizes = [1280, 1568, 2048]
    /// The relay refuses a session whose subject is longer.
    static let subjectLimit = 200
    static let instructionLimit = 500

    /// On: the photo is shown first, with Retake and Send. Off: it is sent the moment it is taken.
    var confirmBeforeSending = true
    var maxLongEdge = 1568  // photo size: pixels on the long edge
    var haptics = true
    var deadline = 10  // the time limit an ask starts with, in seconds
    var speakAnswers = false
    var explanationLanguage = ExplanationLanguage.question
    /// The subject of the session ("Subject: …" in the model's prompt). Changed with `setSubject`.
    private(set) var subject = ""
    /// Added to every ask's note. Changed with `setInstruction`.
    private(set) var instruction = ""

    /// The settings of a new install.
    ///
    /// The app itself never calls it: on a phone that has stored nothing yet, `init(defaults:)` gives the same values.
    /// `AppSettingsTests` uses it to check exactly that, and to start from settings it knows.
    init() {}

    /// Loads the stored settings. A missing one gets its default, and so does a photo size or a language this version
    /// does not offer.
    ///
    /// At each launch `AppModel.init` loads the settings with it, and finds what `save` has written. The time limit is
    /// taken as it was stored, because only the relay knows which ones it offers. `ensureSession` corrects it as soon
    /// as a session is open.
    ///
    /// - Parameter defaults: `UserDefaults`
    init(defaults: UserDefaults) {
        confirmBeforeSending = defaults.bool("confirmBeforeSending", default: true)
        let size = defaults.int("maxLongEdge", default: 1568)
        maxLongEdge = Self.photoSizes.contains(size) ? size : 1568
        haptics = defaults.bool("haptics", default: true)
        deadline = defaults.int("deadline", default: 10)
        speakAnswers = defaults.bool("speakAnswers", default: false)
        explanationLanguage =
            defaults.string(forKey: "explanationLanguage").flatMap(ExplanationLanguage.init(rawValue:)) ?? .question
        subject = Self.clean(defaults.string(forKey: "subject") ?? "", limit: Self.subjectLimit)
        instruction = Self.clean(defaults.string(forKey: "instruction") ?? "", limit: Self.instructionLimit)
    }

    /// Stores every setting, whichever one changed.
    ///
    /// `AppModel` calls it from the observer of its `settings`, the code that Swift runs at every change, so a switch
    /// in `SettingsView` is stored the moment it is moved. No screen needs a button for it or has to remember it.
    /// `init(defaults:)` reads the same keys at the next launch.
    ///
    /// - Parameter defaults: `UserDefaults`
    func save(to defaults: UserDefaults) {
        defaults.set(confirmBeforeSending, forKey: "confirmBeforeSending")
        defaults.set(maxLongEdge, forKey: "maxLongEdge")
        defaults.set(haptics, forKey: "haptics")
        defaults.set(deadline, forKey: "deadline")
        defaults.set(speakAnswers, forKey: "speakAnswers")
        defaults.set(explanationLanguage.rawValue, forKey: "explanationLanguage")
        defaults.set(subject, forKey: "subject")
        defaults.set(instruction, forKey: "instruction")
    }

    /// Stores the subject trimmed and cut to the relay's limit.
    ///
    /// The answer tells `AppModel.setSubject` whether it has to drop the session. `clean` goes first, so a space more
    /// at the end does not count as a new subject. The observer in `AppModel` then stores the changed value with
    /// `save`.
    ///
    /// - Parameter text: `String`, as typed.
    /// - Returns: `Bool`, false when that changes nothing (a new subject needs a new session, an unchanged one must not
    ///   cost one).
    mutating func setSubject(_ text: String) -> Bool {
        let cleaned = Self.clean(text, limit: Self.subjectLimit)
        guard cleaned != subject else { return false }
        subject = cleaned
        return true
    }

    /// Stores the instruction trimmed and cut to `instructionLimit`.
    ///
    /// `AppModel.setInstruction` has no use for the answer, because a new instruction needs no new session. The text
    /// comes out again in `note`, which `AppModel.ask` reads for every question.
    ///
    /// - Parameter text: `String`, as typed.
    /// - Returns: `Bool`, false when that changes nothing.
    mutating func setInstruction(_ text: String) -> Bool {
        let cleaned = Self.clean(text, limit: Self.instructionLimit)
        guard cleaned != instruction else { return false }
        instruction = cleaned
        return true
    }

    /// The `note` of the next ask, from the language and the instruction (see `AskNote`).
    ///
    /// `AppModel.ask` reads it at the moment of sending and keeps the text in the `AskItem`. Without one the request
    /// carries no note, and the relay uses its own sentence.
    var note: String? {
        AskNote.compose(language: explanationLanguage, instruction: instruction)
    }

    /// Trims a text and cuts it to its limit, then trims what the cut left at the end.
    ///
    /// `setSubject` and `setInstruction` clean what was typed, `init(defaults:)` what was stored, and `AppModel.retry`
    /// the words of Try again. Because it counts as the relay does, a subject that passes here is not refused there.
    ///
    /// - Parameters:
    ///   - text: `String`
    ///   - limit: `Int`, in Unicode scalars, as the relays count.
    /// - Returns: `String`
    static func clean(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(String.UnicodeScalarView(trimmed.unicodeScalars.prefix(limit))).trimmingCharacters(
            in: .whitespacesAndNewlines)
    }
}

/// The role, the relays, the active relay and direct mode, and the name a relay's token has in the secret store. The
/// first three are stored exactly as the first version of the app stored them.
enum StoredState {
    /// Reads what this device does.
    ///
    /// `AppModel.init` reads it first of all. `AppModel.route` looks at the role before anything else, so a device that
    /// was left in Relay mode starts as a relay again.
    ///
    /// - Parameter defaults: `UserDefaults`
    /// - Returns: `AppRole`, scanner on a new install.
    static func role(in defaults: UserDefaults) -> AppRole {
        AppRole(rawValue: defaults.string(forKey: "role") ?? "") ?? .scanner
    }

    /// Stores what this device does.
    ///
    /// The observer of `role` in `AppModel` calls it. The role changes when the user starts or stops Relay mode, and
    /// when a link or a sign-in turns the device back into a scanner.
    ///
    /// - Parameters:
    ///   - role: `AppRole`
    ///   - defaults: `UserDefaults`
    static func save(_ role: AppRole, to defaults: UserDefaults) {
        defaults.set(role.rawValue, forKey: "role")
    }

    /// Reads the saved relays: JSON made by a plain `JSONEncoder`, kept as `Data`.
    ///
    /// `AppModel.init` reads the list, and then looks in the Keychain for the token of each relay under the name that
    /// `tokenKey` gives. An empty list leads to the welcome screen.
    ///
    /// - Parameter defaults: `UserDefaults`
    /// - Returns: `[RelayProfile]`, empty when there are none, or none that can be read.
    static func relays(in defaults: UserDefaults) -> [RelayProfile] {
        defaults.data(forKey: "relays").flatMap { try? JSONDecoder().decode([RelayProfile].self, from: $0) } ?? []
    }

    /// Stores the relays, without their tokens.
    ///
    /// Every change of `relays` in `AppModel` ends here: after a pairing link, after a sign-in, and when a relay is
    /// removed. The tokens take another way, through `AppModel.setToken` into the Keychain.
    ///
    /// - Parameters:
    ///   - relays: `[RelayProfile]`, all of them.
    ///   - defaults: `UserDefaults`
    static func save(_ relays: [RelayProfile], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(relays) else { return }
        defaults.set(data, forKey: "relays")
    }

    /// Reads which relay was in use.
    ///
    /// `AppModel.init` reads it right after the list of relays. The relay it names may be gone: `AppModel.activeRelay`
    /// then takes the first one of the list.
    ///
    /// - Parameter defaults: `UserDefaults`
    /// - Returns: `UUID?`, nil when none was chosen.
    static func activeRelayID(in defaults: UserDefaults) -> UUID? {
        defaults.string(forKey: "activeRelay").flatMap(UUID.init(uuidString:))
    }

    /// Stores which relay is in use.
    ///
    /// `AppModel` stores its `activeRelayID` with it at every change: another relay, a sign-in or a removal. Because of
    /// it the app opens on the same relay at the next launch.
    ///
    /// - Parameters:
    ///   - activeRelayID: `UUID?`, nil to forget it.
    ///   - defaults: `UserDefaults`
    static func save(activeRelayID: UUID?, to defaults: UserDefaults) {
        if let activeRelayID {
            defaults.set(activeRelayID.uuidString, forKey: "activeRelay")
        } else {
            defaults.removeObject(forKey: "activeRelay")
        }
    }

    /// Reads whether direct mode was on when the app last ran. `AppModel.init` reads it before the first screen is drawn.
    ///
    /// - Parameter defaults: `UserDefaults`
    /// - Returns: `Bool`, false on a new install, and on a phone updated from a version without the mode.
    static func isDirect(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: "direct")
    }

    /// Stores whether direct mode is on. Called by `AppModel.isDirect` at each change, so the next launch starts there.
    ///
    /// - Parameters:
    ///   - isDirect: `Bool`
    ///   - defaults: `UserDefaults`
    static func save(isDirect: Bool, to defaults: UserDefaults) {
        defaults.set(isDirect, forKey: "direct")
    }

    /// Names the place of a relay's token in the Keychain.
    ///
    /// `AppModel.init` reads a token under this name, and `AppModel.setToken` writes or deletes it there. The id in it
    /// belongs to the saved relay and stays the same when that gets a new name or a new token, so no old token is left
    /// behind.
    ///
    /// - Parameter relayID: `UUID`
    /// - Returns: `String`, `relay-token.<relay uuid>`.
    static func tokenKey(for relayID: UUID) -> String {
        "relay-token.\(relayID.uuidString)"
    }
}

extension UserDefaults {
    /// Reads a number, or its default when none was stored.
    ///
    /// `object(forKey:) as? Int` does not bridge the same way on every platform: ask for the type.
    ///
    /// `AppSettings` reads the photo size and the time limit with it at launch. Asked directly, `UserDefaults` answers
    /// 0 for a number that was never stored, and nobody could tell that from a real value.
    ///
    /// - Parameters:
    ///   - key: `String`
    ///   - value: `Int`, the default.
    /// - Returns: `Int`
    fileprivate func int(_ key: String, default value: Int) -> Int {
        object(forKey: key) == nil ? value : integer(forKey: key)
    }

    /// Reads a yes or no, or its default when none was stored.
    ///
    /// `AppSettings` reads its switches with it at launch. Asked directly, `UserDefaults` answers false for a switch
    /// that was never stored, but Confirm before sending and the haptics are on in a new app.
    ///
    /// - Parameters:
    ///   - key: `String`
    ///   - value: `Bool`, the default.
    /// - Returns: `Bool`
    fileprivate func bool(_ key: String, default value: Bool) -> Bool {
        object(forKey: key) == nil ? value : bool(forKey: key)
    }
}
