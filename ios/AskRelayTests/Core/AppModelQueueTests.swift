//  AppModelQueueTests.swift — more than one question: those in line while another waits for its answer, a question
//  tried again, and the photos of an answered one that the relay could not store.

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Answer mode over a relay whose streams stay open until the test goes on with them.
@MainActor
struct AppModelQueueTests {
    let bench = Bench()
    /// The captured stream in three parts: `accepted`, `answer`, then `review` and `done`.
    let accepted = Array(Samples.askStreamLines.prefix(2))
    let answer = Array(Samples.askStreamLines[2..<4])
    let rest = Array(Samples.askStreamLines.suffix(4))

    /// Every ask request the relay has received, retries included.
    private var asksSent: [URLRequest] { bench.sent("POST", Bench.asksPath) }

    /// The asks these requests were for, in the order they came in.
    private var keysSent: [String?] { asksSent.map { $0.value(forHTTPHeaderField: "Idempotency-Key") } }

    /// A signed-in phone with an open session, and no warm-up calls.
    ///
    /// - Parameter replies: `FakeTransport.Reply...`, what the relay answers to the asks, in order.
    /// - Returns: `AppModel`.
    private func phone(_ replies: FakeTransport.Reply...) async -> AppModel {
        let (model, _) = bench.signedIn()
        for reply in replies { bench.transport.on("POST", Bench.asksPath, reply) }
        await model.prepare()
        model.pause()
        return model
    }

    /// Sends a question of one photo, the way the buttons do.
    ///
    /// - Parameters:
    ///   - text: `String`, in place of the photo.
    ///   - model: `AppModel`.
    /// - Returns: `UUID`, its ask.
    /// - Throws: when the model did not take it.
    private func send(_ text: String, with model: AppModel) throws -> UUID {
        let before = model.asks.count
        try #require(model.shutter())
        model.photoTaken(Data(text.utf8))
        model.sendPages()
        try #require(model.asks.count == before + 1 && model.capture.phase == .aiming)
        return try #require(model.asks.first?.id)
    }

