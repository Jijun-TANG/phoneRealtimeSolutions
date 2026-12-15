//  AccountWireTests.swift — the relay's dates, and the account and history shapes and the refusals,
//  decoded from what the relays really sent (Samples.swift).

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// `WireDate`: the relays' dates, read and written without a formatter.
struct WireDateTests {
    /// Reads a date.
    ///
    /// The tests of this suite compare numbers and not dates, because their expected values are written as seconds. It
    /// asks `WireDate.parse`, the one function that reads the dates in every reply of a relay.
    ///
    /// - Parameter text: `String`.
    /// - Returns: `Double?`, seconds since 1970; nil when the text is no date.
    private func seconds(_ text: String) -> Double? {
        WireDate.parse(text)?.timeIntervalSince1970
    }

    /// Equal to the microsecond, as near as a `Double` can tell.
    ///
    /// It gets what `seconds` has read, and is used where a `Double` cannot hold the fraction exactly, as with
    /// 0.108624. Where the fraction is a half or a quarter the tests compare with `==` instead.
    ///
    /// - Parameters:
    ///   - a: `Double?`.
    ///   - b: `Double`.
    /// - Returns: `Bool`, false when `a` is nil.
    private func close(_ a: Double?, _ b: Double) -> Bool {
        a.map { abs($0 - b) < 0.000_001 } ?? false
    }

    /// `Z` and `+00:00` mean the same. Expected values: Python's datetime.fromisoformat(…).timestamp().
    ///
    /// One instant is read in both spellings, each against the expected number, and then one against the other without
    /// any tolerance. The comparison of a whole session in `AccountWireTests` depends on this: there the same reply
    /// comes once from each relay.
    @Test func pythonAndRustWriteTheSameInstant() {
        #expect(close(seconds("2026-12-08T23:10:40.108624Z"), 1_796_771_440.108624))
        #expect(close(seconds("2026-12-08T23:10:40.108624+00:00"), 1_796_771_440.108624))
        #expect(WireDate.parse("2026-12-08T23:10:40.108624Z") == WireDate.parse("2026-12-08T23:10:40.108624+00:00"))
    }

    /// No fraction at all, then one, two, three and nine digits.
    ///
    /// `WireDate.parse` fills a short fraction up to nine digits before it counts, so `.5` must come out as half a
    /// second and not as five billionths. The cases go through `seconds`, some in each of the two spellings of UTC, the
    /// world's common time.
    @Test func fractionOfZeroToNineDigits() {
        #expect(seconds("2026-12-08T23:10:40Z") == 1_796_771_440)
        #expect(seconds("2026-12-08T23:10:40+00:00") == 1_796_771_440)
        #expect(seconds("2026-12-08T23:10:40.5Z") == 1_796_771_440.5)
        #expect(seconds("2026-12-08T23:10:40.25+00:00") == 1_796_771_440.25)
        #expect(close(seconds("2026-12-08T23:10:40.108Z"), 1_796_771_440.108))
        #expect(close(seconds("2026-12-08T23:10:40.108624999Z"), 1_796_771_440.108625))
        #expect(seconds("2026-12-08T23:10:40.000000000Z") == 1_796_771_440)
    }

    /// East of Greenwich, also across midnight, and west of it.
    ///
    /// The Mac relays only ever write UTC, so a mistake with the sign of an offset would stay hidden behind their
    /// dates. Each case names an instant that the other tests know too, written as a clock in another country shows it.
    /// `WireDate.parse` has to come back to the same number of seconds.
    @Test func offsetsAreSubtracted() {
        #expect(close(seconds("2026-12-09T00:10:40.108624+01:00"), 1_796_771_440.108624))
        #expect(close(seconds("2026-12-08T18:40:40.108624-04:30"), 1_796_771_440.108624))
        #expect(seconds("1970-01-01T01:00:00+01:00") == 0)
    }

    /// Leap years by 4, 100 and 400, dates before 1970, and the first and the last day Python's datetime can write.
    ///
    /// `WireDate.parse` counts the days itself, without a calendar of the system, so that a phone and a test on Linux
    /// read a date the same way. The dates here are those where such a count goes wrong first. The way back, from a
    /// number to a date, is tried in `everyDayOfFourCenturiesRoundTrips`.
    @Test func theCalendarIsGregorian() {
        #expect(seconds("1970-01-01T00:00:00Z") == 0)
        #expect(seconds("2001-01-01T00:00:00Z") == 978_307_200)
        #expect(seconds("1969-12-31T23:59:59.500000Z") == -0.5)
        #expect(seconds("2024-02-29T23:59:59Z") == 1_709_251_199)  // a leap year
        #expect(seconds("2000-02-29T00:00:00Z") == 951_782_400)  // divisible by 400: a leap year
        #expect(seconds("2100-03-01T00:00:00Z") == 4_107_542_400)  // 2100 is not
        #expect(seconds("1900-03-01T00:00:00Z") == -2_203_891_200)
        #expect(seconds("9999-12-31T23:59:59Z") == 253_402_300_799)
        #expect(seconds("0001-01-01T00:00:00Z") == -62_135_596_800)
    }

