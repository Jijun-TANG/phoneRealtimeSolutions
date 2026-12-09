//  AccountWireTests.swift — the relay's dates, and the account and history shapes, decoded from
//  what the relays really sent (Samples.swift).

import Foundation
import Testing
@testable import AskRelay

struct WireDateTests {
    private func seconds(_ text: String) -> Double? {
        WireDate.parse(text)?.timeIntervalSince1970
    }

    private func close(_ a: Double?, _ b: Double) -> Bool {
        a.map { abs($0 - b) < 0.000_001 } ?? false
    }

    @Test func pythonAndRustWriteTheSameInstant() {
        // Expected values: Python's datetime.fromisoformat(…).timestamp().
        #expect(close(seconds("2026-12-08T23:10:40.108624Z"), 1_796_771_440.108624))
        #expect(close(seconds("2026-12-08T23:10:40.108624+00:00"), 1_796_771_440.108624))
        #expect(WireDate.parse("2026-12-08T23:10:40.108624Z") == WireDate.parse("2026-12-08T23:10:40.108624+00:00"))
    }

    @Test func fractionOfZeroToNineDigits() {
        #expect(seconds("2026-12-08T23:10:40Z") == 1_796_771_440)
        #expect(seconds("2026-12-08T23:10:40+00:00") == 1_796_771_440)
        #expect(seconds("2026-12-08T23:10:40.5Z") == 1_796_771_440.5)
        #expect(seconds("2026-12-08T23:10:40.25+00:00") == 1_796_771_440.25)
        #expect(close(seconds("2026-12-08T23:10:40.108Z"), 1_796_771_440.108))
        #expect(close(seconds("2026-12-08T23:10:40.108624999Z"), 1_796_771_440.108625))
        #expect(seconds("2026-12-08T23:10:40.000000000Z") == 1_796_771_440)
    }

    @Test func offsetsAreSubtracted() {
        #expect(close(seconds("2026-12-09T00:10:40.108624+01:00"), 1_796_771_440.108624))
        #expect(close(seconds("2026-12-08T18:40:40.108624-04:30"), 1_796_771_440.108624))
        #expect(seconds("1970-01-01T01:00:00+01:00") == 0)
    }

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

