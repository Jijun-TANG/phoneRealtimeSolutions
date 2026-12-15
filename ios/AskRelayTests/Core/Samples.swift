//  Samples.swift — JSON for the decoding tests: what the relays really sent, byte for byte.
//  The ask path and history were captured on 2026-12-08 and 2026-12-10 from the two Mac relays
//  (fake model); the account routes on 2026-12-09 / 10 from the Python relay (its test database
//  and test secret: the tokens below open nothing). Two samples are still written by hand, and
//  say so: no Mac relay can be made to send them.

import Foundation
import Testing

/// Replies and refusals by route: captured, but for the two that say otherwise.
enum Samples {
    // MARK: The ask path and history, from the running relays

    /// `POST /v1/sessions` (the two relays send the same bytes).
    static let sessionCreate =
        #"{"session_id":"829bde89-2c30-42ef-a97b-5e75035481cd","provider":"fake","deadlines":[5,10,30,60],"default_deadline_s":10.0,"profiles":{"5":"fake","10":"fake","30":"fake","60":"fake"}}"#

    /// `POST /v1/sessions/{id}/asks` from the Rust relay: the whole event stream of one ask.
    static let askStream = #"""
        event: accepted
        data: {"ask_id":"1ba8bf20-e94b-4025-bf12-74e215ba4ad4","deadline_s":10.0,"model":"fake"}

        event: answer
        data: {"answers":[{"index":1,"answer":"B","confidence":0.9}],"ttfa_ms":61,"late":false}

        event: review
        data: {"questions":[{"id":"24bd5061-01a8-4121-a293-952cef10388b","index":1,"kind":"mcq","lang":"fr","question_text":"Quelle est la capitale de l'Australie ?","choices":[{"label":"A","text":"Sydney","key_error":"plus grande ville, pas la capitale"},{"label":"B","text":"Canberra","key_error":""},{"label":"C","text":"Melbourne","key_error":"ancienne capitale provisoire"},{"label":"D","text":"Perth","key_error":"capitale d'un État, pas du pays"}],"answer":"B","answer_text":"Canberra","accepted":[],"explanation":"Canberra est la capitale fédérale de l'Australie depuis 1913.","confidence":0.9}],"issues":[]}

        event: done
        data: {"ask_id":"1ba8bf20-e94b-4025-bf12-74e215ba4ad4","status":"answered","deadline_s":10.0,"ttfa_ms":61,"total_ms":121,"overhead_ms":0,"model":"fake","issues":[]}
        """#

    /// The stream as the app receives it: `URLSession.AsyncBytes.lines` drops the empty lines.
    ///
    /// The tests give it to `FakeTransport` as the reply to an ask, as a whole or only its beginning. Two lines make
    /// one event, so the first four are `accepted` and `answer`.
    static var askStreamLines: [String] {
        askStream.split(separator: "\n").map(String.init)
    }

    /// The same route from the Python relay: its JSON has a space after every `:` and `,`.
    static let askStreamPython = #"""
        event: accepted
        data: {"ask_id": "15f6ac2e-ee46-4be7-b764-81363bad80b4", "deadline_s": 10.0, "model": "fake"}

        event: answer
        data: {"answers": [{"index": 1, "answer": "B", "confidence": 0.9}], "ttfa_ms": 214, "late": false}

        event: review
        data: {"questions": [{"id": "3330585d-d1ae-46ce-b3cb-525cea8ef5e8", "index": 1, "kind": "mcq", "lang": "fr", "question_text": "Quelle est la capitale de l'Australie ?", "choices": [{"label": "A", "text": "Sydney", "key_error": "plus grande ville, pas la capitale"}, {"label": "B", "text": "Canberra", "key_error": ""}, {"label": "C", "text": "Melbourne", "key_error": "ancienne capitale provisoire"}, {"label": "D", "text": "Perth", "key_error": "capitale d'un État, pas du pays"}], "answer": "B", "answer_text": "Canberra", "accepted": [], "explanation": "Canberra est la capitale fédérale de l'Australie depuis 1913.", "confidence": 0.9}], "issues": []}

        event: done
        data: {"ask_id": "15f6ac2e-ee46-4be7-b764-81363bad80b4", "status": "answered", "deadline_s": 10.0, "ttfa_ms": 214, "total_ms": 1015, "overhead_ms": 14, "model": "fake", "issues": []}
        """#

    /// The same key sent again to the Rust relay: the stored ask is replayed. `deadline_s` is now
    /// `10`, the choices come back with their keys in another order, and `done` carries `created_at`.
    static let askReplayRust = #"""
        event: accepted
        data: {"ask_id":"5fc44c43-edc0-41a4-9339-f188ec062129","deadline_s":10,"model":"fake"}

        event: answer
        data: {"answers":[{"index":1,"answer":"B","confidence":0.9}],"ttfa_ms":201,"late":false}

        event: review
        data: {"questions":[{"id":"f6b8ddc8-ccd9-4803-baed-e00b6a8d5299","index":1,"kind":"mcq","lang":"fr","question_text":"Quelle est la capitale de l'Australie ?","choices":[{"text":"Sydney","label":"A","key_error":"plus grande ville, pas la capitale"},{"text":"Canberra","label":"B","key_error":""},{"text":"Melbourne","label":"C","key_error":"ancienne capitale provisoire"},{"text":"Perth","label":"D","key_error":"capitale d'un État, pas du pays"}],"answer":"B","answer_text":"Canberra","accepted":[],"explanation":"Canberra est la capitale fédérale de l'Australie depuis 1913.","confidence":0.9}],"issues":[]}