    /// Waits for something the model does in a task of its own.
    ///
    /// - Parameter condition: `() -> Bool`.
    /// - Throws: when it is not true after two seconds.
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<2000 where !condition() { try await Task.sleep(for: .milliseconds(1)) }
        try #require(condition())
    }

    /// One ask of the list.
    ///
    /// - Parameters:
    ///   - id: `UUID`.
    ///   - model: `AppModel`.
    /// - Returns: `AskItem`.
    /// - Throws: when it is not on the list.
    private func item(_ id: UUID, of model: AppModel) throws -> AskItem {
        try #require(model.asks.first { $0.id == id })
    }

    /// The lines of a `done` event.
    ///
    /// - Parameters:
    ///   - status: `String`.
    ///   - more: `String`, further JSON fields, with a comma in front.
    /// - Returns: `[String]`.
    nonisolated private static func done(_ status: String, _ more: String = "") -> [String] {
        ["event: done", #"data: {"status":"\#(status)","issues":["cut"]\#(more)}"#]
    }

    // MARK: In line

    /// The camera and Send are never blocked. The relay gets one question at a time, in the order of sending, the next
    /// one the moment an answer is there.
    @Test func questionsGoOutOneByOneInTheOrderTheyWereSent() async throws {
        let model = await phone(.stream(accepted, then: .hang))
        let first = try send("A", with: model)
        let second = try send("B", with: model)
        model.settings.confirmBeforeSending = false  // a photo sent at once stands in line too
        try #require(model.shutter())
        await model.photoTaken(Data("C".utf8)).value
        let third = model.asks[0].id
        #expect(model.asking == first && model.queue == [second, third] && asksSent.count <= 1)
        #expect([first, second, third].map(model.placeInLine) == [nil, "Next in line", "Number 2 in line"])

        for (index, next) in [second, third].enumerated() {
            try await until { asksSent.count == index + 1 }
            bench.transport.resume(index, answer + rest)
            try await until { model.asking == next }
            #expect(model.placeInLine(next) == nil)
        }
        #expect(model.queue.isEmpty)
        try await until { asksSent.count == 3 }
        bench.transport.resume(2, answer + rest)
        try await until { model.asks.allSatisfy { $0.phase == .done } }
        #expect(model.asking == nil && keysSent == [first, second, third].map { $0.uuidString.lowercased() })
        #expect(zip(asksSent, ["A", "B", "C"]).allSatisfy { $0.bodyText.contains("\r\n\r\n\($1)\r\n") })
    }

    /// The slot belongs to the question that waits: the end of an earlier one's review is not its answer.
    @Test func theEndOfAReviewMakesNoRoomWhileANewerQuestionWaits() async throws {
        let model = await phone(.stream(accepted + answer, then: .hang), .stream(accepted, then: .hang))
        let first = try send("A", with: model)
        try await until { model.asking == nil }
        let second = try send("B", with: model)
        try await until { asksSent.count == 2 }
        bench.transport.resume(0, rest)
        try await until { model.asks.last?.phase == .done }
        let third = try send("C", with: model)
        #expect(model.asking == second && model.queue == [third])
        try await Task.sleep(for: .milliseconds(20))
        #expect(asksSent.count == 2)

        bench.transport.resume(1, answer, then: .hang)  // an answer does let it go, with its own review still to come
        try await until { asksSent.count == 3 }
        #expect(try item(first, of: model).phase == .done && model.asking == third)
    }

    /// Whatever ends a question without an answer, the next one goes out.
    ///
    /// - Parameter ending: `FakeTransport.Reply`.
    @Test(arguments: [
        FakeTransport.Reply.stream(done("failed")), .stream(done("refused")), .status(500, detail: "broken"),
        .status(422, detail: "images must be JPEG"), .failure(RelayError.badResponse), .failure(URLError(.cancelled)),
    ])
    func aQuestionThatEndsWithoutAnAnswerLetsTheNextOneGo(ending: FakeTransport.Reply) async throws {
        let model = await phone(ending, .stream(accepted + answer + rest))
        _ = try send("A", with: model)
        let second = try send("B", with: model)
        #expect(model.queue == [second])
        try await until { model.asks.first?.phase == .done }
        #expect(model.asking == nil && model.queue.isEmpty && keysSent.last == second.uuidString.lowercased())
    }

    /// The stream of a cancelled task ends without an error, and the question must not keep the others waiting.
    @Test func aCancelledQuestionLetsTheNextOneGo() async throws {
        let model = await phone(.stream(accepted, then: .hang), .stream(accepted + answer + rest))
        let task = model.ask(jpegs: [Data("A".utf8)], tapped: .now)
        _ = try send("B", with: model)
        try await until { asksSent.count == 1 }
        task.cancel()
        try await until { model.asks.first?.phase == .done }
        #expect(model.asking == nil && model.queue.isEmpty)
    }

    /// The relay counts from the moment it gets the question, so the phone does too: the wait in line is not on the
    /// clock. A question that did not wait keeps the clock of its tap.
    @Test func theClockOfAQuestionInLineStartsWhenItGoesOut() async throws {
        let model = await phone(.stream(accepted, then: .hang), .stream(accepted + answer + rest))
        let tapped = ContinuousClock.now - .seconds(20)
        model.ask(jpegs: [Data("A".utf8)], tapped: tapped)
        model.ask(jpegs: [Data("B".utf8)], tapped: tapped)
        #expect(model.asks.allSatisfy { $0.startedAt.timeIntervalSinceNow < -19 && $0.deadline == 10 })
        try await until { asksSent.count == 1 }
        bench.transport.resume(0, answer + rest)
        try await until { model.asks.allSatisfy { $0.phase == .done } }
        let (waited, atOnce) = (model.asks[0], model.asks[1])
        #expect(waited.startedAt.timeIntervalSinceNow > -10 && (waited.clientMs ?? .max) < 10_000 && !waited.late)
        #expect(atOnce.startedAt.timeIntervalSinceNow < -19 && (atOnce.clientMs ?? 0) >= 20_000 && atOnce.late)
    }

    /// The list is cut at 50 cards, oldest first, but never by a question that has no answer yet.
    @Test func theListNeverDropsAQuestionThatStillWaits() async throws {
        let model = await phone(.stream(accepted + answer + rest))
        for _ in 0..<51 { await model.ask(jpegs: [Data("done".utf8)], tapped: .now).value }
        #expect(model.asks.count == 50)

        bench.transport.on("POST", Bench.asksPath, .stream(accepted, then: .hang))
        await model.ask(jpegs: [Data("done".utf8)], tapped: .now).value  // takes the last of the replies above
        let waiting = (0..<60).map { number in
            model.ask(jpegs: [Data("\(number)".utf8)], tapped: .now)
            return model.asks[0].id
        }
        #expect(model.asks.map(\.id) == waiting.reversed() && model.queue == Array(waiting.dropFirst()))
    }

    /// Nothing of the old session is left, and what it still has on the wire can neither make room nor take the slot.
    ///
    /// - Parameter ending: `RelayError?`, how the old stream breaks, nil for an answer and an end in good order.
    @Test(arguments: [nil, RelayError.http(404, "unknown session"), RelayError.http(401, "")] as [RelayError?])
    func aSessionThatWasLeftHasNoSayInTheNext(ending: RelayError?) async throws {
        let model = await phone(.stream(accepted, then: .hang))
        _ = try send("A", with: model)
        _ = try send("B", with: model)
        try await until { asksSent.count == 1 }
        await model.newSession().value
        model.pause()
        #expect(model.asking == nil && model.queue.isEmpty && model.asks.isEmpty)
        let session = model.sessionID

        let third = try send("C", with: model)
        let fourth = try send("D", with: model)
        try await until { asksSent.count == 2 }
        if let ending {
            bench.transport.resume(0, [], then: .fail(ending))
        } else {
            bench.transport.resume(0, answer + rest)
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(model.asking == third && model.queue == [fourth] && asksSent.count == 2)
        #expect(model.sessionID == session && session != nil && model.notice == nil && model.status.isOnline)
        #expect(bench.sent("GET", "/v1/me").isEmpty)
    }

    /// The other two ways to leave a session empty the line as well.
    @Test func anotherRelayAndSigningOutEmptyTheLine() async throws {
        let other = bench.save(RelayProfile(name: "Other", kind: "mac", baseURL: Bench.secure), token: "tok-2")
        let model = await phone(.stream(accepted, then: .hang))
        for leave in [{ _ = model.select(other) }, { model.signOut() }] {
            _ = try send("A", with: model)
            _ = try send("B", with: model)
            leave()
            model.pause()
            #expect(model.asking == nil && model.queue.isEmpty && model.asks.isEmpty)
        }
    }

    /// The first question was still opening its session when another relay was chosen: that session is not for it.
    @Test func aSessionOpenedOnTheRelayLeftBehindIsNotUsed() async throws {
        let other = bench.save(RelayProfile(name: "Other", kind: "mac", baseURL: Bench.secure), token: "tok-2")
        let (model, _) = bench.signedIn()
        let theirs = "00000000-2c30-42ef-a97b-5e75035481cd"
        var slow = FakeTransport.Reply.json(Samples.sessionCreate, status: 201)
        slow.delay = .milliseconds(60)
        bench.transport.on("POST", "/v1/sessions", slow)
        bench.transport.on(
            "POST", "/v1/sessions",
            .json(Samples.sessionCreate.replacingOccurrences(of: Bench.sessionID, with: theirs), status: 201))
        await model.prepare()  // the session scripted by the bench
        model.pause()
        model.setSubject("histoire")  // the next ask opens another one
        let task = model.ask(jpegs: [Data("A".utf8)], tapped: .now)
        try await until { bench.sent("POST", "/v1/sessions").count == 2 }
        await model.select(other).value
        model.pause()
        await task.value
        #expect(model.sessionID?.uuidString.lowercased() == theirs && asksSent.isEmpty)
    }

    /// A relay's number is compared, never converted: `Int(1e300)` stops the app.
    @Test func aDefaultTimeLimitThatIsNoWholeNumberDoesNotStopTheApp() async {
        bench.defaults.set(45, forKey: "deadline")
        bench.save(RelayProfile(name: "Studio", kind: "mac", baseURL: Bench.mac))
        bench.transport.on("GET", "/healthz", .json(Bench.health))
        let odd = Samples.sessionCreate.replacingOccurrences(of: "10.0", with: "1e300")
            .replacingOccurrences(of: "[5,10,30,60]", with: "[-1,0,5,10,9223372036854775807]")
        bench.transport.on("POST", "/v1/sessions", .json(odd, status: 201))
        let model = bench.model()
        await model.prepare()
        model.pause()
        #expect(model.deadlines == [5, 10] && model.settings.deadline == 5)
    }

    // MARK: Try again

    /// The answer of the first try may be wrong or late: nothing of it is left, and the countdown starts again.
    @Test func aRetryStartsAfreshWithTheSameKeyAndPhotos() async throws {
        let model = await phone(
            .stream(accepted + answer + ["event: timeout", "data: {}"] + Self.done("failed")),
            .stream(accepted, then: .hang))
        model.setInstruction("Be brief.")
        model.ask(jpegs: [Data("A".utf8)], tapped: .now - .seconds(20))
        let failed = model.asks[0].id
        try await until { model.asks.first?.phase == .failed("cut") }
        let first = try item(failed, of: model)
        #expect(first.late && first.timedOut && first.clientMs != nil && !first.answers.isEmpty)
        model.setInstruction("Something else.")

        model.retry(failed)
        model.retry(failed)  // a second tap on a button that is already gone
        var fresh = try item(failed, of: model)
        #expect(fresh.startedAt.timeIntervalSinceNow > -10 && model.asking == failed && model.queue.isEmpty)
        fresh.startedAt = first.startedAt
        #expect(
            fresh
                == AskItem(
                    id: failed, startedAt: first.startedAt, deadline: first.deadline, jpegs: first.jpegs,
                    prepMs: first.prepMs, note: first.note))
        try await until { asksSent.count == 2 }
        #expect(Set(keysSent).count == 1 && asksSent.allSatisfy { $0.bodyText.contains("Be brief.") })
        bench.transport.resume(0, answer + rest)
        try await until { model.asks.first?.phase == .done }
        #expect(!model.asks[0].late && (model.asks[0].clientMs ?? .max) < 10_000)
    }

    /// A question tried again waits for its turn like a new one.
    @Test func aRetryStandsInLine() async throws {
        let model = await phone(
            .stream(Self.done("failed")), .stream(accepted, then: .hang), .stream(accepted + answer + rest))
        let first = try send("A", with: model)
        try await until { model.asking == nil }
        let second = try send("B", with: model)
        model.retry(first, words: "Only the table.")
        model.retry(first, words: "Sent twice.")
        #expect(model.asking == second && model.queue == [first] && model.placeInLine(first) == "Next in line")
        try await until { asksSent.count == 2 }
        bench.transport.resume(0, answer + rest)
        try await until { model.asks.allSatisfy { $0.phase == .done } }
        #expect(asksSent.count == 3 && model.asks.map(\.id) == [second, first])  // the card keeps its place
        #expect(asksSent[2].bodyText.contains("in the photo.\nOnly the table.\r\n") && asksSent[1].noteField == nil)
    }

    /// What is typed on Try again goes out behind the note, trimmed. The next words take its place, and nothing typed
    /// means the ask as it was. The field shows what went out last.
    @Test func theWordsOfATryTakeThePlaceOfTheEarlierOnes() async throws {
        let model = await phone(.stream(Self.done("failed")))
        model.setInstruction("Be brief.")
        let id = try send("A", with: model)
        try await until { model.asks.first?.phase == .failed("cut") }
        let note = "Answer the question(s) in the photo. Be brief."
        for (typed, words) in [
            ("  Only question 2. \n", "Only question 2."), ("The table.", "The table."), (" \n", ""),
        ] {
            await model.retry(id, words: typed).value
            let failed = try item(id, of: model)
            #expect(failed.words == words && failed.note == note && failed.phase == .failed("cut"))
            #expect(asksSent.last?.noteField == (words.isEmpty ? note : "\(note)\n\(words)"))
        }
        #expect(asksSent.count == 4 && Set(keysSent).count == 1)
        // As long as a custom instruction may be, and not a character more.
        await model.retry(id, words: String(repeating: "w", count: 600)).value
        #expect(try item(id, of: model).words.count == AppSettings.instructionLimit)
    }

    /// The pop-up of Try again may still be open when its question has left the list: Send then does nothing.
    @Test func tryAgainOfAQuestionThatIsGoneSendsNothing() async throws {
        let model = await phone(.stream(Self.done("failed")))
        let id = try send("A", with: model)
        try await until { model.asks.first?.phase == .failed("cut") }
        await model.newSession().value
        model.pause()
        await model.retry(id, words: "Only question 2.").value
        #expect(model.asks.isEmpty && model.asking == nil && asksSent.count == 1)
    }

    /// The first try is over for the relay, not yet for the phone, when Try again is tapped: the end of the one must
    /// not make room in the name of the other.
    @Test func theEndOfTheFirstTryMakesNoRoomForTheSecond() async throws {
        let model = await phone(
            .stream(Self.done("failed"), then: .hang), .stream(accepted, then: .hang))
        let first = try send("A", with: model)
        try await until { model.asks.first?.phase == .failed("cut") }
        model.retry(first)
        let second = try send("B", with: model)
        try await until { asksSent.count == 2 }
        bench.transport.resume(0, [])
        try await Task.sleep(for: .milliseconds(20))
        #expect(model.asking == first && model.queue == [second] && asksSent.count == 2)
    }

    /// The relay keeps a refusal and would send it back as it is: there is nothing to try again.
    @Test func aRefusalOfTheModelIsFinal() async throws {
        let model = await phone(.stream(Self.done("refused")))
        let id = try send("A", with: model)
        try await until { model.asks.first?.phase == .failed("cut") }
        await model.retry(id).value
        #expect(model.asks[0].jpegs.isEmpty && model.asks[0].phase == .failed("cut") && asksSent.count == 1)
    }

    // MARK: Photos the relay could not store

    /// The answer stays and is not spoken again, the same ask goes out beside the question asked now, and the prompt
    /// goes once the relay has the photos.
    @Test func thePhotosAreSentAgainBesideTheQuestionAskedNow() async throws {
        let model = await phone(
            .stream(accepted + answer + rest.prefix(2) + Self.done("answered", #","photos_stored":false"#)),
            .stream(accepted, then: .hang), .failure(RelayError.badResponse),
            .stream(accepted + answer + rest.prefix(2) + Self.done("answered", #","photos_stored":false"#)),
            .stream(accepted, then: .hang))
        model.settings.speakAnswers = true
        let id = try send("A", with: model)
        try await until { model.asks.first?.phase == .done }
        model.asks[0].words = "Only question 2."  // as after a Try again: they go out again with the photos
        let answered = try item(id, of: model)
        #expect(answered.photosMissing && answered.jpegs == [Data("A".utf8)] && !answered.answers.isEmpty)
        let now = try send("B", with: model)
        try await until { asksSent.count == 2 }
        let next = try send("C", with: model)

        for _ in 0..<2 {  // the network fails, then the store once more: the card is as it was
            await model.resendPhotos(id).value
            #expect(try item(id, of: model) == answered && model.asking == now && model.queue == [next])
        }
        let sending = model.resendPhotos(id)
        #expect(try item(id, of: model).isResending)
        model.resendPhotos(id)  // a second tap sends nothing
        try await until { asksSent.count >= 5 }
        try await Task.sleep(for: .milliseconds(20))
        try #require(asksSent.count == 5)
        bench.transport.resume(1, answer + rest.prefix(2) + Self.done("answered", #","photos_stored":true"#))
        await sending.value
        var stored = answered
        stored.jpegs = []
        #expect(try item(id, of: model) == stored && !stored.photosMissing)
        #expect(model.asking == now && model.queue == [next] && bench.spoken.value == ["B"])
        #expect(keysSent.filter { $0 == id.uuidString.lowercased() }.count == 4)
        #expect(asksSent.last?.bodyText.contains("\r\n\r\nA\r\n") == true)
        #expect(asksSent.last?.noteField == answered.sentNote && answered.sentNote?.contains("question 2.") == true)
        await model.resendPhotos(id).value
        #expect(asksSent.count == 5)  // nothing is missing any more
    }

    /// Quit: the prompt goes, the answer stays. An ask that is not answered keeps its photos for Try again.
    @Test func quitDropsThePhotosAndKeepsTheAnswer() async throws {
        let model = await phone(
            .stream(accepted + answer + rest.prefix(2) + Self.done("late", #","photos_stored":false"#)),
            .stream(Self.done("failed", #","photos_stored":false"#)))
        let late = try send("A", with: model)
        try await until { model.asks.first?.phase == .done }
        model.dropPhotos(late)
        #expect(try !item(late, of: model).photosMissing && !model.asks[0].answers.isEmpty && model.asks[0].jpegs == [])

        let failed = try send("B", with: model)
        try await until { model.asks.first?.phase == .failed("cut") }
        model.dropPhotos(failed)
        await model.resendPhotos(failed).value
        #expect(try item(failed, of: model).jpegs == [Data("B".utf8)] && asksSent.count == 2)
    }
}
