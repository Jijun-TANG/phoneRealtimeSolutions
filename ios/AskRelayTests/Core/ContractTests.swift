//  ContractTests.swift — the wire contract of docs/BUILD_PLAN.md §6, checked on the phone side.

import Foundation
import Testing

@testable import AskRelay

/// The shapes as the plan writes them, not as a relay happened to send them (those are in AccountWireTests).
struct ContractTests {
    /// URLSession's line sequence drops the empty lines between events, so the reader cannot wait for one.
    ///
    /// The lines are written by hand, and neither a transport nor a relay takes part. Each line goes through
    /// `SSEParser.feed`, and what comes back goes through `AskEvent.decode`: the same two steps that `RelayClient.ask`
    /// makes with every line of a real reply. A comment line stands between two events on purpose, because a server may
    /// send one at any time and it must give nothing. At the end the four events are there in their order, and the
    /// numbers of `done` were found under their snake_case names.
    @Test func sseReaderWorksWithoutBlankLines() {
        var parser = SSEParser()
        let lines = [
            "event: accepted",
            #"data: {"ask_id": "6F1C2A8E-0000-4000-8000-000000000001", "deadline_s": 10.0, "model": "fake"}"#,
            "event: answer",
            #"data: {"answers": [{"index": 1, "answer": "B", "confidence": 0.93}], "ttfa_ms": 2840, "late": false}"#,
            "event: timeout", #"data: {"deadline_s": 10}"#,
            ": a comment line", "event: done",
            #"data: {"ask_id": "6F1C2A8E-0000-4000-8000-000000000001", "status": "answered", "deadline_s": 10.0, "ttfa_ms": 2840, "total_ms": 5120, "overhead_ms": 6, "model": "fake", "issues": []}"#,
        ]
        let events = lines.compactMap { parser.feed($0) }.compactMap { AskEvent.decode(name: $0.name, data: $0.data) }
        #expect(events.count == 4)
        guard case .accepted(let accepted) = events[0], case .answer(let answer) = events[1],
            case .timeout = events[2], case .done(let done) = events[3]
        else {
            Issue.record("unexpected event order")
            return
        }
        #expect(accepted.model == "fake")
        #expect(answer.answers == [QuickAnswer(index: 1, answer: "B", confidence: 0.93)])
        #expect(answer.ttfaMs == 2840 && !answer.late)
        #expect(done.status == "answered" && done.overheadMs == 6 && done.questions == nil)
    }

    /// `photos_stored` is a word of its own: a relay that leaves it out (Relay mode) says nothing about the photos.
    ///
    /// It runs once for each end a `done` can have: true, false, or no word about the photos. First `AskEvent.decode`
    /// reads the event, then `Wire.encoder` writes it again, as `RelayCore` does in Relay mode. The difference matters
    /// in `AskItem.apply`: only a clear false makes the card keep its photos and offer to send them again, and no word
    /// about it counts as stored.
    ///
    /// - Parameter field: `(json: String, stored: Bool?)`, the end of the JSON, and what the phone must read in it.
    @Test(arguments: [(#", "photos_stored": true"#, true), (#", "photos_stored": false"#, false), ("", nil)])
    func doneSaysWhetherThePhotosAreStored(field: (json: String, stored: Bool?)) throws {
        let json = #"{"status": "answered", "issues": []"# + field.json + "}"
        guard case .done(let done)? = AskEvent.decode(name: "done", data: json) else {
            Issue.record("done did not decode")
            return
        }
        #expect(done.photosStored == field.stored)
        let encoded = String(decoding: try Wire.encoder.encode(done), as: UTF8.self)
        #expect(encoded.contains("photos_stored") == (field.stored != nil))
    }

    /// One review read and written again, because the iPad relay sends these same types.
    ///
    /// The first half is the phone's: `RelayClient.ask` decodes a `review` in this way, and `AskItem.apply` puts its
    /// questions on the card. The second half is the iPad's: `RelayCore.run` encodes the same types with `Wire.encoder`
    /// before it sends the event. The last check proves that the names on the wire are those of the plan,
    /// `question_text` and not `questionText`.
    @Test func reviewDecodesTheQuestionShapeOfThePlan() throws {
        let json = #"""
            {"questions": [{"id": "0B9D0000-0000-4000-8000-000000000002", "index": 1, "kind": "mcq", "lang": "fr",
              "question_text": "Quelle est la capitale de l'Australie ?",
              "choices": [{"label": "A", "text": "Sydney", "key_error": "plus grande ville, pas la capitale"},
                          {"label": "B", "text": "Canberra", "key_error": ""}],
              "answer": "B", "answer_text": "Canberra", "accepted": [], "explanation": "Capitale fédérale.", "confidence": 0.93}],
             "issues": ["léger flou"]}
            """#
        guard case .review(let review)? = AskEvent.decode(name: "review", data: json) else {
            Issue.record("review did not decode")
            return
        }
        let question = try #require(review.questions.first)
        #expect(
            question.questionText.hasPrefix("Quelle") && question.answer == "B" && question.answerText == "Canberra")
        #expect(question.choices[0].keyError == "plus grande ville, pas la capitale")
        #expect(review.issues == ["léger flou"])
        // Encoding must give the snake_case contract back.
        let encoded = String(decoding: try Wire.encoder.encode(review), as: UTF8.self)
        #expect(
            encoded.contains("\"question_text\"") && encoded.contains("\"key_error\"")
                && encoded.contains("\"answer_text\""))
    }

    /// The body of an ask, down to its line ends: the pages are numbered and their bytes untouched.
    ///
    /// `RelayClient.ask` calls `multipartBody` once and sends the same bytes on each of its attempts. Here it is called
    /// alone, with a short boundary and the same small JPEG as both pages, and nothing is sent. On the other side the
    /// form is taken apart by FastAPI in the Python relay, by `parse_multipart` in the Rust relay and by
    /// `HTTPParser.multipart` in Relay mode. The way back through the last of them is checked in `RelayModeTests`.
    @Test func multipartBodyHasFieldsThenImages() {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02])
        let body = multipartBody(boundary: "B", images: [jpeg, jpeg], fields: ["deadline_s": "10"])
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.hasPrefix("--B\r\nContent-Disposition: form-data; name=\"deadline_s\"\r\n\r\n10\r\n"))
        #expect(text.components(separatedBy: "name=\"images\"; filename=").count == 3)
        #expect(text.contains("filename=\"page2.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n"))
        #expect(text.hasSuffix("\r\n--B--\r\n"))
        #expect(body.range(of: jpeg) != nil)
    }

    /// What opens answer mode: the time limits, and the model behind each.
    ///
    /// The reply of `POST /v1/sessions` is written by hand, as the plan gives it, and goes through the decoder that
    /// `RelayClient.createSession` uses. In the app `ensureSession` then copies its limits into `AppModel.deadlines`
    /// and its models into `AppModel.profiles`, where the settings screens read them. The last check asks for the model
    /// of the 10 second limit by its name as a text, the way `LLMSettingsView` does.
    @Test func sessionInfoDecodes() throws {
        let json =
            #"{"session_id": "8162BC77-A7C2-480D-B7C1-D59BD1ECE6EA", "provider": "anthropic", "deadlines": [5, 10, 30, 60], "default_deadline_s": 10.0, "profiles": {"5": "claude-haiku-5-5@off", "10": "claude-opus-5-5@low"}}"#
        let info = try Wire.decoder.decode(SessionInfo.self, from: Data(json.utf8))
        #expect(info.deadlines == [5, 10, 30, 60] && info.profiles["10"] == "claude-opus-5-5@low")
    }
}