    /// Near misses: no offset, a day that does not exist, a space too many, digits of another alphabet.
    ///
    /// Swift Testing runs it once for each text in the list. `WireDate.parse` must answer nil and never guess: on the
    /// phone `WireDate.init` makes a `DecodingError` of it, and `RelayClient` turns that into the sentence that the
    /// relay sent something unexpected.
    ///
    /// - Parameter text: `String`.
    @Test(arguments: [
        "", "2026-12-08", "2026-12-08T23:10:40", "2026-12-08T23:10:40.108624", "2026-12-08 23:10:40Z",
        "2026-12-08t23:10:40z", "2026-12-08T23:10:40.Z", "2026-12-08T23:10:40.1234567890Z", "2026-12-08T23:10:40Z ",
        " 2026-12-08T23:10:40Z", "2026-12-08T23:10:40ZZ", "2026-12-08T23:10:40+0000", "2026-12-08T23:10:40+00",
        "2026-12-08T23:10:40+24:00", "2026-12-08T23:10:40+00:60", "2026-13-08T23:10:40Z", "2026-00-08T23:10:40Z",
        "2026-12-32T23:10:40Z", "2026-12-00T23:10:40Z", "2026-02-29T00:00:00Z", "2100-02-29T00:00:00Z",
        "2026-04-31T00:00:00Z", "2026-12-08T24:00:00Z", "2026-12-08T23:60:00Z", "2026-12-08T23:10:60Z",
        "26-12-08T23:10:40Z", "2026-1-08T23:10:40Z", "2026-12-08T23:10:4Z", "2026/12/08T23:10:40Z",
        "٢٠٢٦-12-08T23:10:40Z", "2026-12-08T23:10:40.१Z", "786932000.5", "now",
    ])
    func anythingElseIsNotADate(text: String) {
        #expect(WireDate.parse(text) == nil)
    }

