//  AppSettingsTests.swift — the settings and their UserDefaults, and the keys of the first version
//  of the app: a phone that was paired before the update must still be paired after it.

import Foundation
import Testing

@testable import AskRelay

/// The settings: their defaults, their rules, and the keys they are stored under.
struct AppSettingsTests {
    private let scratch = ScratchDefaults()
    private var defaults: UserDefaults { scratch.defaults }

    /// What a first launch starts with: no photo leaves before a Send, and nothing is added to an ask.
    @Test func aFreshInstallConfirmsBeforeSending() {
        let settings = AppSettings(defaults: defaults)
        #expect(settings == AppSettings())
        #expect(settings.confirmBeforeSending && settings.haptics && !settings.speakAnswers)
        #expect(settings.maxLongEdge == 1568 && settings.deadline == 10 && settings.explanationLanguage == .question)
        #expect(settings.subject.isEmpty && settings.instruction.isEmpty && settings.note == nil)
    }

    /// Every setting is moved off its default first, so one that `save` forgets shows.
    @Test func whatIsSavedIsLoadedAgain() {
        var settings = AppSettings()
        settings.confirmBeforeSending = false
        settings.maxLongEdge = 2048
        settings.haptics = false
        settings.deadline = 60
        settings.speakAnswers = true
        settings.explanationLanguage = .french
        let subjectChanged = settings.setSubject("culture générale")
        let instructionChanged = settings.setInstruction("Answer in one word.")
        #expect(subjectChanged && instructionChanged)
        settings.save(to: defaults)

        let loaded = AppSettings(defaults: defaults)
        #expect(loaded == settings && loaded != AppSettings())
        #expect(loaded.subject == "culture générale" && loaded.instruction == "Answer in one word.")
        #expect(
            loaded.note == "Answer the question(s) in the photo. Write the explanations in French. Answer in one word.")
        // Each setting under its own key, in a plain type: nothing the next version cannot read.
        #expect(
            defaults.object(forKey: "confirmBeforeSending") != nil && !defaults.bool(forKey: "confirmBeforeSending"))
        #expect(defaults.integer(forKey: "maxLongEdge") == 2048)
        #expect(
            defaults.integer(forKey: "deadline") == 60 && defaults.bool(forKey: "speakAnswers")
                && !defaults.bool(forKey: "haptics"))
        #expect(
            defaults.string(forKey: "explanationLanguage") == "fr"
                && defaults.string(forKey: "subject") == "culture générale")
        #expect(defaults.string(forKey: "instruction") == "Answer in one word.")
    }

    /// It stored three settings: they are kept, and those added since start at their defaults.
    @Test func theSettingsOfTheFirstVersionStillLoad() {
        // What the first version wrote: three keys, an Int, an Int and a Bool.
        defaults.set(30, forKey: "deadline")
        defaults.set(1280, forKey: "maxLongEdge")
        defaults.set(true, forKey: "speakAnswers")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.deadline == 30 && settings.maxLongEdge == 1280 && settings.speakAnswers)
        #expect(settings.confirmBeforeSending && settings.haptics)  // the new settings start at their defaults
    }

    /// Stored values are not trusted: an unknown size or language gives the default, a text is cut and trimmed.
    @Test func whatCannotBeUsedFallsBack() {
        defaults.set(999, forKey: "maxLongEdge")  // not a size the app offers
        defaults.set("klingon", forKey: "explanationLanguage")
        defaults.set(String(repeating: "s", count: 300), forKey: "subject")
        defaults.set("  typed with spaces \n", forKey: "instruction")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.maxLongEdge == 1568 && settings.explanationLanguage == .question)
        #expect(settings.subject.count == 200 && settings.instruction == "typed with spaces")
        #expect(AppSettings.photoSizes == [1280, 1568, 2048])
    }

    // `#expect` cannot call a mutating method: each result is bound first.

    /// A new subject costs a new session, so the same words with spaces around them must count as unchanged.
    @Test func aSubjectIsCommittedOnlyWhenItChanges() {
        var settings = AppSettings()
        let nothingTyped = settings.setSubject("")  // nothing changes, no new session
        let onlySpaces = settings.setSubject("  \n ")
        #expect(!nothingTyped && !onlySpaces)
        let typed = settings.setSubject(" histoire de France \n")
        #expect(typed && settings.subject == "histoire de France")
        let same = settings.setSubject("histoire de France")
        let sameOnceTrimmed = settings.setSubject("  histoire de France  ")
        #expect(!same && !sameOnceTrimmed)
        let otherCase = settings.setSubject("Histoire de France")  // case counts: the model reads it
        #expect(otherCase && settings.subject == "Histoire de France")
        let cleared = settings.setSubject("")
        #expect(cleared && settings.subject.isEmpty)
    }

    /// The relay refuses a session whose subject is longer than 200 characters, and counts code points.
    @Test func aSubjectStaysInsideTheRelaysLimit() {
        var settings = AppSettings()
        let tooLong = settings.setSubject(String(repeating: "é", count: 250))
        #expect(tooLong && settings.subject.unicodeScalars.count == 200)
        let sameTwoHundred = settings.setSubject(String(repeating: "é", count: 200))
        #expect(!sameTwoHundred)
        let combining = settings.setSubject(String(repeating: "e\u{301}", count: 150))
        #expect(combining && settings.subject.unicodeScalars.count == 200)
        // Cut in the middle of "a b": the space that ends up last is trimmed again.
        let cutAtASpace = settings.setSubject(String(repeating: "x", count: 199) + " yz")
        #expect(cutAtASpace && settings.subject == String(repeating: "x", count: 199))
        #expect(AppSettings.subjectLimit == 200)
    }

    /// Trimmed, cut at 500 characters, and part of the note as soon as it is set.
    @Test func anInstructionIsCommittedOnlyWhenItChanges() {
        var settings = AppSettings()
        let onlySpaces = settings.setInstruction(" \n")
        #expect(!onlySpaces)
        let typed = settings.setInstruction(" Answer in one word. ")
        #expect(typed && settings.instruction == "Answer in one word.")
        let same = settings.setInstruction("Answer in one word.")
        #expect(!same)
        #expect(settings.note == "Answer the question(s) in the photo. Answer in one word.")
        let tooLong = settings.setInstruction(String(repeating: "w", count: 600))
        #expect(tooLong && settings.instruction.count == 500 && AppSettings.instructionLimit == 500)
        let cleared = settings.setInstruction("")
        #expect(cleared && settings.note == nil)
        settings.explanationLanguage = .english
        #expect(settings.note == "Answer the question(s) in the photo. Write the explanations in English.")
    }
}

