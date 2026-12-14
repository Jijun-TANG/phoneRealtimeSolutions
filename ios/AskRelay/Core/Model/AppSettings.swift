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
    var nameForTheModel: String? {
        switch self {
        case .question: nil
        case .english: "English"
        case .french: "French"
        }
    }

    /// The row of the language picker in LLM settings.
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
    init() {}

    /// Loads the stored settings. A missing one gets its default, and so does a photo size or a language this version
    /// does not offer.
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
    /// - Parameter text: `String`, as typed.
    /// - Returns: `Bool`, false when that changes nothing.
    mutating func setInstruction(_ text: String) -> Bool {
        let cleaned = Self.clean(text, limit: Self.instructionLimit)
        guard cleaned != instruction else { return false }
        instruction = cleaned
        return true
    }

    /// The `note` of the next ask, from the language and the instruction (see `AskNote`).
    var note: String? {
        AskNote.compose(language: explanationLanguage, instruction: instruction)
    }

    /// Trims a text and cuts it to its limit, then trims what the cut left at the end.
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

/// The role, the relays and the active relay, stored exactly as the first version of the app
/// stored them, and the name a relay's token has in the secret store.
enum StoredState {
    /// Reads what this device does.
    ///
    /// - Parameter defaults: `UserDefaults`
    /// - Returns: `AppRole`, scanner on a new install.
    static func role(in defaults: UserDefaults) -> AppRole {
        AppRole(rawValue: defaults.string(forKey: "role") ?? "") ?? .scanner
    }

    /// Stores what this device does.
    ///
    /// - Parameters:
    ///   - role: `AppRole`
    ///   - defaults: `UserDefaults`
    static func save(_ role: AppRole, to defaults: UserDefaults) {
        defaults.set(role.rawValue, forKey: "role")
    }

    /// Reads the saved relays: JSON made by a plain `JSONEncoder`, kept as `Data`.
    ///
    /// - Parameter defaults: `UserDefaults`
    /// - Returns: `[RelayProfile]`, empty when there are none, or none that can be read.
    static func relays(in defaults: UserDefaults) -> [RelayProfile] {
        defaults.data(forKey: "relays").flatMap { try? JSONDecoder().decode([RelayProfile].self, from: $0) } ?? []
    }

    /// Stores the relays, without their tokens.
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
    /// - Parameter defaults: `UserDefaults`
    /// - Returns: `UUID?`, nil when none was chosen.
    static func activeRelayID(in defaults: UserDefaults) -> UUID? {
        defaults.string(forKey: "activeRelay").flatMap(UUID.init(uuidString:))
    }

    /// Stores which relay is in use.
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

    /// Names the place of a relay's token in the Keychain.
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
    /// - Parameters:
    ///   - key: `String`
    ///   - value: `Int`, the default.
    /// - Returns: `Int`
    fileprivate func int(_ key: String, default value: Int) -> Int {
        object(forKey: key) == nil ? value : integer(forKey: key)
    }

    /// Reads a yes or no, or its default when none was stored.
    ///
    /// - Parameters:
    ///   - key: `String`
    ///   - value: `Bool`, the default.
    /// - Returns: `Bool`
    fileprivate func bool(_ key: String, default value: Bool) -> Bool {
        object(forKey: key) == nil ? value : bool(forKey: key)
    }
}