    @Test func decodesInsideADTOAndRefusesAnythingElse() throws {
        struct Row: Codable, Equatable { let createdAt: WireDate; let endedAt: WireDate? }
        let row = try Wire.decoder.decode(Row.self, from: Data(#"{"created_at": "2026-12-08T23:10:40.5Z", "ended_at": null}"#.utf8))
        #expect(row.createdAt.date.timeIntervalSince1970 == 1_796_771_440.5 && row.endedAt == nil)
        #expect(throws: DecodingError.self) {
            try Wire.decoder.decode(Row.self, from: Data(#"{"created_at": "yesterday"}"#.utf8))
        }
        #expect(throws: DecodingError.self) {  // a number is how Relay mode stores dates, never how a relay sends one
            try Wire.decoder.decode(Row.self, from: Data(#"{"created_at": 786932000.5}"#.utf8))
        }
    }

    @Test func encodesAsThePythonRelayWritesAndReadsItselfBack() throws {
        #expect(WireDate(Date(timeIntervalSince1970: 1_796_771_440.108624)).text == "2026-12-08T23:10:40.108624Z")
        #expect(WireDate(Date(timeIntervalSince1970: 0)).text == "1970-01-01T00:00:00.000000Z")
        #expect(WireDate(Date(timeIntervalSince1970: -0.5)).text == "1969-12-31T23:59:59.500000Z")
        #expect(WireDate(Date(timeIntervalSince1970: 951_782_399)).text == "2000-02-28T23:59:59.000000Z")
        #expect(WireDate(Date(timeIntervalSince1970: 951_782_400)).text == "2000-02-29T00:00:00.000000Z")
        #expect(WireDate(Date(timeIntervalSince1970: 4_107_542_399)).text == "2100-02-28T23:59:59.000000Z")
        #expect(WireDate(.distantFuture).text.count == 27 && WireDate(.distantPast).text.count == 27)  // clamped, never a crash
        struct Row: Codable, Equatable { let createdAt: WireDate }
        let row = Row(createdAt: WireDate(Date(timeIntervalSince1970: 1_796_811_072.123456)))
        let json = try Wire.encoder.encode(row)
        #expect(String(decoding: json, as: UTF8.self) == #"{"created_at":"2026-12-09T10:11:12.123456Z"}"#)
        #expect(try Wire.decoder.decode(Row.self, from: json) == row)
    }

    @Test func everyDayOfFourCenturiesRoundTrips() {
        // 1900-01-01 … 2300-01-01, one instant per day: the two calendar conversions agree with each other.
        var failures = 0
        for day in stride(from: -25_567, to: 120_530, by: 1) {
            let date = Date(timeIntervalSince1970: Double(day) * 86400 + 43_200.25)
            if WireDate.parse(WireDate(date).text) != date { failures += 1 }
        }
        #expect(failures == 0)
    }

    @Test func wireDecoderStillReadsTheNumericDatesOfRelayMode() throws {
        // The shape of Relay mode's stored history (StoredAsk in Relay/RelayCore.swift): written by
        // Wire.encoder, read by Wire.decoder, a plain `Date` as a number. A date strategy on either would lose it.
        struct Stored: Codable { var clientId: UUID; var sessionId: UUID; var result: AskResult; var createdAt: Date }
        let stored = Stored(clientId: UUID(), sessionId: UUID(),
                            result: AskResult(askId: UUID(), status: "answered", deadlineS: 10, ttfaMs: 61, totalMs: 121,
                                              overheadMs: 0, model: "fake", issues: [], questions: []),
                            createdAt: Date(timeIntervalSinceReferenceDate: 786_932_000.5))
        let json = try Wire.encoder.encode([stored])
        #expect(String(decoding: json, as: UTF8.self).contains(#""created_at":786932000.5"#))
        let read = try Wire.decoder.decode([Stored].self, from: json)
        #expect(read.first?.createdAt == stored.createdAt && read.first?.result.askId == stored.result.askId)
        // And a history file written by the version of the app before this one.
        let old = #"[{"client_id":"6F1C2A8E-0000-4000-8000-000000000001","session_id":"8162BC77-A7C2-480D-B7C1-D59BD1ECE6EA","created_at":786932000.5,"result":{"ask_id":"0B9D0000-0000-4000-8000-000000000002","status":"late","deadline_s":5,"ttfa_ms":6100,"total_ms":9050,"overhead_ms":2,"model":"fake","issues":[],"questions":[]}}]"#
        let legacy = try Wire.decoder.decode([Stored].self, from: Data(old.utf8))
        #expect(legacy.first?.createdAt == Date(timeIntervalSinceReferenceDate: 786_932_000.5))
    }
}

struct AccountWireTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try Wire.decoder.decode(type, from: Data(json.utf8))
    }

    // MARK: History, from the captured bytes

    @Test func sessionsListDecodesTheRealBytes() throws {
        let sessions = try decode([SessionSummary].self, Samples.sessionsList)
        let session = try #require(sessions.first)
        #expect(sessions.count == 1 && session.id == UUID(uuidString: "829bde89-2c30-42ef-a97b-5e75035481cd"))
        #expect(session.deviceLabel == "iPhone" && session.subject == "culture générale")
        #expect(session.startedAt.text == "2026-12-08T23:10:40.108624Z" && session.endedAt == nil)
        #expect(session.asks == 1 && session.questions == 1 && session.insideDeadline == 1)
        #expect(session.p50TtfaMs == 61 && session.p50OverheadMs == 0)  // "61.0" and "0.0" on the wire
    }

    @Test func aSessionWithoutAsksHasNullMedians() throws {
        let session = try #require(try decode([SessionSummary].self, Samples.sessionsListEmptySession).first)
        #expect(session.subject == nil && session.asks == 0 && session.p50TtfaMs == nil && session.p50OverheadMs == nil)
        #expect(session.endedAt?.date.timeIntervalSince1970 == 1_796_805_000.5)
    }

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
        #expect(ask.status == "answered" && ask.deadlineS == 10 && ask.ttfaMs == 61 && ask.totalMs == 121 && ask.overheadMs == 0)
        #expect(ask.model == "fake" && ask.issues.isEmpty && ask.createdAt?.text == "2026-12-08T23:10:40.215203Z")
        let question = try #require(ask.questions?.first)
        #expect(question.kind == "mcq" && question.answer == "B" && question.answerText == "Canberra")
        #expect(question.choices.map(\.label) == ["A", "B", "C", "D"])
        #expect(question.choices[3].keyError == "capitale d'un État, pas du pays")
    }

    @Test func sessionDetailOfRelayModeHasOnlyAnIdAndTheAsks() throws {
        let detail = try decode(SessionDetail.self, Samples.sessionDetailRelayMode)
        #expect(detail.session.id == UUID(uuidString: "8162BC77-A7C2-480D-B7C1-D59BD1ECE6EA"))
        #expect(detail.session.deviceLabel == nil && detail.session.startedAt == nil)
        let ask = try #require(detail.asks.first)
        #expect(ask.status == "late" && ask.deadlineS == 5 && ask.createdAt == nil && ask.issues == ["léger flou"])
        #expect(ask.questions?.first?.accepted == ["AU"])
    }

    @Test func searchDecodesTheRealBytes() throws {
        let hit = try #require(try decode([SearchHit].self, Samples.search).first)
        #expect(hit.id == UUID(uuidString: "24bd5061-01a8-4121-a293-952cef10388b") && hit.kind == "mcq" && hit.lang == "fr")
        #expect(hit.questionText == "Quelle est la capitale de l'Australie ?" && hit.answer == "B" && hit.answerText == "Canberra")
        #expect(hit.explanation.hasPrefix("Canberra est la capitale") && hit.createdAt.text == "2026-12-08T23:10:40.335362Z")
        #expect(abs(hit.similarity - 0.9462259780453801) < 1e-12)
    }

    @Test func sessionInfoDecodesTheRealBytes() throws {
        let info = try decode(SessionInfo.self, Samples.sessionCreate)
        #expect(info.sessionId == UUID(uuidString: "829bde89-2c30-42ef-a97b-5e75035481cd") && info.provider == "fake")
        #expect(info.deadlines == [5, 10, 30, 60] && info.defaultDeadlineS == 10 && info.profiles["60"] == "fake")
    }

    @Test func theCapturedAskStreamDecodesEventByEvent() {
        var parser = SSEParser()
        let events = Samples.askStreamLines.compactMap { parser.feed($0) }.compactMap { AskEvent.decode(name: $0.name, data: $0.data) }
        guard events.count == 4, case .accepted(let accepted) = events[0], case .answer(let answer) = events[1],
              case .review(let review) = events[2], case .done(let done) = events[3] else {
            Issue.record("unexpected events: \(events.count)")
            return
        }
        #expect(accepted.askId == UUID(uuidString: "1ba8bf20-e94b-4025-bf12-74e215ba4ad4") && accepted.deadlineS == 10)
        #expect(answer.answers == [QuickAnswer(index: 1, answer: "B", confidence: 0.9)] && answer.ttfaMs == 61 && !answer.late)
        #expect(review.questions.count == 1 && review.issues.isEmpty)
        #expect(done.status == "answered" && done.totalMs == 121 && done.questions == nil)
    }

    // MARK: Accounts, from the contract

    @Test func authConfigDecodes() throws {
        let full = try decode(AuthConfig.self, Samples.authConfig)
        #expect(full.providers == ["email", "passkey", "apple", "google"] && full.signup == "invite")
        #expect(full.googleClientId == "1234567890-abcdefghijklmnopqrstuvwxyz012345.apps.googleusercontent.com")
        let small = try decode(AuthConfig.self, Samples.authConfigEmailOnly)
        #expect(small.providers == ["email", "passkey"] && small.googleClientId == nil)
        // The key may be missing instead of null.
        #expect(try decode(AuthConfig.self, #"{"providers": ["email"], "signup": "invite"}"#).googleClientId == nil)
    }

    @Test func authChallengeDecodes() throws {
        let challenge = try decode(AuthChallenge.self, Samples.authChallenge)
        #expect(challenge.nonce.count == 54 && challenge.expiresIn == 600)
    }

    @Test func accountDecodes() throws {
        let account = try decode(Account.self, Samples.account)
        #expect(account.id == UUID(uuidString: "5f0c1e6a-9b7d-4c3e-8a2f-1b0c9d8e7f6a") && account.name == "Ada Lovelace")
        #expect(account.email == "ada@example.com" && account.methods == ["password", "passkey"] && account.hasPassword)
        #expect(account.createdAt.text == "2026-12-09T10:11:12.123456Z")
        #expect(account.passkeys.map(\.id) == ["kZ3vX0mQpL7sT2uW9yB4cA", "Qm9iJ3MgaVBob25l"])
        #expect(account.passkeys[0].name == "MacBook Touch ID" && account.passkeys[0].lastUsedAt == nil)
        #expect(account.passkeys[0].createdAt.text == "2026-12-09T10:12:00.000001Z")
        #expect(account.passkeys[1].lastUsedAt?.text == "2026-12-09T11:05:30.250000Z")
    }

    @Test func aPairedUserHasNoEmailAndNoWayIn() throws {
        let account = try decode(Account.self, Samples.accountOfAPairedUser)
        #expect(account.name == "me" && account.email == nil && account.methods.isEmpty && account.passkeys.isEmpty)
        #expect(!account.hasPassword)
    }

    @Test func authResultDecodes() throws {
        let result = try decode(AuthResult.self, Samples.authResult)
        #expect(result.token == Samples.token && result.created && result.account.email == "ada@example.com")
    }

    @Test func appCodeDecodesWithAndWithoutTheQR() throws {
        let short = try decode(AppCode.self, Samples.appCode)
        #expect(short.code.count == 43 && short.expiresIn == 60 && short.link == nil && short.qrSvg == nil)
        let qr = try decode(AppCode.self, Samples.appCodeForQR)
        #expect(qr.expiresIn == 120 && qr.qrSvg?.hasPrefix("<svg") == true)
        #expect(qr.link == "askrelay://account?url=http%3A%2F%2Fmac.local%3A8000&code=\(qr.code)")
    }

    @Test func aMissingFieldIsAnErrorNotAHalfFilledValue() {
        #expect(throws: DecodingError.self) { try decode(AuthResult.self, #"{"account": \#(Samples.account), "created": true}"#) }
        #expect(throws: DecodingError.self) { try decode(Account.self, #"{"id": "not-a-uuid", "name": "x"}"#) }
        #expect(throws: DecodingError.self) { try decode(AuthChallenge.self, #"{"nonce": 5, "expires_in": 600}"#) }
    }

    @Test func theDTOsEncodeBackToTheSnakeCaseContract() throws {
        let account = try decode(Account.self, Samples.account)
        let json = String(decoding: try Wire.encoder.encode(AuthResult(token: "t", account: account, created: false)), as: UTF8.self)
        #expect(json.contains(#""created_at":"2026-12-09T10:11:12.123456Z""#) && json.contains(#""last_used_at""#))
        #expect(try decode(AuthResult.self, json) == AuthResult(token: "t", account: account, created: false))
        let summary = try #require(try decode([SessionSummary].self, Samples.sessionsList).first)
        let again = String(decoding: try Wire.encoder.encode(summary), as: UTF8.self)
        #expect(again.contains(#""p50_ttfa_ms":61"#) && again.contains(#""inside_deadline":1"#) && again.contains(#""device_label""#))
        #expect(try decode(SessionSummary.self, again) == summary)
        let config = try decode(AuthConfig.self, Samples.authConfig)
        #expect(String(decoding: try Wire.encoder.encode(config), as: UTF8.self).contains(#""google_client_id""#))
    }
}
