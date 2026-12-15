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
    ///
    /// `ScratchDefaults` is empty, so everything `AppSettings` loads from it is a default. The whole is compared with
    /// `AppSettings()`, which needs no storage and must give the same, and then each setting is checked by name. On the
    /// phone `AppModel.init` loads the settings in this way.
    @Test func aFreshInstallConfirmsBeforeSending() {
        let settings = AppSettings(defaults: defaults)
        #expect(settings == AppSettings())
        #expect(settings.confirmBeforeSending && settings.haptics && !settings.speakAnswers)
        #expect(settings.maxLongEdge == 1568 && settings.deadline == 10 && settings.explanationLanguage == .question)
        #expect(settings.subject.isEmpty && settings.instruction.isEmpty && settings.note == nil)
    }

    /// Every setting is moved off its default first, so one that `save` forgets shows.
    ///
    /// `AppModel.settings` calls `AppSettings.save` at every change, and the next start of the app reads it all back.
    /// The test does both by hand and compares the two values as a whole. Then it looks into the defaults themselves,
    /// because the next version of the app has to find the same keys there.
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
    ///
    /// The three values are written by hand under the keys of the first version, and then `AppSettings` is loaded, as
    /// `AppModel.init` does at the first start after the update. For a missing value `UserDefaults` itself would say
    /// false or zero. So the test also looks at two settings that are on by default.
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
    ///
    /// Four values go into the defaults that the settings screens would never store. `AppSettings` checks each of them
    /// while it loads, so that the screens and the asks can take what they find there. The instruction is good apart
    /// from its spaces, so it is kept.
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
    ///
    /// `AppSettings.setSubject` answers whether anything has changed, and `AppModel.setSubject` forgets the session
    /// only when it has. The test goes through what a text field can hand over: nothing, spaces, new words, the same
    /// words again, the same words with a capital letter, and an emptied field.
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
    ///
    /// A code point is one entry of the Unicode table, and a letter with an accent can be one or two of them.
    /// `AppSettings.clean` counts them as the relays do, which the case with the separate accent shows. It trims once
    /// more after the cut. So the subject never ends in a space, and the same words handed over again still count as
    /// unchanged.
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
    ///
    /// `AppModel.setInstruction` hands the text of the LLM settings screen to `AppSettings.setInstruction`. No session
    /// depends on it: `AppModel.ask` reads `AppSettings.note` at the next question, and `AskNote.compose` writes it.
    /// The last checks show that the note goes when the instruction is cleared, and that a language alone is enough to
    /// have one.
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
    ///
    /// `AppModel.init` asks `StoredState` for these three things before anything is on screen. With nothing stored it
    /// becomes a scanner without a relay, and `AppModel.route` then leads to the welcome screen.
    @Test func nothingStoredIsAScannerWithoutRelays() {
        #expect(StoredState.role(in: defaults) == .scanner)
        #expect(StoredState.relays(in: defaults).isEmpty)
        #expect(StoredState.activeRelayID(in: defaults) == nil)
    }

    /// A phone paired before the update finds its relays, its choice and its tokens again.
    ///
    /// Byte for byte what the first version stored: the role as text, the relays as the JSON of a plain JSONEncoder
    /// (Apple's escapes "/") kept as Data, the active relay as its uuidString.
    ///
    /// Everything is put into the defaults as plain text and bytes, without any function of today's app, and then read
    /// through `StoredState`. After that the test goes one step further: a link that spells the address in lower case
    /// must find the relay that was stored with capitals, through `RelayAddress.same`. `AppModel.handle` decides in
    /// this way whether it knows a relay.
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
    ///
    /// `AppModel.role` calls `StoredState.save` whenever it changes, and `AppModel.init` reads the value at the next
    /// start. The test looks at the word in the defaults as well as at the role that comes back, because other versions
    /// of the app read the same word.
    @Test func theRoleIsStoredAsItsName() {
        StoredState.save(.relay, to: defaults)
        #expect(defaults.string(forKey: "role") == "relay" && StoredState.role(in: defaults) == .relay)
        StoredState.save(.scanner, to: defaults)
        #expect(defaults.string(forKey: "role") == "scanner" && StoredState.role(in: defaults) == .scanner)
        defaults.set("server", forKey: "role")  // not a role this version knows
        #expect(StoredState.role(in: defaults) == .scanner)
    }

    /// The other direction: the form has not changed since, down to the field names.
    ///
    /// `AppModel.relays` writes the whole list with `StoredState.save` whenever it changes. Here the bytes are taken
    /// out again and read in three ways: through `StoredState`, with a plain `JSONDecoder` as the first version did,
    /// and as bare JSON to see the names. At the end an empty list is stored, which is what the removal of the last
    /// relay leaves behind.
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
    ///
    /// `AppModel.init` calls `StoredState.relays` before there is a screen that could show an error. With an empty list
    /// the app opens on the welcome screen, and the user can pair the phone again.
    @Test func relaysThatCannotBeReadAreNoRelays() {
        defaults.set(Data("not json".utf8), forKey: "relays")
        #expect(StoredState.relays(in: defaults).isEmpty)
        defaults.set("a string, not data", forKey: "relays")
        #expect(StoredState.relays(in: defaults).isEmpty)
    }

    /// No active relay removes the key, and a text that is no UUID reads as none.
    ///
    /// `AppModel.activeRelayID` stores itself in this way each time another relay is chosen. When nothing useful can be
    /// read, `AppModel.activeRelay` takes the first relay of the list, so a nil here does not sign the phone out.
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
    ///
    /// `AppModel.init` reads the Keychain under this name, and `AppModel.setToken` writes and deletes under it. The
    /// expected name is written out in full and not put together, so a change in `StoredState.tokenKey` cannot change
    /// both sides at once.
    @Test func theTokenKeyIsTheOneTheFirstVersionUsed() {
        #expect(StoredState.tokenKey(for: relayID) == "relay-token.829BDE89-2C30-42EF-A97B-5E75035481CD")
    }

    /// What every other test here relies on: two suites never see each other's values.
    ///
    /// This is a test of a tool and not of the app. A value is stored in the defaults of this test, and a second
    /// `ScratchDefaults`, made beside it, must not find it. `Bench` makes one for every test of the app model, and such
    /// tests may run at the same time.
    @Test func aScratchSuiteStartsEmptyAndIsNotTheAppsOwn() {
        defaults.set(5, forKey: "deadline")
        let other = ScratchDefaults()
        #expect(other.defaults.object(forKey: "deadline") == nil)
        #expect(AppSettings(defaults: other.defaults).deadline == 10)
    }
}
