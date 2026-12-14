//  AppModelHistoryTests.swift — the History tab: the sessions that hold questions, one session,
//  search, the photo, and the words for loading, nothing yet and failed.

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The History tab over a scripted relay: its lists, and its words where there is no list.
@MainActor
struct AppModelHistoryTests {
    let bench = Bench()

    /// One row of `GET /v1/sessions`. Without an ask its median is null.
    ///
    /// - Parameters:
    ///   - id: `String`, a UUID.
    ///   - started: `String`, a date as a relay writes it.
    ///   - asks: `Int`, also the number of questions and of answers in time.
    /// - Returns: `String`, the row's JSON.
    private func summary(_ id: String, started: String, asks: Int) -> String {
        #"{"id":"\#(id)","device_label":"iPhone","subject":null,"started_at":"\#(started)","ended_at":null,"asks":\#(asks),"#
            + #""questions":\#(asks),"inside_deadline":\#(asks),"p50_ttfa_ms":\#(asks == 0 ? "null" : "61.0"),"p50_overhead_ms":null,"cost_usd":null}"#
    }

    /// The phone sorts and filters itself: an older relay still lists sessions nobody asked anything in.
    @Test func historyListsTheSessionsThatHoldQuestionsNewestFirst() async {
        let (model, _) = bench.signedIn()
        let old = "11111111-1111-4111-8111-111111111111"
        let new = "22222222-2222-4222-8222-222222222222"
        let empty = "33333333-3333-4333-8333-333333333333"
        bench.transport.on(
            "GET", "/v1/sessions",
            .json(
                "["
                    + [
                        summary(old, started: "2026-12-07T09:00:00Z", asks: 2),
                        summary(empty, started: "2026-12-09T09:00:00Z", asks: 0),  // opened and never used: not history
                        summary(new, started: "2026-12-08T09:00:00+00:00", asks: 1),
                    ].joined(separator: ",") + "]"))

        #expect(model.history.message == nil && !model.history.isLoaded)
        let task = model.reloadHistory()
        #expect(model.history.isLoading && model.history.message == nil)
        await task.value
        #expect(model.history.sessions.map { $0.id.uuidString.lowercased() } == [new, old])
        #expect(
            !model.history.isLoading && model.history.isLoaded && model.history.message == nil
                && model.history.failure == nil)
        #expect(bench.bearer(bench.sent("GET", "/v1/sessions").first) == "Bearer tok-1")
    }

    /// A session without an ask is no history: the list is empty and the sentence says what will fill it.
    @Test func anEmptyHistorySaysSo() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("GET", "/v1/sessions", .json(Samples.sessionsListEmptySession))
        await model.reloadHistory().value
        #expect(model.history.sessions.isEmpty)
        #expect(model.history.message == "No questions yet. Your sessions appear here after your first photo.")
    }

    /// A missing Python relay and a missing network have different sentences, and the next good load clears both.
    @Test func aFailedHistorySaysWhyAndLoadsAgain() async {
        let (model, _) = bench.signedIn()
        bench.transport.on(
            "GET", "/v1/sessions", .status(502, detail: "the Python relay does not answer at http://127.0.0.1:8001"),
            .failure(URLError(.timedOut)), .json(Samples.sessionsList))
        await model.reloadHistory().value
        #expect(model.history.failure == .historyNeedsPython && model.notice == nil)
        #expect(
            model.history.message
                == "History and search need the Mac's second program (the Python relay), which is not running. Answers still work."
        )
        await model.reloadHistory().value
        #expect(model.history.failure == .offline)
        await model.reloadHistory().value
        #expect(model.history.failure == nil && model.history.sessions.count == 1 && model.history.message == nil)
    }

    /// The iPad relay: before the first photo a sentence, then the session in progress, and never a sign-out.
    ///
    /// - Parameter status: `Int`, how such a relay answers `GET /v1/sessions`.
    @Test(arguments: [404, 405])
    func aRelayWithoutHistoryShowsTheCurrentSessionOnly(status: Int) async {
        let (model, _) = bench.signedIn(kind: "ipad")
        bench.transport.on("GET", "/v1/sessions", .status(status, detail: "this relay has no such route"))
        bench.transport.on("GET", "/v1/sessions/\(Bench.sessionID)", .json(Samples.sessionDetailRelayMode))

        await model.reloadHistory().value  // no session yet
        #expect(model.history.currentSessionOnly && model.history.current == nil && model.history.failure == nil)
        #expect(model.history.message?.hasPrefix("This relay keeps no history.") == true && model.route == .tabs)

        await model.prepare()
        model.pause()
        await model.reloadHistory().value
        #expect(model.history.current?.asks.first?.questions?.first?.answer == "Au" && model.history.message == nil)
    }

    /// A failure belongs to its session, and the next try clears it.
    @Test func aSessionOpensWithItsAsksAndTheirReviews() async throws {
        let (model, _) = bench.signedIn()
        let id = try #require(UUID(uuidString: Bench.sessionID))
        bench.transport.on(
            "GET", "/v1/sessions/\(Bench.sessionID)", .failure(URLError(.timedOut)), .json(Samples.sessionDetailPython))
        await model.loadSession(id).value
        #expect(model.history.details[id] == nil && model.history.detailFailures[id] == .offline)
        await model.loadSession(id).value
        #expect(model.history.detailFailures[id] == nil)
        #expect(
            model.history.details[id]?.asks.first?.questions?.first?.questionText
                == "Quelle est la capitale de l'Australie ?")
    }

    /// A hit has no choices, so the answer is written out: "B. Canberra".
    @Test func searchFindsPastQuestionsAndAHitOpensAsAReview() async throws {
        let (model, _) = bench.signedIn()
        bench.transport.on("GET", "/v1/search", .json(Samples.search), .json("[]"))
        let task = model.search("  capitale de l'Australie ")
        #expect(
            model.history.isSearching && model.history.query == "capitale de l'Australie"
                && model.history.searchMessage == nil)
        await task.value
        #expect(!model.history.isSearching && model.history.hits.count == 1 && model.history.searchMessage == nil)

        let review = try #require(model.history.hits.first?.review)
        #expect(
            review.id == model.history.hits.first?.id
                && review.questionText == "Quelle est la capitale de l'Australie ?")
        #expect(
            review.answerText == "B. Canberra" && review.kind == "blank" && review.choices.isEmpty
                && review.confidence == 1)
        #expect(review.explanation.hasPrefix("Canberra est la capitale"))

        await model.search("rien de tel").value
        #expect(model.history.hits.isEmpty)
        #expect(
            model.history.searchMessage
                == "No match. A new question can be searched about a minute after it was answered.")

        await model.search("   ").value  // the field was cleared: no request, no message
        #expect(
            bench.sent("GET", "/v1/search").count == 2 && model.history.searchMessage == nil
                && model.history.query.isEmpty)
    }

    /// Typing goes on while a search runs: a slow reply must not replace the newer one.
    @Test func aNewSearchCancelsThePreviousOne() async {
        let (model, _) = bench.signedIn()
        var slow = FakeTransport.Reply.json(Samples.search)
        slow.delay = .seconds(30)
        bench.transport.on("GET", "/v1/search", slow, .json("[]"))
        let first = model.search("capitale")
        for _ in 0..<2000 where bench.sent("GET", "/v1/search").isEmpty { try? await Task.sleep(for: .milliseconds(1)) }
        let second = model.search("fleuve")
        await second.value
        await first.value  // returns at once: it was cancelled, and thirty seconds have not passed
        #expect(first.isCancelled && model.history.query == "fleuve" && model.history.hits.isEmpty)
        #expect(
            model.history.hasSearched && !model.history.isSearching && model.history.searchFailure == nil
                && model.notice == nil)
    }

    /// The iPad relay has no such route, and on the Mac search lives in the Python relay.
    @Test func aSearchThatFailsSaysWhy() async {
        let (model, _) = bench.signedIn(kind: "ipad")
        bench.transport.on(
            "GET", "/v1/search", .status(404, detail: "this relay has no such route"),
            .status(502, detail: "the Python relay does not answer"))
        await model.search("capitale").value
        #expect(
            model.history.searchMessage == "this relay has no such route (404)" && model.history.hits.isEmpty
                && model.route == .tabs)
        await model.search("capitale").value
        #expect(model.history.searchFailure == .historyNeedsPython)
    }

    /// The route needs the token, so the screen cannot load it by address. A photo that is gone is nil, not a notice.
    @Test func thePhotoOfAQuestionIsFetchedWithTheToken() async throws {
        let (model, _) = bench.signedIn()
        let question = try #require(UUID(uuidString: "24bd5061-01a8-4121-a293-952cef10388b"))
        let path = "/v1/questions/24bd5061-01a8-4121-a293-952cef10388b/image"
        bench.transport.on("GET", path, .data(Data([0xFF, 0xD8, 0xFF])), .status(404, detail: "no photo"))
        #expect(await model.photo(for: question) == Data([0xFF, 0xD8, 0xFF]))
        #expect(bench.bearer(bench.sent("GET", path).first) == "Bearer tok-1")
        #expect(await model.photo(for: question) == nil && model.notice == nil)
    }

    /// Choosing a relay empties the tab: one relay's questions never show under another.
    @Test func historyIsForgottenWithTheRelay() async {
        let (model, relay) = bench.signedIn()
        bench.transport.on("GET", "/v1/sessions", .json(Samples.sessionsList))
        bench.transport.on("GET", "/v1/search", .json(Samples.search))
        await model.reloadHistory().value
        await model.search("capitale").value
        model.select(relay)
        model.pause()
        #expect(model.history == HistoryState())
    }
}