/// The role, the relays and the active relay, under the keys of the first version.
struct StoredStateTests {
    private let scratch = ScratchDefaults()
    private var defaults: UserDefaults { scratch.defaults }
    private let relayID = UUID(uuidString: "829BDE89-2C30-42EF-A97B-5E75035481CD")!

    /// A first launch finds defaults, not errors.
    @Test func nothingStoredIsAScannerWithoutRelays() {
        #expect(StoredState.role(in: defaults) == .scanner)
        #expect(StoredState.relays(in: defaults).isEmpty)
        #expect(StoredState.activeRelayID(in: defaults) == nil)
    }

    /// A phone paired before the update finds its relays, its choice and its tokens again.
    ///
    /// Byte for byte what the first version stored: the role as text, the relays as the JSON of a plain JSONEncoder
    /// (Apple's escapes "/") kept as Data, the active relay as its uuidString.
    @Test func theStateOfThePairedFirstVersionStillLoads() throws {
        defaults.set("scanner", forKey: "role")
        defaults.set(
            Data(
                #"[{"id":"829BDE89-2C30-42EF-A97B-5E75035481CD","name":"John's Mac mini","kind":"mac","baseURL":"http:\/\/Johns-Mac.local:8000"},{"baseURL":"http:\/\/192.168.1.5:8080","kind":"ipad","id":"0F0E0D0C-0B0A-4908-8706-050403020100","name":"iPad de Léa"}]"#
                    .utf8),
            forKey: "relays")
        defaults.set("0F0E0D0C-0B0A-4908-8706-050403020100", forKey: "activeRelay")

        let relays = StoredState.relays(in: defaults)
        let ipadID = try #require(UUID(uuidString: "0F0E0D0C-0B0A-4908-8706-050403020100"))
        #expect(relays.map(\.id) == [relayID, ipadID])
        #expect(relays.map(\.name) == ["John's Mac mini", "iPad de Léa"] && relays.map(\.kind) == ["mac", "ipad"])
        #expect(relays.map(\.baseURL.absoluteString) == ["http://Johns-Mac.local:8000", "http://192.168.1.5:8080"])
        #expect(StoredState.activeRelayID(in: defaults) == ipadID)
        #expect(StoredState.role(in: defaults) == .scanner)
        // The address was stored as the link spelled it; a link read today still finds this relay.
        let linked = try #require(RelayAddress.linked("http://johns-mac.local:8000"))
        #expect(relays.first { RelayAddress.same($0.baseURL, linked) }?.id == relayID)
        // And its token is where the first version put it in the Keychain.
        #expect(
            relays.first.map { StoredState.tokenKey(for: $0.id) } == "relay-token.829BDE89-2C30-42EF-A97B-5E75035481CD")
    }

    /// Both roles, and a name from another version: that phone is a scanner.
    @Test func theRoleIsStoredAsItsName() {
        StoredState.save(.relay, to: defaults)
        #expect(defaults.string(forKey: "role") == "relay" && StoredState.role(in: defaults) == .relay)
        StoredState.save(.scanner, to: defaults)
        #expect(defaults.string(forKey: "role") == "scanner" && StoredState.role(in: defaults) == .scanner)
        defaults.set("server", forKey: "role")  // not a role this version knows
        #expect(StoredState.role(in: defaults) == .scanner)
    }

    /// The other direction: the form has not changed since, down to the field names.
    @Test func relaysAreStoredInTheFormTheFirstVersionReads() throws {
        let relays = [
            RelayProfile(
                id: relayID, name: "John's Mac mini", kind: "mac",
                baseURL: try #require(URL(string: "http://johns-mac.local:8000"))),
            RelayProfile(
                name: "iPad de Léa", kind: "ipad", baseURL: try #require(URL(string: "http://192.168.1.5:8080"))),
        ]
        StoredState.save(relays, to: defaults)
        #expect(StoredState.relays(in: defaults) == relays)
        // The first version reads the key as Data and decodes it with a plain JSONDecoder.
        let data = try #require(defaults.data(forKey: "relays"))
        #expect(try JSONDecoder().decode([RelayProfile].self, from: data) == relays)
        let object = try JSONSerialization.jsonObject(with: data)
        let fields = try #require(object as? [[String: String]])
        #expect(
            fields.first == [
                "id": "829BDE89-2C30-42EF-A97B-5E75035481CD", "name": "John's Mac mini", "kind": "mac",
                "baseURL": "http://johns-mac.local:8000",
            ])
        StoredState.save([], to: defaults)
        #expect(StoredState.relays(in: defaults).isEmpty)
    }

    /// Bytes that are not JSON, and a value of another type: an empty list, never a crash.
    @Test func relaysThatCannotBeReadAreNoRelays() {
        defaults.set(Data("not json".utf8), forKey: "relays")
        #expect(StoredState.relays(in: defaults).isEmpty)
        defaults.set("a string, not data", forKey: "relays")
        #expect(StoredState.relays(in: defaults).isEmpty)
    }

    /// No active relay removes the key, and a text that is no UUID reads as none.
    @Test func theActiveRelayIsStoredAsItsUUIDString() {
        StoredState.save(activeRelayID: relayID, to: defaults)
        #expect(defaults.string(forKey: "activeRelay") == "829BDE89-2C30-42EF-A97B-5E75035481CD")
        #expect(StoredState.activeRelayID(in: defaults) == relayID)
        StoredState.save(activeRelayID: nil, to: defaults)
        #expect(defaults.object(forKey: "activeRelay") == nil && StoredState.activeRelayID(in: defaults) == nil)
        defaults.set("not-a-uuid", forKey: "activeRelay")
        #expect(StoredState.activeRelayID(in: defaults) == nil)
    }

    /// `relay-token.` + uuidString, which is upper case: another spelling would lose every stored token.
    @Test func theTokenKeyIsTheOneTheFirstVersionUsed() {
        #expect(StoredState.tokenKey(for: relayID) == "relay-token.829BDE89-2C30-42EF-A97B-5E75035481CD")
    }

    /// What every other test here relies on: two suites never see each other's values.
    @Test func aScratchSuiteStartsEmptyAndIsNotTheAppsOwn() {
        defaults.set(5, forKey: "deadline")
        let other = ScratchDefaults()
        #expect(other.defaults.object(forKey: "deadline") == nil)
        #expect(AppSettings(defaults: other.defaults).deadline == 10)
    }
}
