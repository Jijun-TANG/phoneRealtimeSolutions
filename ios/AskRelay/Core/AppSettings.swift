//  AppSettings.swift — what the app keeps in UserDefaults: the settings, and the role and relays
//  under the keys (and in the form) the first version of the app used, so a phone that was
//  paired before the update is still paired after it.

import Foundation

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
}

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

    init() {}

    init(defaults: UserDefaults) {
        confirmBeforeSending = defaults.bool("confirmBeforeSending", default: true)
        let size = defaults.int("maxLongEdge", default: 1568)
        maxLongEdge = Self.photoSizes.contains(size) ? size : 1568
        haptics = defaults.bool("haptics", default: true)
        deadline = defaults.int("deadline", default: 10)
        speakAnswers = defaults.bool("speakAnswers", default: false)
        explanationLanguage = defaults.string(forKey: "explanationLanguage").flatMap(ExplanationLanguage.init(rawValue:)) ?? .question
        subject = Self.clean(defaults.string(forKey: "subject") ?? "", limit: Self.subjectLimit)
        instruction = Self.clean(defaults.string(forKey: "instruction") ?? "", limit: Self.instructionLimit)
    }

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

    /// Stores the subject trimmed and cut to the relay's limit. False when that changes nothing
    /// (a new subject needs a new session, an unchanged one must not cost one).
    mutating func setSubject(_ text: String) -> Bool {
        let cleaned = Self.clean(text, limit: Self.subjectLimit)
        guard cleaned != subject else { return false }
        subject = cleaned
        return true
    }

    /// Stores the instruction trimmed and cut to `instructionLimit`. False when that changes nothing.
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

    /// Counted in Unicode scalars, as the relays count.
    private static func clean(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(String.UnicodeScalarView(trimmed.unicodeScalars.prefix(limit))).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The role, the relays and the active relay, stored exactly as the first version of the app
/// stored them, and the name a relay's token has in the secret store.
enum StoredState {
    static func role(in defaults: UserDefaults) -> AppRole {
        AppRole(rawValue: defaults.string(forKey: "role") ?? "") ?? .scanner
    }

    static func save(_ role: AppRole, to defaults: UserDefaults) {
        defaults.set(role.rawValue, forKey: "role")
    }

    /// JSON made by a plain `JSONEncoder`, kept as `Data`.
    static func relays(in defaults: UserDefaults) -> [RelayProfile] {
        defaults.data(forKey: "relays").flatMap { try? JSONDecoder().decode([RelayProfile].self, from: $0) } ?? []
    }

    static func save(_ relays: [RelayProfile], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(relays) else { return }
        defaults.set(data, forKey: "relays")
    }

    static func activeRelayID(in defaults: UserDefaults) -> UUID? {
        defaults.string(forKey: "activeRelay").flatMap(UUID.init(uuidString:))
    }

    static func save(activeRelayID: UUID?, to defaults: UserDefaults) {
        if let activeRelayID {
            defaults.set(activeRelayID.uuidString, forKey: "activeRelay")
        } else {
            defaults.removeObject(forKey: "activeRelay")
        }
    }

    /// `relay-token.<relay uuid>`: where a relay's token lives in the Keychain.
    static func tokenKey(for relayID: UUID) -> String {
        "relay-token.\(relayID.uuidString)"
    }
}

private extension UserDefaults {
    /// `object(forKey:) as? Int` does not bridge the same way on every platform: ask for the type.
    func int(_ key: String, default value: Int) -> Int {
        object(forKey: key) == nil ? value : integer(forKey: key)
    }

    func bool(_ key: String, default value: Bool) -> Bool {
        object(forKey: key) == nil ? value : bool(forKey: key)
    }
}