    /// In a field of its own: `null` where the DTO allows it, an error for anything that is no such text.
    ///
    /// A DTO is a type that mirrors the JSON of a reply, and the one here is made for this test only. `Wire.decoder`,
    /// which reads every reply of the app, calls `WireDate.init` for each date in it. One wrong date makes the whole
    /// reply fail, and that is the error the last two checks expect.
    @Test func decodesInsideADTOAndRefusesAnythingElse() throws {
        /// A date that must be there, and one that may be null.
        struct Row: Codable, Equatable {
            let createdAt: WireDate
            let endedAt: WireDate?
        }
        let row = try Wire.decoder.decode(
            Row.self, from: Data(#"{"created_at": "2026-12-08T23:10:40.5Z", "ended_at": null}"#.utf8))
        #expect(row.createdAt.date.timeIntervalSince1970 == 1_796_771_440.5 && row.endedAt == nil)
        #expect(throws: DecodingError.self) {
            try Wire.decoder.decode(Row.self, from: Data(#"{"created_at": "yesterday"}"#.utf8))
        }
        #expect(throws: DecodingError.self) {  // a number is how Relay mode stores dates, never how a relay sends one
            try Wire.decoder.decode(Row.self, from: Data(#"{"created_at": 786932000.5}"#.utf8))
        }
    }

    /// UTC, six digits, `Z`: also before 1970, around leap days, and at dates no relay will ever send.
    ///
    /// The first checks read `WireDate.text`, which `encode` puts into the JSON. Two dates some two thousand years away
    /// are tried as well, because the calculation in `text` must not overflow on them. Then a small type goes out
    /// through `Wire.encoder`, comes back through `Wire.decoder`, and must be equal to what it was.
    @Test func encodesAsThePythonRelayWritesAndReadsItselfBack() throws {
        #expect(WireDate(Date(timeIntervalSince1970: 1_796_771_440.108624)).text == "2026-12-08T23:10:40.108624Z")
        #expect(WireDate(Date(timeIntervalSince1970: 0)).text == "1970-01-01T00:00:00.000000Z")
        #expect(WireDate(Date(timeIntervalSince1970: -0.5)).text == "1969-12-31T23:59:59.500000Z")
        #expect(WireDate(Date(timeIntervalSince1970: 951_782_399)).text == "2000-02-28T23:59:59.000000Z")
        #expect(WireDate(Date(timeIntervalSince1970: 951_782_400)).text == "2000-02-29T00:00:00.000000Z")
        #expect(WireDate(Date(timeIntervalSince1970: 4_107_542_399)).text == "2100-02-28T23:59:59.000000Z")
        // Clamped, never a crash.
        #expect(WireDate(.distantFuture).text.count == 27 && WireDate(.distantPast).text.count == 27)
        /// A date, written and read back.
        struct Row: Codable, Equatable { let createdAt: WireDate }
        let row = Row(createdAt: WireDate(Date(timeIntervalSince1970: 1_796_811_072.123456)))
        let json = try Wire.encoder.encode(row)
        #expect(String(decoding: json, as: UTF8.self) == #"{"created_at":"2026-12-09T10:11:12.123456Z"}"#)
        #expect(try Wire.decoder.decode(Row.self, from: json) == row)
    }

    /// 1900-01-01 … 2299-12-31, one instant per day: the two calendar conversions agree with each other.
    ///
    /// For each day `WireDate.text` writes the date and `WireDate.parse` reads it back, so the two halves of the
    /// calendar check each other. That both are wrong in the same way is excluded by `theCalendarIsGregorian`, where
    /// the expected numbers are written out. The failures are counted and reported once, since one mistake could
    /// otherwise fill the log with thousands of lines.
    @Test func everyDayOfFourCenturiesRoundTrips() {
        var failures = 0
        for day in stride(from: -25_567, to: 120_530, by: 1) {
            let date = Date(timeIntervalSince1970: Double(day) * 86400 + 43_200.25)
            if WireDate.parse(WireDate(date).text) != date { failures += 1 }
        }
        #expect(failures == 0)
    }

    /// The iPad's stored history must survive an update of the app.
    ///
    /// The shape is StoredAsk of Relay/RelayCore.swift: written by Wire.encoder, read by Wire.decoder, a plain
    /// `Date` as a number. A date strategy on either would lose it.
    ///
    /// First the test plays the app of today, which writes an ask and reads it back, and then it reads a file as the
    /// version before wrote it. `RelayCore` reads such a file when Relay mode starts. The test rebuilds its type,
    /// because the package that runs these tests without Xcode has the folder `Core` and not the folder `Relay`.
    @Test func wireDecoderStillReadsTheNumericDatesOfRelayMode() throws {
        /// `StoredAsk`, field for field: Relay mode itself is compiled by Xcode only.
        struct Stored: Codable {
            var clientId: UUID
            var sessionId: UUID
            var result: AskResult
            var createdAt: Date
        }
        let stored = Stored(
            clientId: UUID(), sessionId: UUID(),
            result: AskResult(
                askId: UUID(), status: "answered", deadlineS: 10, ttfaMs: 61, totalMs: 121,
                overheadMs: 0, model: "fake", issues: [], questions: []),
            createdAt: Date(timeIntervalSinceReferenceDate: 786_932_000.5))
        let json = try Wire.encoder.encode([stored])
        #expect(String(decoding: json, as: UTF8.self).contains(#""created_at":786932000.5"#))
        let read = try Wire.decoder.decode([Stored].self, from: json)
        #expect(read.first?.createdAt == stored.createdAt && read.first?.result.askId == stored.result.askId)
        // And a history file written by the version of the app before this one.
        let old =
            #"[{"client_id":"6F1C2A8E-0000-4000-8000-000000000001","session_id":"8162BC77-A7C2-480D-B7C1-D59BD1ECE6EA","created_at":786932000.5,"result":{"ask_id":"0B9D0000-0000-4000-8000-000000000002","status":"late","deadline_s":5,"ttfa_ms":6100,"total_ms":9050,"overhead_ms":2,"model":"fake","issues":[],"questions":[]}}]"#
        let legacy = try Wire.decoder.decode([Stored].self, from: Data(old.utf8))
        #expect(legacy.first?.createdAt == Date(timeIntervalSinceReferenceDate: 786_932_000.5))
    }
}

/// One real AuthResult and what it must decode to.
struct AuthReply: Sendable, CustomTestStringConvertible {
    let name: String
    let json: String
    let signature: String  // the first 8 hex digits of the token's signature
    let created: Bool
    let who: String
    let methods: [String]
    var testDescription: String { name }
}

/// Accounts, history, the ask stream and the refusals, decoded from captured bytes.
struct AccountWireTests {
    /// Decodes a sample with the decoder the app uses.
    ///
    /// Nearly every test of this suite starts here, with a text from `Samples`. On the phone `RelayClient` decodes with
    /// the same `Wire.decoder` but hides the reason for a failure; here the error comes through and says which field is
    /// wrong.
    ///
    /// - Parameters:
    ///   - type: `T.Type`, the DTO.
    ///   - json: `String`, the body of a reply.
    /// - Returns: `T`.
    /// - Throws: `DecodingError` when the shape is another.
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try Wire.decoder.decode(type, from: Data(json.utf8))
    }

    // MARK: History, from the captured bytes

    /// One row, field by field.
    ///
    /// The text is what a Mac relay answered to `GET /v1/sessions`. On the phone `RelayClient.sessions` reads it, and
    /// `AppModel.reloadHistory` then sorts the rows by `startedAt` for the History tab. The reply also has a cost,
    /// which `SessionSummary` leaves out and which must not get in the way.
    @Test func sessionsListDecodesTheRealBytes() throws {
        let sessions = try decode([SessionSummary].self, Samples.sessionsList)
        let session = try #require(sessions.first)
        #expect(sessions.count == 1 && session.id == UUID(uuidString: "829bde89-2c30-42ef-a97b-5e75035481cd"))
        #expect(session.deviceLabel == "iPhone" && session.subject == "culture générale")
        #expect(session.startedAt.text == "2026-12-08T23:10:40.108624Z" && session.endedAt == nil)
        #expect(session.asks == 1 && session.questions == 1 && session.insideDeadline == 1)
        #expect(session.p50TtfaMs == 61 && session.p50OverheadMs == 0)  // "61.0" and "0.0" on the wire
    }

    /// No subject and no median, and an end date whose fraction has one digit.
    ///
    /// A median is the middle one of all the waiting times, and without an answer there is none. The sample is written
    /// by hand, because the Mac relays no longer list such a session. An older one still does, and the row has to be
    /// readable before `AppModel.reloadHistory` can drop it.
    @Test func aSessionWithoutAsksHasNullMedians() throws {
        let session = try #require(try decode([SessionSummary].self, Samples.sessionsListEmptySession).first)
        #expect(session.subject == nil && session.asks == 0 && session.p50TtfaMs == nil && session.p50OverheadMs == nil)
        #expect(session.endedAt?.date.timeIntervalSince1970 == 1_796_805_000.5)
    }

    /// Their dates and their numbers are written differently: the app must not be able to tell who answered.
    ///
    /// The same session was fetched once from each relay with `GET /v1/sessions/{id}`. As a rule the Rust relay answers
    /// this route itself; when it passes the asks on to the Python relay, that one answers this route too. After the
    /// two are compared as a whole, one of them is read field by field, down to the questions that `SessionDetailView`
    /// shows.
    @Test func sessionDetailIsTheSameFromPythonAndRust() throws {
        let python = try decode(SessionDetail.self, Samples.sessionDetailPython)
        let rust = try decode(SessionDetail.self, Samples.sessionDetailRust)
        #expect(python == rust)  // "…108624Z" and "…108624+00:00", 10.0 and 10
        #expect(python.session.id == UUID(uuidString: "829bde89-2c30-42ef-a97b-5e75035481cd"))
        #expect(python.session.deviceLabel == "iPhone" && python.session.subject == "culture générale")
        #expect(python.session.locale == "fr-FR" && python.session.endedAt == nil)
        #expect(python.session.startedAt?.text == "2026-12-08T23:10:40.108624Z")
        let ask = try #require(python.asks.first)
        #expect(python.asks.count == 1 && ask.id == UUID(uuidString: "1ba8bf20-e94b-4025-bf12-74e215ba4ad4"))
        #expect(
            ask.status == "answered" && ask.deadlineS == 10 && ask.ttfaMs == 61 && ask.totalMs == 121
                && ask.overheadMs == 0)
        #expect(ask.model == "fake" && ask.issues.isEmpty && ask.createdAt?.text == "2026-12-08T23:10:40.215203Z")
        let question = try #require(ask.questions?.first)
        #expect(question.kind == "mcq" && question.answer == "B" && question.answerText == "Canberra")
        #expect(question.choices.map(\.label) == ["A", "B", "C", "D"])
        #expect(question.choices[3].keyError == "capitale d'un État, pas du pays")
    }

    /// The iPad relay leaves out what it does not keep, and its ids are in upper case.
    ///
    /// The sample is written by hand after `RelayCore.history`, because no Mac relay can be made to send it.
    /// `AppModel.loadCurrentSession` gets such a reply when the active relay keeps no list of sessions. The checks for
    /// nil prove that the phone can do without the dates and the name of the device.
    @Test func sessionDetailOfRelayModeHasOnlyAnIdAndTheAsks() throws {
        let detail = try decode(SessionDetail.self, Samples.sessionDetailRelayMode)
        #expect(detail.session.id == UUID(uuidString: "8162BC77-A7C2-480D-B7C1-D59BD1ECE6EA"))
        #expect(detail.session.deviceLabel == nil && detail.session.startedAt == nil)
        let ask = try #require(detail.asks.first)
        #expect(ask.status == "late" && ask.deadlineS == 5 && ask.createdAt == nil && ask.issues == ["léger flou"])
        #expect(ask.questions?.first?.accepted == ["AU"])
    }

    /// One hit, field by field, down to the last digits of its similarity.
    ///
    /// Only the Python relay searches, so there is one sample and not one from each. On the phone `RelayClient.search`
    /// reads the reply, and `AppModel.search` puts the hits into the History tab. The similarity says how near in
    /// meaning a question is to the words that were searched for.
    @Test func searchDecodesTheRealBytes() throws {
        let hit = try #require(try decode([SearchHit].self, Samples.search).first)
        #expect(
            hit.id == UUID(uuidString: "24bd5061-01a8-4121-a293-952cef10388b") && hit.kind == "mcq" && hit.lang == "fr")
        #expect(
            hit.questionText == "Quelle est la capitale de l'Australie ?" && hit.answer == "B"
                && hit.answerText == "Canberra")
        #expect(
            hit.explanation.hasPrefix("Canberra est la capitale") && hit.createdAt.text == "2026-12-08T23:10:40.335362Z"
        )
        #expect(abs(hit.similarity - 0.9462259780453801) < 1e-12)
    }

    /// The reply that opens a session, with the fake model behind each time limit.
    ///
    /// `Bench.relayIsUp` scripts this very text for `POST /v1/sessions`, so nearly every test of the app model stands
    /// on it. `AppModel.ensureSession` takes the id, the time limits with their default, the models and the provider
    /// from it. When many tests fail at once, this one says whether the reply is to blame.
    @Test func sessionInfoDecodesTheRealBytes() throws {
        let info = try decode(SessionInfo.self, Samples.sessionCreate)
        #expect(info.sessionId == UUID(uuidString: "829bde89-2c30-42ef-a97b-5e75035481cd") && info.provider == "fake")
        #expect(info.deadlines == [5, 10, 30, 60] && info.defaultDeadlineS == 10 && info.profiles["60"] == "fake")
    }

    /// From the Rust relay: four events in their order, each with its payload.
    ///
    /// The stream has the format of Server-Sent Events: a line with the name of an event, then a line with its data.
    /// `SSEParser.feed` joins the two and `AskEvent.decode` reads the JSON, line after line, as `RelayClient.ask` does
    /// on the phone. The answer stands before the review, and that order is what lets the phone show it early.
    @Test func theCapturedAskStreamDecodesEventByEvent() {
        var parser = SSEParser()
        let events = Samples.askStreamLines.compactMap { parser.feed($0) }.compactMap {
            AskEvent.decode(name: $0.name, data: $0.data)
        }
        guard events.count == 4, case .accepted(let accepted) = events[0], case .answer(let answer) = events[1],
            case .review(let review) = events[2], case .done(let done) = events[3]
        else {
            Issue.record("unexpected events: \(events.count)")
            return
        }
        #expect(accepted.askId == UUID(uuidString: "1ba8bf20-e94b-4025-bf12-74e215ba4ad4") && accepted.deadlineS == 10)
        #expect(
            answer.answers == [QuickAnswer(index: 1, answer: "B", confidence: 0.9)] && answer.ttfaMs == 61
                && !answer.late)
        #expect(review.questions.count == 1 && review.issues.isEmpty)
        #expect(done.status == "answered" && done.totalMs == 121 && done.questions == nil)
    }

    /// Its JSON has a space after every separator; the app reads the same four events.
    ///
    /// With `ASKS_VIA=python` the Rust relay passes the asks on, and the phone gets the stream of the Python relay
    /// without noticing. The lines go the same way as those of the Rust relay, through `SSEParser.feed` and then
    /// `AskEvent.decode`. At the end the id in `done` must be the one from `accepted`, since both speak of one ask.
    @Test func thePythonRelaysStreamDecodesToo() {
        var parser = SSEParser()
        let lines = Samples.askStreamPython.split(separator: "\n").map(String.init)
        let events = lines.compactMap { parser.feed($0) }.compactMap { AskEvent.decode(name: $0.name, data: $0.data) }
        guard events.count == 4, case .accepted(let accepted) = events[0], case .answer(let answer) = events[1],
            case .review(let review) = events[2], case .done(let done) = events[3]
        else {
            Issue.record("unexpected events: \(events.count)")
            return
        }
        #expect(
            accepted.askId == UUID(uuidString: "15f6ac2e-ee46-4be7-b764-81363bad80b4") && accepted.deadlineS == 10
                && accepted.model == "fake")
        #expect(
            answer.answers == [QuickAnswer(index: 1, answer: "B", confidence: 0.9)] && answer.ttfaMs == 214
                && !answer.late)
        #expect(review.questions.first?.choices.map(\.label) == ["A", "B", "C", "D"] && review.issues.isEmpty)
        #expect(
            done.askId == accepted.askId && done.status == "answered" && done.totalMs == 1015 && done.overheadMs == 14)
    }

    /// The Rust relay replays a stored ask for a key it has seen: `deadline_s` is `10`, `done` has `created_at`.
    ///
    /// The phone gets such a stream when its connection broke, the relay finished the ask all the same, and
    /// `RelayClient.ask` sent the same key again. The relay then makes the events from what the database holds and does
    /// not call the model a second time. `AskResult` has no field for the extra date, so it is passed over, and the
    /// rest must read as usual.
    @Test func aReplayedAskDecodesWithItsExtraDate() {
        var parser = SSEParser()
        let lines = Samples.askReplayRust.split(separator: "\n").map(String.init)
        let events = lines.compactMap { parser.feed($0) }.compactMap { AskEvent.decode(name: $0.name, data: $0.data) }
        guard events.count == 4, case .accepted(let accepted) = events[0], case .answer(let answer) = events[1],
            case .review(let review) = events[2], case .done(let done) = events[3]
        else {
            Issue.record("unexpected events: \(events.count)")
            return
        }
        #expect(accepted.askId == UUID(uuidString: "5fc44c43-edc0-41a4-9339-f188ec062129") && accepted.deadlineS == 10)
        #expect(answer.answers.map(\.answer) == ["B"] && answer.ttfaMs == 201 && !answer.late)
        #expect(review.questions.first?.choices[1] == Choice(label: "B", text: "Canberra", keyError: ""))
        #expect(done.status == "answered" && done.deadlineS == 10 && done.totalMs == 1002 && done.issues.isEmpty)
    }

    // MARK: Accounts: what the Python relay really sent

    /// What decides which buttons the sign-in screen has: all four ways, and the two every relay offers.
    ///
    /// The app asks for this before it shows the form: `AppModel.reach` at the first contact with a relay,
    /// `AppModel.loadSignInConfig` for one that is saved already. `SignInState` then works out from it which buttons
    /// there are, and for Google it needs the client id as well. The last body leaves that key out, which must read
    /// like null.
    @Test func authConfigDecodes() throws {
        let full = try decode(AuthConfig.self, Samples.authConfig)
        #expect(full.providers == ["email", "passkey", "apple", "google"] && full.signup == "invite")
        #expect(full.googleClientId == "1234567890-abcdef0123456789.apps.googleusercontent.com")
        let small = try decode(AuthConfig.self, Samples.authConfigEmailOnly)
        #expect(small.providers == ["email", "passkey"] && small.googleClientId == nil && small.signup == "invite")
        #expect(try decode(AuthConfig.self, Samples.authConfigOpen).signup == "open")
        // The address and the key of the project are for the relay's page: the app reads past them.
        #expect(try decode(AuthConfig.self, Samples.authConfigOnline).providers == ["email", "passkey", "supabase"])
        // The relay always sends the key (null); a client still takes a body without it.
        #expect(try decode(AuthConfig.self, #"{"providers": ["email"], "signup": "invite"}"#).googleClientId == nil)
    }

    /// The nonce arrives character for character: the hash the provider gets is made of exactly this text.
    ///
    /// A nonce is a random text that works once and ties the provider's answer to this one sign-in.
    /// `AppModel.refreshChallenge` fetches it for Apple and `AppModel.signInWithGoogle` for Google, and
    /// `SignInSupport.nonceHash` makes the hash. One changed character here, and the relay would refuse a sign-in that
    /// was good.
    @Test func authChallengeDecodes() throws {
        let challenge = try decode(AuthChallenge.self, Samples.authChallenge)
        #expect(
            challenge.nonce == "YvO3isSN1QSky91z6rIqgQAAAABrGee_mIO84SEmvSFkDGiSDk6k1A" && challenge.nonce.count == 54)
        #expect(challenge.expiresIn == 600)
    }

    /// Before and after a rename: the same account, another name.
    ///
    /// The first sample is the reply to `GET /v1/me`, the second the one to `PATCH /v1/me`, which changes the name.
    /// `AppModel.refreshAccount` and `AppModel.rename` put them into `AppModel.account`, and the account screen shows
    /// the result. By `hasPassword` that screen decides whether to ask for the current password.
    @Test func accountDecodes() throws {
        let account = try decode(Account.self, Samples.me)
        #expect(
            account.id == UUID(uuidString: "b0d78ef6-cc37-4617-9909-1610179a641f") && account.name == "Ada Lovelace")
        #expect(account.email == "ada.cf77f4@example.org" && account.methods == ["password"] && account.hasPassword)
        #expect(account.passkeys.isEmpty && account.createdAt.text == "2026-12-09T23:33:59.470481Z")
        let renamed = try decode(Account.self, Samples.mePatch)
        #expect(renamed.id == account.id && renamed.name == "Countess Ada" && renamed.createdAt == account.createdAt)
    }

    /// The user `app.pair` makes: the account screen must do without an email and without methods.
    ///
    /// `app.pair` on the Mac prints a QR code with a finished token in it, so this user never signs in and has nothing
    /// to sign in with. The phone still gets an account with an id, a name and a date. `AccountView` then writes "none"
    /// for the email and names the pairing code as the only method.
    @Test func aPairedUserHasNoEmailAndNoWayIn() throws {
        let account = try decode(Account.self, Samples.mePairUser)
        #expect(account.id == UUID(uuidString: "b70c8dff-0194-4c7b-b519-12df17cf77a4") && account.name == "pair-cf77f4")
        #expect(account.email == nil && account.methods.isEmpty && account.passkeys.isEmpty && !account.hasPassword)
        #expect(account.createdAt.text == "2026-12-09T23:34:03.372993Z")
    }

    /// Just added, used once, and the one left after another was removed.
    ///
    /// Passkeys are made and removed on the relay's web page, and the app only lists them in `AccountView`. So the
    /// three replies are ones that the page gets: for a new passkey, for a sign-in with it, and after one was removed.
    /// A date that is null on the wire must become nil, because the list says "never used" by it.
    @Test func passkeysDecodeUsedAndNeverUsed() throws {
        let added = try decode(Account.self, Samples.mePasskeys)
        #expect(added.methods == ["password", "passkey"] && added.email == "u58b1c1fb59234e@example.org")
        let fresh = try #require(added.passkeys.first)
        #expect(
            added.passkeys.count == 1 && fresh.id == "Y0rTR-DpQou5Rgrcpxi8hskG03EK60qUpAj5EjY2vBg"
                && fresh.name == "Touch ID on the Mac")
        #expect(fresh.createdAt.text == "2026-12-10T00:00:31.572253Z" && fresh.lastUsedAt == nil)  // `null` on the wire
        let used = try #require(try decode(AuthResult.self, Samples.authPasskeyLogin).account.passkeys.first)
        #expect(used.id == fresh.id && used.lastUsedAt?.text == "2026-12-10T00:00:31.588311Z")
        let left = try decode(Account.self, Samples.mePasskeysDelete)
        #expect(
            left.passkeys.map(\.id) == ["uZKLzSvNR9e7t78zEPYeWi7X3f6PeEool0X2J9UVAiY"]
                && left.passkeys.first?.name == "Touch ID")
        #expect(
            left.passkeys.first?.createdAt.text == "2026-12-10T00:00:31.667570Z"
                && left.methods == ["password", "passkey"])
    }

    /// Every route that signs in or replaces a token: one shape, and a token that belongs to the account beside it.
    ///
    /// Swift Testing runs it once for each captured reply, and the list beside it says what that reply must contain.
    /// The app counts on this one shape: `AppModel.finishSignIn` keeps the token and the account whatever the way in
    /// was, and `AppModel.changePassword` does the same after a new password. Each token begins with the id of its
    /// user, which shows that the two belong together.
    ///
    /// - Parameter reply: `AuthReply`, a captured reply, and what it must say.
    @Test(arguments: [
        AuthReply(
            name: "emailSignup", json: Samples.emailSignup, signature: "…a4b9598b", created: true, who: "Ada Lovelace",
            methods: ["password"]),
        AuthReply(
            name: "emailLogin", json: Samples.emailLogin, signature: "…a4b9598b", created: false, who: "Ada Lovelace",
            methods: ["password"]),
        AuthReply(
            name: "emailReset", json: Samples.emailReset, signature: "…ab1d4649", created: false, who: "Countess Ada",
            methods: ["password"]),
        AuthReply(
            name: "mePassword", json: Samples.mePassword, signature: "…00f55990", created: false, who: "Countess Ada",
            methods: ["password"]),
        AuthReply(
            name: "meTokensRotate", json: Samples.meTokensRotate, signature: "…1259f577", created: false,
            who: "Countess Ada", methods: ["password"]),
        AuthReply(
            name: "googleNewAccount", json: Samples.googleNewAccount, signature: "…3057b491", created: true,
            who: "acct-d7581887", methods: ["google"]),
        AuthReply(
            name: "google", json: Samples.google, signature: "…3057b491", created: false, who: "acct-d7581887",
            methods: ["google"]),
        AuthReply(
            name: "appleNewAccount", json: Samples.appleNewAccount, signature: "…661d8bfc", created: true,
            who: "Grace Hopper", methods: ["apple"]),
        AuthReply(
            name: "apple", json: Samples.apple, signature: "…661d8bfc", created: false, who: "Grace Hopper",
            methods: ["apple"]),
        AuthReply(
            name: "authExchange", json: Samples.authExchange, signature: "…d4e3bc86", created: false,
            who: "Ada Lovelace", methods: ["password", "passkey"]),
        AuthReply(
            name: "authExchangePKCE", json: Samples.authExchangePKCE, signature: "…d4e3bc86", created: false,
            who: "Ada Lovelace", methods: ["password", "passkey"]),
        AuthReply(
            name: "authPasskeyLogin", json: Samples.authPasskeyLogin, signature: "…d4e3bc86", created: false,
            who: "Ada Lovelace", methods: ["password", "passkey"]),
    ])
    func everyAuthResultDecodes(reply: AuthReply) throws {
        let result = try decode(AuthResult.self, reply.json)
        // A token is the user id without dashes, a dot, 64 hex digits of signature.
        let parts = result.token.split(separator: ".").map(String.init)
        #expect(
            parts.count == 2
                && parts[0] == result.account.id.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))
        #expect(parts.last?.count == 64 && "…" + (parts.last?.prefix(8) ?? "") == reply.signature)
        #expect(
            result.created == reply.created && result.account.name == reply.who
                && result.account.methods == reply.methods)
        #expect(
            result.account.email?.hasSuffix("@example.org") == true
                && result.account.createdAt.text.hasPrefix("2026-12-"))
    }

    /// A new password, a sign-out everywhere and a reset each end the token before; signing in again does not.
    ///
    /// The relay signs a token over the user and a number, `token_version` in the table `users`, and these three calls
    /// raise that number. The samples come from one account, so the front part of every token is the same and only the
    /// signature differs. That is why `AppModel.changePassword` has to keep the token that comes back: the one it used
    /// is dead.
    @Test func theTokenChangesWhenTheVersionMoves() throws {
        let first = try decode(AuthResult.self, Samples.emailSignup).token
        let again = try decode(AuthResult.self, Samples.emailLogin).token
        #expect(first == Samples.token && first == again)
        let later = try [Samples.mePassword, Samples.meTokensRotate, Samples.emailReset].map {
            try decode(AuthResult.self, $0).token
        }
        #expect(Set(later + [first]).count == 4)  // same user id, four signatures
        #expect(later.allSatisfy { $0.hasPrefix("b0d78ef6cc37461799091610179a641f.") })
    }

    /// Made with a PKCE challenge it is for the web sheet, without one for a QR: only that one has a link.
    ///
    /// PKCE ties a code to the app that asked for it, by a secret that stays on the phone until the code is exchanged.
    /// The relay's page asks for both kinds of code. At the end the link of the second kind is read with `RelayLink`,
    /// as `AppModel.handle` does when somebody has scanned the QR code, and must give back the relay and the code.
    @Test func appCodeDecodesWithAndWithoutTheQR() throws {
        let short = try decode(AppCode.self, Samples.meAppCodePKCE)
        #expect(short.code == "Ipf2z7SLuikHsFHH_0qNae6qM7CODcXT-kWHc3u_yTY" && short.expiresIn == 60)
        #expect(short.link == nil && short.qrSvg == nil)  // the keys are absent, not null
        let qr = try decode(AppCode.self, Samples.meAppCode)
        #expect(qr.code.count == 43 && qr.expiresIn == 120)
        #expect(qr.link == "askrelay://account?url=http%3A%2F%2Fmy-mac.local%3A8000&code=\(qr.code)")
        #expect(
            qr.qrSvg?.hasPrefix(#"<svg width="45mm" height="45mm""#) == true && qr.qrSvg?.hasSuffix("</svg>") == true)
        // And the link is one the app opens.
        let text = try #require(qr.link)
        let link = try #require(URL(string: text))
        let relay = try #require(URL(string: "http://my-mac.local:8000"))
        #expect(RelayLink(link) == .appCode(url: relay, code: qr.code))
    }

    // MARK: Refusals

    /// The response head of a sample.
    ///
    /// The tests of the refusals call this first, because `RelayClient.refusal` wants a real response head and not only
    /// the text of the body. The address in it is made up: the status and `Retry-After` are all that is read.
    ///
    /// - Parameter refusal: `Samples.Refusal`.
    /// - Returns: `HTTPURLResponse`, with its `Retry-After`, when the relay sent one.
    /// - Throws: when the head cannot be made, which fails the test.
    private func response(_ refusal: Samples.Refusal) throws -> HTTPURLResponse {
        let url = try #require(URL(string: "http://mac.local:8000/v1/x"))
        return try #require(
            HTTPURLResponse(
                url: url, statusCode: refusal.status, httpVersion: "HTTP/1.1",
                headerFields: refusal.retryAfter.map { ["Retry-After": $0] } ?? [:]))
    }

    /// The samples are named after their `code`: it must come through, with a sentence for the sign-in form.
    ///
    /// It runs once for each entry of `Samples.refusals`, all captured from the Python relay. `RelayClient.refusal`
    /// reads the body, and `SignInError` then chooses the sentence that the sign-in form or the banner shows. Some
    /// codes were captured more than once, so the test takes the ending of such a name off before it compares.
    ///
    /// - Parameter refusal: `Samples.Refusal`, as it was captured.
    @Test(arguments: Samples.refusals)
    func everyRefusalOfAnAccountRouteNamesItself(refusal: Samples.Refusal) throws {
        let error = RelayClient.refusal(try response(refusal), body: Data(refusal.body.utf8))
        guard case .api(let status, let code, let detail, let retryAfter) = error else {
            Issue.record("\(refusal.name) lost its code: \(error)")
            return
        }
        #expect(
            status == refusal.status
                && "error_" + code
                    == refusal.name.replacingOccurrences(of: "_delete", with: "")
                    .replacingOccurrences(of: "_exchange", with: "").replacingOccurrences(of: "_challenge", with: "")
                    .replacingOccurrences(of: "_http", with: "")
        )
        #expect(
            !detail.isEmpty && detail == error.errorDescription && error.status == refusal.status && error.code == code)
        #expect(retryAfter == refusal.retryAfter.flatMap(Int.init))
        #expect(!SignInError(error).text.isEmpty)
    }

    /// Two seconds for a busy relay, and 899 that the sign-in form shows as 15 minutes.
    ///
    /// `Retry-After` is the header in which the relay says how many seconds to wait. `RelayClient.refusal` takes the
    /// number into the error, and `SignInError` rounds it up to whole minutes for the sentence about too many attempts.
    /// For the busy relay the number stops at the error: its sentence only speaks of a few seconds.
    @Test func theTwoRefusalsWithRetryAfterSayWhenToComeBack() throws {
        let busy = try #require(Samples.refusals.first { $0.name == "error_busy" })
        let throttled = try #require(Samples.refusals.first { $0.name == "error_too_many_attempts" })
        let wait = RelayClient.refusal(try response(busy), body: Data(busy.body.utf8))
        #expect(
            wait == .api(status: 429, code: "busy", detail: "The relay is busy: try again in a moment.", retryAfter: 2))
        let error = RelayClient.refusal(try response(throttled), body: Data(throttled.body.utf8))
        #expect(
            error
                == .api(
                    status: 429, code: "too_many_attempts", detail: "Too many failed attempts: try again later.",
                    retryAfter: 899))
        #expect(SignInError(error) == .tooManyAttempts(minutes: 15))
    }

    /// The token check, the ask path, FastAPI itself and the front door: no code to branch on, and none is made up.
    ///
    /// It runs once for each entry of `Samples.refusalsWithoutCode`. `RelayClient.refusal` must give `RelayError.http`
    /// for all of them, so that the app model decides by the status alone: `AppModel.run`, for example, opens a new
    /// session after a 404. The last check is about the words: without a sentence in the body the user still gets one
    /// with the number.
    ///
    /// - Parameter refusal: `Samples.Refusal`, as it was captured.
    @Test(arguments: Samples.refusalsWithoutCode)
    func aRefusalWithoutCodeKeepsItsStatusAndItsSentence(refusal: Samples.Refusal) throws {
        let error = RelayClient.refusal(try response(refusal), body: Data(refusal.body.utf8))
        guard case .http(let status, let detail) = error else {
            Issue.record("\(refusal.name) should have no code: \(error)")
            return
        }
        #expect(status == refusal.status && error.status == refusal.status && error.code == nil)
        // FastAPI's own 422 has a list under `detail`: no sentence to show, only the status.
        let isList = refusal.body.hasPrefix(#"{"detail":["#)
        #expect(detail.isEmpty == isList)
        #expect(error.errorDescription == (isList ? "The relay answered 422." : "\(detail) (\(refusal.status))"))
    }

    /// The two that must never be mixed up: a 401 can end a sign-in, a Python relay that is down cannot.
    ///
    /// `AppModel.verdict` meets these two when it asks `GET /v1/me` about a refused token. After the 401
    /// `AppModel.confirmToken` signs the phone out. After the 502, which comes from the Rust relay in front when the
    /// Python relay does not answer, it keeps the token. Neither body has a code, so the status is all there is to tell
    /// them apart.
    @Test func theTokenChecksRefusalAndTheFrontDoorsAreWhatTheModelBranchesOn() throws {
        let named = Dictionary(uniqueKeysWithValues: Samples.refusalsWithoutCode.map { ($0.name, $0) })
        let badToken = try #require(named["error_bad_token"])
        let down = try #require(named["front_door_502"])
        let refused = RelayClient.refusal(try response(badToken), body: Data(badToken.body.utf8))
        let noPython = RelayClient.refusal(try response(down), body: Data(down.body.utf8))
        #expect(refused == .http(401, "missing or invalid token"))
        #expect(noPython == .http(502, "the Python relay does not answer at http://127.0.0.1:8811"))
        #expect(SignInError(noPython) == .accountServiceDown)
    }

    /// Better one clear failure than an account without a token on screen.
    ///
    /// Three broken replies go through `decode`: one without its token, one whose id is no id, one with a number where
    /// a text belongs. On the phone `RelayClient` turns each of these errors into `RelayError.badResponse`, and the
    /// model stores nothing of the reply.
    @Test func aMissingFieldIsAnErrorNotAHalfFilledValue() {
        #expect(throws: DecodingError.self) {
            try decode(AuthResult.self, #"{"account": \#(Samples.account), "created": true}"#)
        }
        #expect(throws: DecodingError.self) { try decode(Account.self, #"{"id": "not-a-uuid", "name": "x"}"#) }
        #expect(throws: DecodingError.self) { try decode(AuthChallenge.self, #"{"nonce": 5, "expires_in": 600}"#) }
    }

    /// The way back, with the relay's own names and dates: what is written decodes to an equal value.
    ///
    /// The samples are read with `decode` and written with `Wire.encoder`, and two of them are read once more and
    /// compared as a whole. A field that may be nil and whose name does not fit the contract would go unnoticed on the
    /// way in; written back it is missing or has another name, and the test sees it. The app itself never sends these
    /// types to a relay.
    @Test func theDTOsEncodeBackToTheSnakeCaseContract() throws {
        let account = try decode(Account.self, Samples.mePasskeys)
        let json = String(
            decoding: try Wire.encoder.encode(AuthResult(token: "t", account: account, created: false)), as: UTF8.self)
        #expect(
            json.contains(#""created_at":"2026-12-10T00:00:31.551731Z""#)
                && json.contains(#""created_at":"2026-12-10T00:00:31.572253Z""#))
        #expect(try decode(AuthResult.self, json) == AuthResult(token: "t", account: account, created: false))
        let used = try decode(AuthResult.self, Samples.authExchange)
        #expect(
            String(decoding: try Wire.encoder.encode(used), as: UTF8.self).contains(
                #""last_used_at":"2026-12-10T00:00:31.588311Z""#))
        let summary = try #require(try decode([SessionSummary].self, Samples.sessionsList).first)
        let again = String(decoding: try Wire.encoder.encode(summary), as: UTF8.self)
        #expect(
            again.contains(#""p50_ttfa_ms":61"#) && again.contains(#""inside_deadline":1"#)
                && again.contains(#""device_label""#))
        #expect(try decode(SessionSummary.self, again) == summary)
        let config = try decode(AuthConfig.self, Samples.authConfig)
        #expect(String(decoding: try Wire.encoder.encode(config), as: UTF8.self).contains(#""google_client_id""#))
    }
}
