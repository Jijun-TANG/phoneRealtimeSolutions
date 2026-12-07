//  RelayModeTests.swift — the embedded relay's pure parts: HTTP parsing, the answers scanner,
//  deadline profiles and the shape of the Claude request.

import Foundation
import Testing
@testable import AskRelay

struct RelayModeTests {
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x0D, 0x0A, 0x00, 0x2D, 0x2D, 0x42, 0x0D, 0x0A])  // CRLF and "--B" inside, on purpose

    @Test func httpParserWaitsForTheWholeBody() throws {
        let head = "POST /v1/sessions/ABC/asks?x=1&note=a%20b HTTP/1.1\r\nHost: ipad\r\nIdempotency-Key: k1\r\nContent-Length: 5\r\n\r\n"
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

    @Test func multipartRoundTripsWithTheClientBuilder() {
        // What RelayClient sends is what HTTPParser must read back, byte for byte.
        let body = multipartBody(boundary: "B", images: [jpeg, jpeg], fields: ["deadline_s": "30"])
        let form = HTTPParser.multipart(body: body, contentType: "multipart/form-data; boundary=B")
        #expect(form.fields == ["deadline_s": "30"])
        #expect(form.files.map(\.name) == ["images", "images"])
        #expect(form.files.map(\.data) == [jpeg, jpeg])
        #expect(HTTPParser.multipart(body: body, contentType: "application/json").files.isEmpty)
    }

    @Test func scannerReturnsAnswersAsSoonAsTheArrayCloses() {
        let reply = #"{"answers":[{"answer":"B","confidence":0.9},{"answer":"x ] \" y","confidence":2}],"reviews":[{"kind":"mcq"}"#
        let close = reply.range(of: "],")!.lowerBound
        var prefix = ""
        for character in reply[..<close] {
            prefix.append(character)
            #expect(AnswerScanner.answers(in: prefix) == nil)
        }
        let answers = AnswerScanner.answers(in: String(reply[...close]))
        #expect(answers == [QuickAnswer(index: 1, answer: "B", confidence: 0.9),
                            QuickAnswer(index: 2, answer: "x ] \" y", confidence: 1)])  // confidence is clamped
        #expect(AnswerScanner.answers(in: "```json\n{ \"issues\": [], \"answers\" : [ ] ,") == [])
    }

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
        #expect(questions[1].kind == "blank" && questions[1].lang == "other" && questions[1].answer == "Au")  // no review: defaults
    }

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

    @Test func claudeRequestFollowsTheApiRules() throws {
        let client = LLMClient(settings: LLMSettings(), apiKey: "test")
        let haiku = client.anthropicBody(images: [jpeg], profile: DeadlineProfile(model: "claude-haiku-5-5", effort: "off"))
        #expect((haiku["thinking"] as? [String: String]) == ["type": "disabled"])
        #expect(haiku["fallbacks"] == nil)  // Haiku 5.5 has no server-side fallback
        let opus = client.anthropicBody(images: [jpeg, jpeg], profile: DeadlineProfile(model: "claude-opus-5-5", effort: "medium"))
        #expect(opus["thinking"] == nil && opus["fallbacks"] as? String == "default")
        #expect(opus["temperature"] == nil && opus["top_p"] == nil && opus["top_k"] == nil)
        let config = try #require(opus["output_config"] as? [String: Any])
        #expect(config["effort"] as? String == "medium")
        let format = try #require(config["format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema" && format["schema"] is [String: Any])  // the shared schema is bundled
        let messages = try #require(opus["messages"] as? [[String: Any]])
        #expect(messages.count == 1 && messages[0]["role"] as? String == "user")  // no assistant prefill
        #expect((messages[0]["content"] as? [[String: Any]])?.map { $0["type"] as? String } == ["image", "image", "text"])
        #expect((opus["system"] as? String)?.contains("\"answers\"") == true)  // the shared prompt is bundled
        _ = try JSONSerialization.data(withJSONObject: opus)
    }
}