        event: done
        data: {"ask_id":"5fc44c43-edc0-41a4-9339-f188ec062129","status":"answered","deadline_s":10,"ttfa_ms":201,"total_ms":1002,"overhead_ms":0,"model":"fake","issues":[],"created_at":"2026-12-10T12:55:09.129031+00:00"}
        """#

    /// `GET /v1/sessions`: medians as `61.0`, the cost as a string.
    static let sessionsList =
        #"[{"id":"829bde89-2c30-42ef-a97b-5e75035481cd","device_label":"iPhone","subject":"culture générale","started_at":"2026-12-08T23:10:40.108624Z","ended_at":null,"asks":1,"questions":1,"inside_deadline":1,"p50_ttfa_ms":61.0,"p50_overhead_ms":0.0,"cost_usd":"0.000000"}]"#

    /// `GET /v1/sessions/{id}` from the Python relay: dates end in `Z`, `deadline_s` is `10.0`.
    static let sessionDetailPython =
        #"{"session":{"id":"829bde89-2c30-42ef-a97b-5e75035481cd","device_label":"iPhone","subject":"culture générale","locale":"fr-FR","started_at":"2026-12-08T23:10:40.108624Z","ended_at":null},"asks":[{"ask_id":"1ba8bf20-e94b-4025-bf12-74e215ba4ad4","status":"answered","deadline_s":10.0,"ttfa_ms":61,"total_ms":121,"overhead_ms":0,"model":"fake","issues":[],"created_at":"2026-12-08T23:10:40.215203Z","questions":[{"id":"24bd5061-01a8-4121-a293-952cef10388b","index":1,"kind":"mcq","lang":"fr","question_text":"Quelle est la capitale de l'Australie ?","choices":[{"text":"Sydney","label":"A","key_error":"plus grande ville, pas la capitale"},{"text":"Canberra","label":"B","key_error":""},{"text":"Melbourne","label":"C","key_error":"ancienne capitale provisoire"},{"text":"Perth","label":"D","key_error":"capitale d'un État, pas du pays"}],"answer":"B","answer_text":"Canberra","accepted":[],"explanation":"Canberra est la capitale fédérale de l'Australie depuis 1913.","confidence":0.9}]}]}"#

    /// The same session from the Rust relay: dates end in `+00:00`, `deadline_s` is `10`.
    static let sessionDetailRust =
        #"{"session":{"id":"829bde89-2c30-42ef-a97b-5e75035481cd","device_label":"iPhone","subject":"culture générale","locale":"fr-FR","started_at":"2026-12-08T23:10:40.108624+00:00","ended_at":null},"asks":[{"ask_id":"1ba8bf20-e94b-4025-bf12-74e215ba4ad4","status":"answered","deadline_s":10,"ttfa_ms":61,"total_ms":121,"overhead_ms":0,"model":"fake","issues":[],"created_at":"2026-12-08T23:10:40.215203+00:00","questions":[{"id":"24bd5061-01a8-4121-a293-952cef10388b","index":1,"kind":"mcq","lang":"fr","question_text":"Quelle est la capitale de l'Australie ?","choices":[{"text":"Sydney","label":"A","key_error":"plus grande ville, pas la capitale"},{"text":"Canberra","label":"B","key_error":""},{"text":"Melbourne","label":"C","key_error":"ancienne capitale provisoire"},{"text":"Perth","label":"D","key_error":"capitale d'un État, pas du pays"}],"answer":"B","answer_text":"Canberra","accepted":[],"explanation":"Canberra est la capitale fédérale de l'Australie depuis 1913.","confidence":0.9}]}]}"#

    /// `GET /v1/search?q=…`.
    static let search =
        #"[{"id":"24bd5061-01a8-4121-a293-952cef10388b","kind":"mcq","lang":"fr","question_text":"Quelle est la capitale de l'Australie ?","answer":"B","answer_text":"Canberra","explanation":"Canberra est la capitale fédérale de l'Australie depuis 1913.","created_at":"2026-12-08T23:10:40.335362Z","similarity":0.9462259780453801}]"#

    // MARK: Written by hand

    /// `GET /v1/sessions/{id}` as Relay mode answers it (RelayCore.history): no dates, upper-case ids.
    static let sessionDetailRelayMode = #"""
        {"session":{"id":"8162BC77-A7C2-480D-B7C1-D59BD1ECE6EA"},"asks":[{"ask_id":"6F1C2A8E-0000-4000-8000-000000000001",
         "status":"late","deadline_s":5,"ttfa_ms":6100,"total_ms":9050,"overhead_ms":2,"model":"claude-haiku-5-5","issues":["léger flou"],
         "questions":[{"id":"0B9D0000-0000-4000-8000-000000000002","index":1,"kind":"blank","lang":"fr",
           "question_text":"Symbole chimique de l'or ?","choices":[],"answer":"Au","answer_text":"Au","accepted":["AU"],
           "explanation":"Du latin aurum.","confidence":0.97}]}]}
        """#

    /// A session whose asks all failed has null medians (the Mac relays list no session without an
    /// ask since 2026-12-09; the fake model cannot be made to fail every ask of a session).
    static let sessionsListEmptySession = #"""
        [{"id":"0e4f6f0c-2f0b-4b53-9d0c-0d2a8f3f6a11","device_label":"iPad","subject":null,
          "started_at":"2026-12-09T08:00:00Z","ended_at":"2026-12-09T08:30:00.5Z","asks":0,"questions":0,"inside_deadline":0,
          "p50_ttfa_ms":null,"p50_overhead_ms":null,"cost_usd":null}]
        """#

    // MARK: The account routes, from the Python relay

    /// `GET /v1/auth/config` with Apple and Google both set up on the relay.
    static let authConfig =
        #"{"providers":["email","passkey","apple","google"],"google_client_id":"1234567890-abcdef0123456789.apps.googleusercontent.com","signup":"invite"}"#

    /// The default: neither is set up.
    static let authConfigEmailOnly = #"{"providers":["email","passkey"],"google_client_id":null,"signup":"invite"}"#

    /// A relay that takes everyone, with an email and a password: `SIGN_UP=open`, the setting a relay starts with.
    static let authConfigOpen = #"{"providers":["email","passkey"],"google_client_id":null,"signup":"open"}"#

    /// The same with a Supabase project: its page signs people in with Google, Apple or a confirmed email.
    static let authConfigOnline =
        #"{"providers":["email","passkey","supabase"],"google_client_id":null,"signup":"open","supabase_url":"https://abcdefghijklmnopqrst.supabase.co/auth/v1","supabase_key":"sb_publishable_abcDEF-123_456","page_url":"http://my-mac.local:8000"}"#

    /// `POST /v1/auth/challenge`.
    static let authChallenge = #"{"nonce":"YvO3isSN1QSky91z6rIqgQAAAABrGee_mIO84SEmvSFkDGiSDk6k1A","expires_in":600}"#

    /// `POST /v1/auth/email/signup` → 201.
    static let emailSignup =
        #"{"token":"b0d78ef6cc37461799091610179a641f.a4b9598bdf9e1b13c553257b88fac1c5aa86505f0c56991504d01623b1db21df","account":{"id":"b0d78ef6-cc37-4617-9909-1610179a641f","name":"Ada Lovelace","email":"ada.cf77f4@example.org","methods":["password"],"passkeys":[],"created_at":"2026-12-09T23:33:59.470481Z"},"created":true}"#

    /// `POST /v1/auth/email/login`.
    static let emailLogin =
        #"{"token":"b0d78ef6cc37461799091610179a641f.a4b9598bdf9e1b13c553257b88fac1c5aa86505f0c56991504d01623b1db21df","account":{"id":"b0d78ef6-cc37-4617-9909-1610179a641f","name":"Ada Lovelace","email":"ada.cf77f4@example.org","methods":["password"],"passkeys":[],"created_at":"2026-12-09T23:33:59.470481Z"},"created":false}"#

    /// `POST /v1/auth/email/reset`: a new token (the version moved).
    static let emailReset =
        #"{"token":"b0d78ef6cc37461799091610179a641f.ab1d46498ca3980363e6b5a2a505a92cfd5338216b5e3f7d94b2a7cfb02e026d","account":{"id":"b0d78ef6-cc37-4617-9909-1610179a641f","name":"Countess Ada","email":"ada.cf77f4@example.org","methods":["password"],"passkeys":[],"created_at":"2026-12-09T23:33:59.470481Z"},"created":false}"#

    /// `POST /v1/auth/google`, first sign-in: 200 with `created: true`. No display name: `name` is `users.name`.
    static let googleNewAccount =
        #"{"token":"d75818877492447dba1309cc011be2ca.3057b49150c280fd0b36bf3cde1c6b81ca8696591f22492380f210a70964f0a0","account":{"id":"d7581887-7492-447d-ba13-09cc011be2ca","name":"acct-d7581887","email":"google.cf77f4@example.org","methods":["google"],"passkeys":[],"created_at":"2026-12-09T23:34:03.235209Z"},"created":true}"#

    /// The same identity signing in again.
    static let google =
        #"{"token":"d75818877492447dba1309cc011be2ca.3057b49150c280fd0b36bf3cde1c6b81ca8696591f22492380f210a70964f0a0","account":{"id":"d7581887-7492-447d-ba13-09cc011be2ca","name":"acct-d7581887","email":"google.cf77f4@example.org","methods":["google"],"passkeys":[],"created_at":"2026-12-09T23:34:03.235209Z"},"created":false}"#

    /// `POST /v1/auth/apple`, first sign-in: 200 with `created: true`.
    static let appleNewAccount =
        #"{"token":"db8a6f39950f42eabc8bc2e8f4053265.661d8bfceec8bd03ce708d9032b5a3cdbfeede211e70bb6837df128020cf4f17","account":{"id":"db8a6f39-950f-42ea-bc8b-c2e8f4053265","name":"Grace Hopper","email":"apple.cf77f4@example.org","methods":["apple"],"passkeys":[],"created_at":"2026-12-09T23:34:03.301472Z"},"created":true}"#

    /// The same identity signing in again.
    static let apple =
        #"{"token":"db8a6f39950f42eabc8bc2e8f4053265.661d8bfceec8bd03ce708d9032b5a3cdbfeede211e70bb6837df128020cf4f17","account":{"id":"db8a6f39-950f-42ea-bc8b-c2e8f4053265","name":"Grace Hopper","email":"apple.cf77f4@example.org","methods":["apple"],"passkeys":[],"created_at":"2026-12-09T23:34:03.301472Z"},"created":false}"#

    /// `POST /v1/auth/exchange` with the code of a QR (no verifier): one passkey, used once.
    static let authExchange =
        #"{"token":"f7410a398dd349ecbfe7b5b40ff17081.d4e3bc865676fbe4111ee79f351d53424f111314fb9fab58dd543844efc5971a","account":{"id":"f7410a39-8dd3-49ec-bfe7-b5b40ff17081","name":"Ada Lovelace","email":"u58b1c1fb59234e@example.org","methods":["password","passkey"],"passkeys":[{"id":"Y0rTR-DpQou5Rgrcpxi8hskG03EK60qUpAj5EjY2vBg","name":"Touch ID on the Mac","created_at":"2026-12-10T00:00:31.572253Z","last_used_at":"2026-12-10T00:00:31.588311Z"}],"created_at":"2026-12-10T00:00:31.551731Z"},"created":false}"#

    /// `POST /v1/auth/exchange` with the PKCE verifier (the web sign-in sheet).
    static let authExchangePKCE =
        #"{"token":"f7410a398dd349ecbfe7b5b40ff17081.d4e3bc865676fbe4111ee79f351d53424f111314fb9fab58dd543844efc5971a","account":{"id":"f7410a39-8dd3-49ec-bfe7-b5b40ff17081","name":"Ada Lovelace","email":"u58b1c1fb59234e@example.org","methods":["password","passkey"],"passkeys":[{"id":"Y0rTR-DpQou5Rgrcpxi8hskG03EK60qUpAj5EjY2vBg","name":"Touch ID on the Mac","created_at":"2026-12-10T00:00:31.572253Z","last_used_at":"2026-12-10T00:00:31.588311Z"}],"created_at":"2026-12-10T00:00:31.551731Z"},"created":false}"#

    /// `POST /v1/auth/passkey/login` (the page calls it; the reply is an AuthResult like the others).
    static let authPasskeyLogin =
        #"{"token":"f7410a398dd349ecbfe7b5b40ff17081.d4e3bc865676fbe4111ee79f351d53424f111314fb9fab58dd543844efc5971a","account":{"id":"f7410a39-8dd3-49ec-bfe7-b5b40ff17081","name":"Ada Lovelace","email":"u58b1c1fb59234e@example.org","methods":["password","passkey"],"passkeys":[{"id":"Y0rTR-DpQou5Rgrcpxi8hskG03EK60qUpAj5EjY2vBg","name":"Touch ID on the Mac","created_at":"2026-12-10T00:00:31.572253Z","last_used_at":"2026-12-10T00:00:31.588311Z"}],"created_at":"2026-12-10T00:00:31.551731Z"},"created":false}"#

    /// `GET /v1/me`.
    static let me =
        #"{"id":"b0d78ef6-cc37-4617-9909-1610179a641f","name":"Ada Lovelace","email":"ada.cf77f4@example.org","methods":["password"],"passkeys":[],"created_at":"2026-12-09T23:33:59.470481Z"}"#

    /// `PATCH /v1/me`: renamed.
    static let mePatch =
        #"{"id":"b0d78ef6-cc37-4617-9909-1610179a641f","name":"Countess Ada","email":"ada.cf77f4@example.org","methods":["password"],"passkeys":[],"created_at":"2026-12-09T23:33:59.470481Z"}"#

    /// `GET /v1/me` for a user made by `app.pair`: no email, no way to sign in.
    static let mePairUser =
        #"{"id":"b70c8dff-0194-4c7b-b519-12df17cf77a4","name":"pair-cf77f4","email":null,"methods":[],"passkeys":[],"created_at":"2026-12-09T23:34:03.372993Z"}"#

    /// `POST /v1/me/passkeys` → 201 (the page calls it): a passkey never used, `last_used_at` null.
    static let mePasskeys =
        #"{"id":"f7410a39-8dd3-49ec-bfe7-b5b40ff17081","name":"Ada Lovelace","email":"u58b1c1fb59234e@example.org","methods":["password","passkey"],"passkeys":[{"id":"Y0rTR-DpQou5Rgrcpxi8hskG03EK60qUpAj5EjY2vBg","name":"Touch ID on the Mac","created_at":"2026-12-10T00:00:31.572253Z","last_used_at":null}],"created_at":"2026-12-10T00:00:31.551731Z"}"#

    /// `DELETE /v1/me/passkeys/{id}` (the page calls it): the passkey that is left.
    static let mePasskeysDelete =
        #"{"id":"f7410a39-8dd3-49ec-bfe7-b5b40ff17081","name":"Ada Lovelace","email":"u58b1c1fb59234e@example.org","methods":["password","passkey"],"passkeys":[{"id":"uZKLzSvNR9e7t78zEPYeWi7X3f6PeEool0X2J9UVAiY","name":"Touch ID","created_at":"2026-12-10T00:00:31.667570Z","last_used_at":null}],"created_at":"2026-12-10T00:00:31.551731Z"}"#

    /// `POST /v1/me/password`: the NEW token.
    static let mePassword =
        #"{"token":"b0d78ef6cc37461799091610179a641f.00f55990310e1e33f4aafefc7618d62cf90324ecf1434d2ea9c03284940a0566","account":{"id":"b0d78ef6-cc37-4617-9909-1610179a641f","name":"Countess Ada","email":"ada.cf77f4@example.org","methods":["password"],"passkeys":[],"created_at":"2026-12-09T23:33:59.470481Z"},"created":false}"#

    /// `POST /v1/me/tokens/rotate`: the NEW token.
    static let meTokensRotate =
        #"{"token":"b0d78ef6cc37461799091610179a641f.1259f5778f2c321acd6b7b1f16baf7244655e38245735b51e23e45e780e161b1","account":{"id":"b0d78ef6-cc37-4617-9909-1610179a641f","name":"Countess Ada","email":"ada.cf77f4@example.org","methods":["password"],"passkeys":[],"created_at":"2026-12-09T23:33:59.470481Z"},"created":false}"#

    /// `POST /v1/me/app-code` with a PKCE challenge → 201: no `link`, no `qr_svg`.
    static let meAppCodePKCE = #"{"code":"Ipf2z7SLuikHsFHH_0qNae6qM7CODcXT-kWHc3u_yTY","expires_in":60}"#

    /// `POST /v1/me/app-code` without a challenge → 201: the code a QR carries, its link and the QR itself.
    static let meAppCode =
        ##"{"code":"ErUw3Gnr3TPhv9IxMX0OWJ6zXF-O28EW3t516zFuF6A","expires_in":120,"link":"askrelay://account?url=http%3A%2F%2Fmy-mac.local%3A8000&code=ErUw3Gnr3TPhv9IxMX0OWJ6zXF-O28EW3t516zFuF6A","qr_svg":"<svg width=\"45mm\" height=\"45mm\" version=\"1.1\" viewBox=\"0 0 45 45\" xmlns=\"http://www.w3.org/2000/svg\"><path d=\"M2,2H3V3H2zM3,2H4V3H3zM4,2H5V3H4zM5,2H6V3H5zM6,2H7V3H6zM7,2H8V3H7zM8,2H9V3H8zM10,2H11V3H10zM11,2H12V3H11zM15,2H16V3H15zM20,2H21V3H20zM22,2H23V3H22zM25,2H26V3H25zM30,2H31V3H30zM31,2H32V3H31zM33,2H34V3H33zM34,2H35V3H34zM36,2H37V3H36zM37,2H38V3H37zM38,2H39V3H38zM39,2H40V3H39zM40,2H41V3H40zM41,2H42V3H41zM42,2H43V3H42zM2,3H3V4H2zM8,3H9V4H8zM10,3H11V4H10zM11,3H12V4H11zM12,3H13V4H12zM13,3H14V4H13zM15,3H16V4H15zM16,3H17V4H16zM18,3H19V4H18zM19,3H20V4H19zM22,3H23V4H22zM23,3H24V4H23zM25,3H26V4H25zM27,3H28V4H27zM28,3H29V4H28zM30,3H31V4H30zM32,3H33V4H32zM36,3H37V4H36zM42,3H43V4H42zM2,4H3V5H2zM4,4H5V5H4zM5,4H6V5H5zM6,4H7V5H6zM8,4H9V5H8zM12,4H13V5H12zM13,4H14V5H13zM18,4H19V5H18zM20,4H21V5H20zM21,4H22V5H21zM24,4H25V5H24zM27,4H28V5H27zM28,4H29V5H28zM29,4H30V5H29zM32,4H33V5H32zM33,4H34V5H33zM34,4H35V5H34zM36,4H37V5H36zM38,4H39V5H38zM39,4H40V5H39zM40,4H41V5H40zM42,4H43V5H42zM2,5H3V6H2zM4,5H5V6H4zM5,5H6V6H5zM6,5H7V6H6zM8,5H9V6H8zM10,5H11V6H10zM11,5H12V6H11zM13,5H14V6H13zM14,5H15V6H14zM15,5H16V6H15zM20,5H21V6H20zM21,5H22V6H21zM23,5H24V6H23zM24,5H25V6H24zM26,5H27V6H26zM27,5H28V6H27zM28,5H29V6H28zM29,5H30V6H29zM31,5H32V6H31zM32,5H33V6H32zM36,5H37V6H36zM38,5H39V6H38zM39,5H40V6H39zM40,5H41V6H40zM42,5H43V6H42zM2,6H3V7H2zM4,6H5V7H4zM5,6H6V7H5zM6,6H7V7H6zM8,6H9V7H8zM14,6H15V7H14zM18,6H19V7H18zM23,6H24V7H23zM26,6H27V7H26zM29,6H30V7H29zM30,6H31V7H30zM32,6H33V7H32zM36,6H37V7H36zM38,6H39V7H38zM39,6H40V7H39zM40,6H41V7H40zM42,6H43V7H42zM2,7H3V8H2zM8,7H9V8H8zM11,7H12V8H11zM12,7H13V8H12zM14,7H15V8H14zM15,7H16V8H15zM16,7H17V8H16zM18,7H19V8H18zM21,7H22V8H21zM22,7H23V8H22zM23,7H24V8H23zM26,7H27V8H26zM31,7H32V8H31zM33,7H34V8H33zM36,7H37V8H36zM42,7H43V8H42zM2,8H3V9H2zM3,8H4V9H3zM4,8H5V9H4zM5,8H6V9H5zM6,8H7V9H6zM7,8H8V9H7zM8,8H9V9H8zM10,8H11V9H10zM12,8H13V9H12zM14,8H15V9H14zM16,8H17V9H16zM18,8H19V9H18zM20,8H21V9H20zM22,8H23V9H22zM24,8H25V9H24zM26,8H27V9H26zM28,8H29V9H28zM30,8H31V9H30zM32,8H33V9H32zM34,8H35V9H34zM36,8H37V9H36zM37,8H38V9H37zM38,8H39V9H38zM39,8H40V9H39zM40,8H41V9H40zM41,8H42V9H41zM42,8H43V9H42zM10,9H11V10H10zM11,9H12V10H11zM12,9H13V10H12zM14,9H15V10H14zM18,9H19V10H18zM19,9H20V10H19zM21,9H22V10H21zM22,9H23V10H22zM24,9H25V10H24zM26,9H27V10H26zM30,9H31V10H30zM31,9H32V10H31zM33,9H34V10H33zM34,9H35V10H34zM2,10H3V11H2zM4,10H5V11H4zM5,10H6V11H5zM7,10H8V11H7zM8,10H9V11H8zM9,10H10V11H9zM15,10H16V11H15zM16,10H17V11H16zM17,10H18V11H17zM18,10H19V11H18zM19,10H20V11H19zM20,10H21V11H20zM21,10H22V11H21zM23,10H24V11H23zM25,10H26V11H25zM26,10H27V11H26zM28,10H29V11H28zM29,10H30V11H29zM30,10H31V11H30zM31,10H32V11H31zM33,10H34V11H33zM34,10H35V11H34zM36,10H37V11H36zM39,10H40V11H39zM41,10H42V11H41zM42,10H43V11H42zM3,11H4V12H3zM4,11H5V12H4zM7,11H8V12H7zM9,11H10V12H9zM10,11H11V12H10zM11,11H12V12H11zM15,11H16V12H15zM21,11H22V12H21zM22,11H23V12H22zM23,11H24V12H23zM24,11H25V12H24zM25,11H26V12H25zM26,11H27V12H26zM30,11H31V12H30zM32,11H33V12H32zM33,11H34V12H33zM35,11H36V12H35zM36,11H37V12H36zM37,11H38V12H37zM38,11H39V12H38zM2,12H3V13H2zM5,12H6V13H5zM7,12H8V13H7zM8,12H9V13H8zM9,12H10V13H9zM12,12H13V13H12zM13,12H14V13H13zM14,12H15V13H14zM16,12H17V13H16zM19,12H20V13H19zM23,12H24V13H23zM25,12H26V13H25zM28,12H29V13H28zM30,12H31V13H30zM32,12H33V13H32zM36,12H37V13H36zM38,12H39V13H38zM39,12H40V13H39zM40,12H41V13H40zM41,12H42V13H41zM2,13H3V14H2zM3,13H4V14H3zM4,13H5V14H4zM6,13H7V14H6zM7,13H8V14H7zM9,13H10V14H9zM10,13H11V14H10zM12,13H13V14H12zM14,13H15V14H14zM15,13H16V14H15zM16,13H17V14H16zM17,13H18V14H17zM20,13H21V14H20zM21,13H22V14H21zM22,13H23V14H22zM26,13H27V14H26zM27,13H28V14H27zM28,13H29V14H28zM29,13H30V14H29zM30,13H31V14H30zM33,13H34V14H33zM37,13H38V14H37zM38,13H39V14H38zM41,13H42V14H41zM4,14H5V15H4zM5,14H6V15H5zM6,14H7V15H6zM7,14H8V15H7zM8,14H9V15H8zM9,14H10V15H9zM11,14H12V15H11zM12,14H13V15H12zM13,14H14V15H13zM19,14H20V15H19zM20,14H21V15H20zM21,14H22V15H21zM24,14H25V15H24zM27,14H28V15H27zM28,14H29V15H28zM29,14H30V15H29zM30,14H31V15H30zM31,14H32V15H31zM33,14H34V15H33zM37,14H38V15H37zM39,14H40V15H39zM40,14H41V15H40zM42,14H43V15H42zM3,15H4V16H3zM4,15H5V16H4zM9,15H10V16H9zM12,15H13V16H12zM15,15H16V16H15zM16,15H17V16H16zM17,15H18V16H17zM20,15H21V16H20zM23,15H24V16H23zM26,15H27V16H26zM27,15H28V16H27zM28,15H29V16H28zM29,15H30V16H29zM31,15H32V16H31zM35,15H36V16H35zM37,15H38V16H37zM39,15H40V16H39zM40,15H41V16H40zM41,15H42V16H41zM42,15H43V16H42zM2,16H3V17H2zM3,16H4V17H3zM4,16H5V17H4zM5,16H6V17H5zM6,16H7V17H6zM8,16H9V17H8zM11,16H12V17H11zM12,16H13V17H12zM13,16H14V17H13zM15,16H16V17H15zM18,16H19V17H18zM20,16H21V17H20zM21,16H22V17H21zM24,16H25V17H24zM28,16H29V17H28zM31,16H32V17H31zM33,16H34V17H33zM34,16H35V17H34zM35,16H36V17H35zM36,16H37V17H36zM37,16H38V17H37zM42,16H43V17H42zM4,17H5V18H4zM7,17H8V18H7zM10,17H11V18H10zM11,17H12V18H11zM13,17H14V18H13zM21,17H22V18H21zM22,17H23V18H22zM23,17H24V18H23zM25,17H26V18H25zM30,17H31V18H30zM32,17H33V18H32zM34,17H35V18H34zM37,17H38V18H37zM38,17H39V18H38zM41,17H42V18H41zM3,18H4V19H3zM8,18H9V19H8zM9,18H10V19H9zM10,18H11V19H10zM12,18H13V19H12zM14,18H15V19H14zM17,18H18V19H17zM18,18H19V19H18zM19,18H20V19H19zM20,18H21V19H20zM23,18H24V19H23zM24,18H25V19H24zM25,18H26V19H25zM26,18H27V19H26zM27,18H28V19H27zM31,18H32V19H31zM32,18H33V19H32zM33,18H34V19H33zM34,18H35V19H34zM35,18H36V19H35zM37,18H38V19H37zM38,18H39V19H38zM39,18H40V19H39zM6,19H7V20H6zM7,19H8V20H7zM9,19H10V20H9zM10,19H11V20H10zM11,19H12V20H11zM15,19H16V20H15zM16,19H17V20H16zM18,19H19V20H18zM19,19H20V20H19zM20,19H21V20H20zM22,19H23V20H22zM26,19H27V20H26zM27,19H28V20H27zM28,19H29V20H28zM32,19H33V20H32zM33,19H34V20H33zM34,19H35V20H34zM37,19H38V20H37zM39,19H40V20H39zM3,20H4V21H3zM5,20H6V21H5zM7,20H8V21H7zM8,20H9V21H8zM10,20H11V21H10zM11,20H12V21H11zM13,20H14V21H13zM15,20H16V21H15zM16,20H17V21H16zM17,20H18V21H17zM18,20H19V21H18zM19,20H20V21H19zM22,20H23V21H22zM24,20H25V21H24zM26,20H27V21H26zM28,20H29V21H28zM29,20H30V21H29zM30,20H31V21H30zM31,20H32V21H31zM32,20H33V21H32zM34,20H35V21H34zM35,20H36V21H35zM41,20H42V21H41zM2,21H3V22H2zM4,21H5V22H4zM5,21H6V22H5zM9,21H10V22H9zM12,21H13V22H12zM14,21H15V22H14zM15,21H16V22H15zM17,21H18V22H17zM18,21H19V22H18zM22,21H23V22H22zM25,21H26V22H25zM26,21H27V22H26zM28,21H29V22H28zM29,21H30V22H29zM31,21H32V22H31zM36,21H37V22H36zM37,21H38V22H37zM40,21H41V22H40zM3,22H4V23H3zM8,22H9V23H8zM9,22H10V23H9zM11,22H12V23H11zM12,22H13V23H12zM17,22H18V23H17zM18,22H19V23H18zM20,22H21V23H20zM22,22H23V23H22zM23,22H24V23H23zM30,22H31V23H30zM31,22H32V23H31zM34,22H35V23H34zM35,22H36V23H35zM36,22H37V23H36zM37,22H38V23H37zM38,22H39V23H38zM39,22H40V23H39zM40,22H41V23H40zM42,22H43V23H42zM3,23H4V24H3zM6,23H7V24H6zM10,23H11V24H10zM15,23H16V24H15zM16,23H17V24H16zM18,23H19V24H18zM20,23H21V24H20zM21,23H22V24H21zM23,23H24V24H23zM24,23H25V24H24zM25,23H26V24H25zM27,23H28V24H27zM28,23H29V24H28zM30,23H31V24H30zM31,23H32V24H31zM33,23H34V24H33zM35,23H36V24H35zM37,23H38V24H37zM38,23H39V24H38zM39,23H40V24H39zM41,23H42V24H41zM42,23H43V24H42zM3,24H4V25H3zM4,24H5V25H4zM8,24H9V25H8zM9,24H10V25H9zM10,24H11V25H10zM13,24H14V25H13zM14,24H15V25H14zM17,24H18V25H17zM18,24H19V25H18zM19,24H20V25H19zM20,24H21V25H20zM24,24H25V25H24zM25,24H26V25H25zM27,24H28V25H27zM30,24H31V25H30zM32,24H33V25H32zM35,24H36V25H35zM37,24H38V25H37zM38,24H39V25H38zM39,24H40V25H39zM41,24H42V25H41zM2,25H3V26H2zM4,25H5V26H4zM6,25H7V26H6zM7,25H8V26H7zM9,25H10V26H9zM13,25H14V26H13zM16,25H17V26H16zM21,25H22V26H21zM22,25H23V26H22zM26,25H27V26H26zM27,25H28V26H27zM28,25H29V26H28zM32,25H33V26H32zM33,25H34V26H33zM34,25H35V26H34zM36,25H37V26H36zM37,25H38V26H37zM42,25H43V26H42zM2,26H3V27H2zM7,26H8V27H7zM8,26H9V27H8zM9,26H10V27H9zM11,26H12V27H11zM12,26H13V27H12zM13,26H14V27H13zM15,26H16V27H15zM19,26H20V27H19zM22,26H23V27H22zM24,26H25V27H24zM25,26H26V27H25zM27,26H28V27H27zM28,26H29V27H28zM31,26H32V27H31zM32,26H33V27H32zM34,26H35V27H34zM41,26H42V27H41zM42,26H43V27H42zM2,27H3V28H2zM3,27H4V28H3zM4,27H5V28H4zM5,27H6V28H5zM7,27H8V28H7zM9,27H10V28H9zM10,27H11V28H10zM11,27H12V28H11zM14,27H15V28H14zM15,27H16V28H15zM16,27H17V28H16zM20,27H21V28H20zM21,27H22V28H21zM22,27H23V28H22zM24,27H25V28H24zM26,27H27V28H26zM29,27H30V28H29zM30,27H31V28H30zM33,27H34V28H33zM36,27H37V28H36zM40,27H41V28H40zM3,28H4V29H3zM6,28H7V29H6zM8,28H9V29H8zM9,28H10V29H9zM10,28H11V29H10zM11,28H12V29H11zM13,28H14V29H13zM17,28H18V29H17zM21,28H22V29H21zM24,28H25V29H24zM32,28H33V29H32zM33,28H34V29H33zM34,28H35V29H34zM37,28H38V29H37zM38,28H39V29H38zM40,28H41V29H40zM41,28H42V29H41zM42,28H43V29H42zM3,29H4V30H3zM11,29H12V30H11zM13,29H14V30H13zM16,29H17V30H16zM18,29H19V30H18zM20,29H21V30H20zM22,29H23V30H22zM23,29H24V30H23zM24,29H25V30H24zM25,29H26V30H25zM28,29H29V30H28zM29,29H30V30H29zM35,29H36V30H35zM38,29H39V30H38zM39,29H40V30H39zM41,29H42V30H41zM6,30H7V31H6zM8,30H9V31H8zM11,30H12V31H11zM17,30H18V31H17zM18,30H19V31H18zM21,30H22V31H21zM23,30H24V31H23zM24,30H25V31H24zM26,30H27V31H26zM27,30H28V31H27zM28,30H29V31H28zM30,30H31V31H30zM32,30H33V31H32zM34,30H35V31H34zM35,30H36V31H35zM37,30H38V31H37zM38,30H39V31H38zM3,31H4V32H3zM5,31H6V32H5zM7,31H8V32H7zM10,31H11V32H10zM11,31H12V32H11zM16,31H17V32H16zM17,31H18V32H17zM18,31H19V32H18zM19,31H20V32H19zM20,31H21V32H20zM24,31H25V32H24zM25,31H26V32H25zM27,31H28V32H27zM32,31H33V32H32zM36,31H37V32H36zM39,31H40V32H39zM41,31H42V32H41zM2,32H3V33H2zM4,32H5V33H4zM7,32H8V33H7zM8,32H9V33H8zM11,32H12V33H11zM13,32H14V33H13zM14,32H15V33H14zM15,32H16V33H15zM17,32H18V33H17zM18,32H19V33H18zM20,32H21V33H20zM24,32H25V33H24zM27,32H28V33H27zM29,32H30V33H29zM30,32H31V33H30zM36,32H37V33H36zM37,32H38V33H37zM38,32H39V33H38zM39,32H40V33H39zM40,32H41V33H40zM41,32H42V33H41zM4,33H5V34H4zM5,33H6V34H5zM6,33H7V34H6zM11,33H12V34H11zM12,33H13V34H12zM15,33H16V34H15zM17,33H18V34H17zM19,33H20V34H19zM21,33H22V34H21zM25,33H26V34H25zM28,33H29V34H28zM30,33H31V34H30zM31,33H32V34H31zM32,33H33V34H32zM33,33H34V34H33zM37,33H38V34H37zM39,33H40V34H39zM40,33H41V34H40zM3,34H4V35H3zM5,34H6V35H5zM6,34H7V35H6zM8,34H9V35H8zM9,34H10V35H9zM11,34H12V35H11zM12,34H13V35H12zM13,34H14V35H13zM15,34H16V35H15zM18,34H19V35H18zM19,34H20V35H19zM21,34H22V35H21zM23,34H24V35H23zM24,34H25V35H24zM26,34H27V35H26zM31,34H32V35H31zM32,34H33V35H32zM33,34H34V35H33zM34,34H35V35H34zM35,34H36V35H35zM36,34H37V35H36zM37,34H38V35H37zM38,34H39V35H38zM39,34H40V35H39zM42,34H43V35H42zM10,35H11V36H10zM12,35H13V36H12zM13,35H14V36H13zM14,35H15V36H14zM16,35H17V36H16zM22,35H23V36H22zM23,35H24V36H23zM24,35H25V36H24zM28,35H29V36H28zM31,35H32V36H31zM33,35H34V36H33zM34,35H35V36H34zM38,35H39V36H38zM39,35H40V36H39zM42,35H43V36H42zM2,36H3V37H2zM3,36H4V37H3zM4,36H5V37H4zM5,36H6V37H5zM6,36H7V37H6zM7,36H8V37H7zM8,36H9V37H8zM10,36H11V37H10zM11,36H12V37H11zM12,36H13V37H12zM13,36H14V37H13zM16,36H17V37H16zM18,36H19V37H18zM19,36H20V37H19zM24,36H25V37H24zM25,36H26V37H25zM26,36H27V37H26zM30,36H31V37H30zM31,36H32V37H31zM33,36H34V37H33zM34,36H35V37H34zM36,36H37V37H36zM38,36H39V37H38zM41,36H42V37H41zM2,37H3V38H2zM8,37H9V38H8zM10,37H11V38H10zM13,37H14V38H13zM14,37H15V38H14zM15,37H16V38H15zM18,37H19V38H18zM20,37H21V38H20zM21,37H22V38H21zM25,37H26V38H25zM27,37H28V38H27zM28,37H29V38H28zM29,37H30V38H29zM33,37H34V38H33zM34,37H35V38H34zM38,37H39V38H38zM42,37H43V38H42zM2,38H3V39H2zM4,38H5V39H4zM5,38H6V39H5zM6,38H7V39H6zM8,38H9V39H8zM14,38H15V39H14zM15,38H16V39H15zM17,38H18V39H17zM18,38H19V39H18zM20,38H21V39H20zM21,38H22V39H21zM23,38H24V39H23zM24,38H25V39H24zM26,38H27V39H26zM27,38H28V39H27zM29,38H30V39H29zM34,38H35V39H34zM35,38H36V39H35zM36,38H37V39H36zM37,38H38V39H37zM38,38H39V39H38zM40,38H41V39H40zM2,39H3V40H2zM4,39H5V40H4zM5,39H6V40H5zM6,39H7V40H6zM8,39H9V40H8zM10,39H11V40H10zM12,39H13V40H12zM13,39H14V40H13zM16,39H17V40H16zM17,39H18V40H17zM19,39H20V40H19zM20,39H21V40H20zM21,39H22V40H21zM22,39H23V40H22zM26,39H27V40H26zM29,39H30V40H29zM33,39H34V40H33zM34,39H35V40H34zM35,39H36V40H35zM38,39H39V40H38zM42,39H43V40H42zM2,40H3V41H2zM4,40H5V41H4zM5,40H6V41H5zM6,40H7V41H6zM8,40H9V41H8zM10,40H11V41H10zM13,40H14V41H13zM15,40H16V41H15zM21,40H22V41H21zM23,40H24V41H23zM24,40H25V41H24zM27,40H28V41H27zM28,40H29V41H28zM31,40H32V41H31zM32,40H33V41H32zM37,40H38V41H37zM39,40H40V41H39zM40,40H41V41H40zM41,40H42V41H41zM42,40H43V41H42zM2,41H3V42H2zM8,41H9V42H8zM13,41H14V42H13zM16,41H17V42H16zM19,41H20V42H19zM20,41H21V42H20zM22,41H23V42H22zM23,41H24V42H23zM25,41H26V42H25zM28,41H29V42H28zM29,41H30V42H29zM34,41H35V42H34zM37,41H38V42H37zM41,41H42V42H41zM2,42H3V43H2zM3,42H4V43H3zM4,42H5V43H4zM5,42H6V43H5zM6,42H7V43H6zM7,42H8V43H7zM8,42H9V43H8zM10,42H11V43H10zM12,42H13V43H12zM14,42H15V43H14zM15,42H16V43H15zM18,42H19V43H18zM21,42H22V43H21zM22,42H23V43H22zM23,42H24V43H23zM24,42H25V43H24zM27,42H28V43H27zM29,42H30V43H29zM32,42H33V43H32zM34,42H35V43H34zM36,42H37V43H36zM37,42H38V43H37zM38,42H39V43H38zM39,42H40V43H39zM41,42H42V43H41z\" id=\"qr-path\" fill=\"#000000\" fill-opacity=\"1\" fill-rule=\"nonzero\" stroke=\"none\" /></svg>"}"##

    // The names the other tests use.
    static let token =
        "b0d78ef6cc37461799091610179a641f.a4b9598bdf9e1b13c553257b88fac1c5aa86505f0c56991504d01623b1db21df"
    static let account = me
    static let accountOfAPairedUser = mePairUser
    static let authResult = emailSignup
    static let appCode = meAppCodePKCE
    static let appCodeForQR = meAppCode
    static let refusal = #"{"detail":"Wrong email or password.","code":"invalid_credentials"}"#

    // MARK: Refusals

    /// One refusal as it arrived: the status line, `Retry-After` when there was one, the body.
    struct Refusal: Sendable, CustomTestStringConvertible {
        let name: String
        let request: String
        let status: Int
        var retryAfter: String?
        let body: String
        var testDescription: String { name }
    }

    /// Every refusal of an account route: `{"detail", "code"}`.
    static let refusals: [Refusal] = [
        Refusal(
            name: "error_account_disabled", request: "POST /v1/auth/email/login", status: 403,
            body: #"{"detail":"This account is disabled.","code":"account_disabled"}"#),
        Refusal(
            name: "error_busy", request: "POST /v1/auth/email/login", status: 429, retryAfter: "2",
            body: #"{"detail":"The relay is busy: try again in a moment.","code":"busy"}"#),
        Refusal(
            name: "error_code_invalid", request: "POST /v1/auth/email/reset", status: 403,
            body: #"{"detail":"This reset code is not valid.","code":"code_invalid"}"#),
        Refusal(
            name: "error_code_invalid_exchange", request: "POST /v1/auth/exchange", status: 403,
            body: #"{"detail":"This code has expired or was already used.","code":"code_invalid"}"#),
        Refusal(
            name: "error_email_in_use", request: "POST /v1/auth/email/signup", status: 409,
            body: #"{"detail":"An account with this email already exists.","code":"email_in_use"}"#),
        Refusal(
            name: "error_invalid_credentials", request: "POST /v1/auth/email/login", status: 401,
            body: #"{"detail":"Wrong email or password.","code":"invalid_credentials"}"#),
        Refusal(
            name: "error_invalid_email", request: "POST /v1/auth/email/signup", status: 422,
            body: #"{"detail":"This is not an email address.","code":"invalid_email"}"#),
        Refusal(
            name: "error_invalid_name", request: "POST /v1/auth/email/signup", status: 422,
            body: #"{"detail":"The name must have 1 to 80 characters.","code":"invalid_name"}"#),
        Refusal(
            name: "error_invalid_request", request: "POST /v1/auth/email/login", status: 422,
            body: #"{"detail":"Send a JSON object with these text fields: email, password.","code":"invalid_request"}"#),
        Refusal(
            name: "error_invalid_request_challenge", request: "POST /v1/me/app-code", status: 422,
            body:
                #"{"detail":"The challenge must be a PKCE S256 challenge: 43 base64url characters.","code":"invalid_request"}"#
        ),
        Refusal(
            name: "error_invalid_token", request: "POST /v1/auth/apple", status: 401,
            body: #"{"detail":"This Apple identity token is not accepted.","code":"invalid_token"}"#),
        Refusal(
            name: "error_invite_invalid", request: "POST /v1/auth/email/signup", status: 403,
            body: #"{"detail":"This invite code is not valid.","code":"invite_invalid"}"#),
        Refusal(
            name: "error_invite_required", request: "POST /v1/auth/google", status: 403,
            body: #"{"detail":"A new account needs an invite code.","code":"invite_required"}"#),
        Refusal(
            name: "error_no_password", request: "POST /v1/me/password", status: 409,
            body: #"{"detail":"This account has no password: set one with a reset code.","code":"no_password"}"#),
        Refusal(
            name: "error_nonce_invalid", request: "POST /v1/auth/apple", status: 401,
            body:
                #"{"detail":"The sign-in nonce is not valid: ask for a new one and sign in again.","code":"nonce_invalid"}"#
        ),
        Refusal(
            name: "error_not_found", request: "DELETE /v1/me/passkeys/no-such-id", status: 404,
            body: #"{"detail":"This account has no such passkey.","code":"not_found"}"#),
        Refusal(
            name: "error_origin_not_allowed", request: "POST /v1/auth/passkey/options", status: 403,
            body:
                #"{"detail":"Passkeys are tied to one address. This page is open at https://my-mac.tail1234.ts.net and this relay's PUBLIC_URL is http://my-mac.local:8000. To use passkeys here, set PUBLIC_URL=https://my-mac.tail1234.ts.net in .env on the Mac and restart the Python relay.","code":"origin_not_allowed"}"#
        ),
        Refusal(
            name: "error_origin_not_allowed_http", request: "POST /v1/auth/passkey/options", status: 403,
            body:
                #"{"detail":"Passkeys are tied to one address. Open the relay at http://localhost on the Mac, or at its PUBLIC_URL when that is an https address (it is http://my-mac.local:8000).","code":"origin_not_allowed"}"#
        ),
        Refusal(
            name: "error_passkey_exists", request: "POST /v1/me/passkeys", status: 409,
            body: #"{"detail":"This passkey is already registered.","code":"passkey_exists"}"#),
        Refusal(
            name: "error_passkey_invalid", request: "POST /v1/auth/passkey/login", status: 401,
            body: #"{"detail":"This passkey was not accepted.","code":"passkey_invalid"}"#),
        Refusal(
            name: "error_provider_disabled", request: "POST /v1/auth/apple", status: 404,
            body: #"{"detail":"Sign in with Apple is not set up on this relay.","code":"provider_disabled"}"#),
        Refusal(
            name: "error_provider_unavailable", request: "POST /v1/auth/google", status: 503,
            body:
                #"{"detail":"The keys of Google cannot be fetched right now: try again in a moment.","code":"provider_unavailable"}"#
        ),
        Refusal(
            name: "error_too_large", request: "POST /v1/auth/email/login", status: 413,
            body: #"{"detail":"The request body is larger than 16 KiB.","code":"too_large"}"#),
        Refusal(
            name: "error_too_many_attempts", request: "POST /v1/auth/email/login", status: 429, retryAfter: "899",
            body: #"{"detail":"Too many failed attempts: try again later.","code":"too_many_attempts"}"#),
        Refusal(
            name: "error_too_many_passkeys", request: "POST /v1/me/passkeys/options", status: 409,
            body: #"{"detail":"This account already has 10 passkeys: remove one first.","code":"too_many_passkeys"}"#),
        Refusal(
            name: "error_unsupported_media_type", request: "POST /v1/auth/email/login", status: 415,
            body: #"{"detail":"Send the request body as application/json.","code":"unsupported_media_type"}"#),
        Refusal(
            name: "error_weak_password", request: "POST /v1/auth/email/signup", status: 422,
            body:
                #"{"detail":"The password must have 8 to 128 characters and must not be the email.","code":"weak_password"}"#
        ),
        Refusal(
            name: "error_wrong_password", request: "POST /v1/me/password", status: 403,
            body: #"{"detail":"The current password is wrong.","code":"wrong_password"}"#),
        Refusal(
            name: "error_wrong_password_delete", request: "POST /v1/me/delete", status: 403,
            body: #"{"detail":"The current password is wrong.","code":"wrong_password"}"#),
    ]

    /// Refusals without `code`, from the two relays on 2026-12-10: the token check, the ask path,
    /// FastAPI's own 404 / 405 / 422 (its 422 has a list where the others have a sentence), and the
    /// front door answering for a Python relay that is not running.
    static let refusalsWithoutCode: [Refusal] = [
        Refusal(
            name: "error_bad_token", request: "GET /v1/me", status: 401, body: #"{"detail":"missing or invalid token"}"#
        ),
        Refusal(
            name: "ask_bad_token_rust", request: "POST /v1/sessions/{id}/asks", status: 401,
            body: #"{"detail":"missing or invalid token"}"#),
        Refusal(
            name: "me_after_delete", request: "GET /v1/me", status: 401, body: #"{"detail":"missing or invalid token"}"#
        ),
        Refusal(
            name: "session_422_rust", request: "POST /v1/sessions", status: 422,
            body: #"{"detail":"device_label: 1 to 100 characters"}"#),
        Refusal(
            name: "session_422_python", request: "POST /v1/sessions", status: 422,
            body:
                #"{"detail":[{"type":"string_too_short","loc":["body","device_label"],"msg":"String should have at least 1 character","input":"","ctx":{"min_length":1}}]}"#
        ),
        Refusal(
            name: "search_422_python", request: "GET /v1/search?q=", status: 422,
            body:
                #"{"detail":[{"type":"string_too_short","loc":["query","q"],"msg":"String should have at least 1 character","input":"","ctx":{"min_length":1}}]}"#
        ),
        Refusal(
            name: "ask_deadline_422", request: "POST /v1/sessions/{id}/asks", status: 422,
            body: #"{"detail":"deadline_s must be one of [5, 10, 30, 60]"}"#),
        Refusal(
            name: "ask_unknown_session", request: "POST /v1/sessions/{id}/asks", status: 404,
            body: #"{"detail":"unknown session"}"#),
        Refusal(
            name: "session_unknown", request: "GET /v1/sessions/{id}", status: 404,
            body: #"{"detail":"unknown session"}"#),
        Refusal(
            name: "image_unknown", request: "GET /v1/questions/{id}/image", status: 404,
            body: #"{"detail":"no photo for this question"}"#),
        Refusal(
            name: "ask_session_ended", request: "POST /v1/sessions/{id}/asks", status: 409,
            body: #"{"detail":"this session has ended"}"#),
        Refusal(name: "fastapi_404", request: "GET /v1/nothing-here", status: 404, body: #"{"detail":"Not Found"}"#),
        Refusal(name: "fastapi_405", request: "DELETE /v1/me", status: 405, body: #"{"detail":"Method Not Allowed"}"#),
        Refusal(
            name: "front_door_502", request: "GET /v1/auth/config", status: 502,
            body: #"{"detail":"the Python relay does not answer at http://127.0.0.1:8811"}"#),
    ]
}
