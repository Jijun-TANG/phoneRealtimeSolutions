//  RelayModeTests.swift — the embedded relay's pure parts: HTTP parsing, the time limit, reading the model's reply,
//  deadline profiles and the shape of the Claude request. RelayServerTests has the routes.
//  Xcode only: the Swift package holds Core/ alone, and the prompt and the schema come from the app's bundle.

import Foundation
import Testing

@testable import AskRelay

/// Relay mode without a network: what comes in from a phone, what goes out to a model.
struct RelayModeTests {
    /// A stand-in for a photo. CRLF and "--B" inside, on purpose: "B" is the boundary of the multipart test.
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x0D, 0x0A, 0x00, 0x2D, 0x2D, 0x42, 0x0D, 0x0A])

    /// A request comes out only when all of it is there: nil for a cut head or body, which means "read more".
    ///
    /// What can never become a request is refused: a first line without a method and a path, and a body announced as
    /// larger than `HTTPParser.maxBody`, before any of it has come.
    @Test func httpParserWaitsForTheWholeBody() throws {
        let head =
            "POST /v1/sessions/ABC/asks?x=1&note=a%20b HTTP/1.1\r\nHost: ipad\r\nIdempotency-Key: k1\r\nContent-Length: 5\r\n\r\n"
        #expect(try HTTPParser.parse(Data(head.utf8)) == nil)
        #expect(try HTTPParser.parse(Data((head + "hel").utf8)) == nil)
        #expect(try HTTPParser.parse(Data("POST / HTTP/1.1\r\nContent-Le".utf8)) == nil)
        let request = try #require(try HTTPParser.parse(Data((head + "hello").utf8)))
        #expect(request.method == "POST" && request.path == "/v1/sessions/ABC/asks")
        #expect(request.query == ["x": "1", "note": "a b"])
        #expect(request.headers["idempotency-key"] == "k1" && request.body == Data("hello".utf8))
        #expect(throws: HTTPParseError.self) { try HTTPParser.parse(Data("nonsense\r\n\r\n".utf8)) }
        let huge = "POST / HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n"
        #expect(throws: HTTPParseError.self) { try HTTPParser.parse(Data(huge.utf8)) }
    }

    /// A query comes before the token check, from anyone on the network: none of these may stop the app.
    ///
    /// - Parameters:
    ///   - query: `String`, what stands behind the `?`.
    ///   - expected: `[String: String]`, what is read in it.
    /// - Throws: what the parser throws, which fails the test.
    @Test(arguments: [
        ("=", ["": ""]), ("&=&", ["": ""]), ("==b", ["": "=b"]), ("a", ["a": ""]), ("a=", ["a": ""]), ("", [:]),
        ("a=%zz", ["a": "%zz"]),
    ])
    func httpParserReadsAnyQuery(query: String, expected: [String: String]) throws {
        let request = try #require(try HTTPParser.parse(Data("GET /healthz?\(query) HTTP/1.1\r\n\r\n".utf8)))
        #expect(request.path == "/healthz" && request.query == expected)
    }

    /// Only the numbers offered, however they are written; ten seconds when the phone names none.
    @Test func timeLimitReadsTheFieldWithoutConvertingIt() {
        let now = ContinuousClock.now
        for (field, seconds) in [("5", 5), ("10", 10), ("10.0", 10), ("3e1", 30), ("60", 60), (nil, 10)] {
            #expect(TimeLimit(field: field, start: now)?.seconds == seconds)
        }
        for field in [
            "nan", "-nan", "nan(1)", "inf", "-inf", "1e400", "-1e400", "1e19", "-5", "0", "10.7", "ten", "", " ",
        ] {
            #expect(TimeLimit(field: field, start: now) == nil, "deadline_s=\(field)")
        }
    }

    /// Both ends count from the request, not from the task that waits for them: what went by before is not given back.
    @Test func timeLimitCountsFromTheRequest() throws {
        let start = ContinuousClock.now - .seconds(7)
        let limit = try #require(TimeLimit(field: "10", start: start))
        #expect(limit.deadline == start + .seconds(10) && limit.end == start + .seconds(40))
        #expect((7000..<60_000).contains(limit.elapsedMs))
        #expect(!limit.isLate(10_000) && limit.isLate(10_001))
    }

    /// What `multipartBody` builds for RelayClient is what HTTPParser must read back, byte for byte.
    @Test func multipartRoundTripsWithTheClientBuilder() {
        let body = multipartBody(boundary: "B", images: [jpeg, jpeg], fields: ["deadline_s": "30"])
        let form = HTTPParser.multipart(body: body, contentType: "multipart/form-data; boundary=B")
        #expect(form.fields == ["deadline_s": "30"])
        #expect(form.files.map(\.name) == ["images", "images"])
        #expect(form.files.map(\.data) == [jpeg, jpeg])
        #expect(HTTPParser.multipart(body: body, contentType: "application/json").files.isEmpty)
    }

    /// The answers are read on the very character that closes their array: this is when a phone can show them.
    ///
    /// A bracket or a quote inside an answer closes nothing. A code fence or another array before it is skipped.
    @Test func scannerReturnsAnswersAsSoonAsTheArrayCloses() {
        let reply =
            #"{"answers":[{"answer":"B","confidence":0.9},{"answer":"x ] \" y","confidence":2}],"reviews":[{"kind":"mcq"}"#
        let close = reply.range(of: "],")!.lowerBound
        var prefix = ""
        for character in reply[..<close] {
            prefix.append(character)
            #expect(AnswerScanner.answers(in: prefix) == nil)
        }
        let answers = AnswerScanner.answers(in: String(reply[...close]))
        #expect(
            answers == [
                QuickAnswer(index: 1, answer: "B", confidence: 0.9),
                QuickAnswer(index: 2, answer: "x ] \" y", confidence: 1),
            ])  // confidence is clamped
        #expect(AnswerScanner.answers(in: "```json\n{ \"issues\": [], \"answers\" : [ ] ,") == [])
    }

    /// An answer keeps its place when its review is missing, and words or a code fence around the JSON do no harm.
    @Test func replyBuilderPairsAnswersWithReviews() throws {
        let text = #"""
            Sure! ```json
            {"answers": [{"answer": "B", "confidence": 0.8}, {"answer": "Au", "confidence": 0.7}],
             "reviews": [{"kind": "mcq", "lang": "fr", "question_text": "Capitale ?", "answer_text": "Canberra", "accepted": [],
                          "choices": [{"label": "A", "text": "Sydney", "key_error": "ville"}], "explanation": "Parce que."}],
             "issues": ["flou"]}
            ```
            """#
        let reply = try #require(ReplyBuilder.parse(text))
        let (questions, issues) = ReplyBuilder.questions(from: reply)
        #expect(issues == ["flou"] && questions.count == 2)
        #expect(questions[0].kind == "mcq" && questions[0].choices[0].keyError == "ville" && questions[0].answer == "B")
        // No review: defaults.
        #expect(questions[1].kind == "blank" && questions[1].lang == "other" && questions[1].answer == "Au")
    }

    /// The defaults of relay-py/app/config.py, which the app holds a second time: a change there must be made in
    /// `DeadlineProfile` too.
    ///
    /// A provider that is not Claude has one model for every deadline, and is sent no effort.
    @Test func deadlineProfilesMatchTheMacRelay() {
        let claude = LLMSettings()
        #expect(DeadlineProfile.resolve(deadline: 5, settings: claude).text == "claude-haiku-5-5@off")
        #expect(DeadlineProfile.resolve(deadline: 10, settings: claude).text == "claude-opus-5-5@low")
        #expect(DeadlineProfile.resolve(deadline: 30, settings: claude).text == "claude-opus-5-5@medium")
        #expect(DeadlineProfile.resolve(deadline: 60, settings: claude).text == "claude-opus-5-5@high")
        var other = LLMSettings()
        other.provider = "openai"
        other.model = "some-model"
        #expect(DeadlineProfile.resolve(deadline: 30, settings: other) == DeadlineProfile(model: "some-model"))
    }

    /// What makes Claude answer 400 stays out of the body: sampling parameters, a prefill, thinking switched off on
    /// Opus 5.5.
    ///
    /// The shared prompt and schema are in it, so the app's bundle holds them.
    @Test func claudeRequestFollowsTheApiRules() throws {
        let client = LLMClient(settings: LLMSettings(), apiKey: "test")
        let haiku = client.anthropicBody(
            images: [jpeg], profile: DeadlineProfile(model: "claude-haiku-5-5", effort: "off"), note: nil)
        #expect((haiku["thinking"] as? [String: String]) == ["type": "disabled"])
        #expect(haiku["fallbacks"] == nil)  // Haiku 5.5 has no server-side fallback
        let opus = client.anthropicBody(
            images: [jpeg, jpeg], profile: DeadlineProfile(model: "claude-opus-5-5", effort: "medium"), note: nil)
        #expect(opus["thinking"] == nil && opus["fallbacks"] as? String == "default")
        #expect(opus["temperature"] == nil && opus["top_p"] == nil && opus["top_k"] == nil)
        let config = try #require(opus["output_config"] as? [String: Any])
        #expect(config["effort"] as? String == "medium")
        let format = try #require(config["format"] as? [String: Any])
        // The shared schema is bundled.
        #expect(format["type"] as? String == "json_schema" && format["schema"] is [String: Any])
        let messages = try #require(opus["messages"] as? [[String: Any]])
        #expect(messages.count == 1 && messages[0]["role"] as? String == "user")  // no assistant prefill
        #expect(
            (messages[0]["content"] as? [[String: Any]])?.map { $0["type"] as? String } == ["image", "image", "text"])
        #expect((opus["system"] as? String)?.contains("\"answers\"") == true)  // the shared prompt is bundled
        _ = try JSONSerialization.data(withJSONObject: opus)
    }

    /// The note takes the place of the model's user text, for Claude and for the others, as on the Mac relays: word for
    /// word, and an empty one is none.
    ///
    /// - Parameters:
    ///   - note: `String?`, as the phone sent it.
    ///   - text: `String`, what the model reads beside the photo.
    @Test(arguments: [
        (nil, "Answer the question(s) in the photo."), ("", "Answer the question(s) in the photo."),
        (
            "Answer the question(s) in the photo. Réponds\nen un mot. ",
            "Answer the question(s) in the photo. Réponds\nen un mot. "
        ),
    ])
    func theNoteIsTheUserTextOfBothRequests(note: String?, text: String) throws {
        let client = LLMClient(settings: LLMSettings(), apiKey: "test")
        let claude = client.anthropicBody(
            images: [jpeg], profile: DeadlineProfile(model: "claude-opus-5-5", effort: "low"), note: note)
        #expect(try Self.userTexts(claude) == [text])
        let request = try client.openAIRequest(images: [jpeg], profile: DeadlineProfile(model: "any"), note: note)
        let other = try JSONSerialization.jsonObject(with: try #require(request.httpBody))
        #expect(try Self.userTexts(try #require(other as? [String: Any])) == [text])
    }

    /// The texts of the user's turn, which both kinds of request keep in the same form.
    ///
    /// - Parameter body: `[String: Any]`, a request body.
    /// - Returns: `[String]`.
    /// - Throws: when the body has no such turn, which fails the test.
    static func userTexts(_ body: [String: Any]) throws -> [String] {
        let turn = try #require((body["messages"] as? [[String: Any]])?.last { $0["role"] as? String == "user" })
        return try #require(turn["content"] as? [[String: Any]]).compactMap { $0["text"] as? String }
    }
}
