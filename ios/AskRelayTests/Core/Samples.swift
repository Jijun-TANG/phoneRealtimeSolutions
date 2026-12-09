//  Samples.swift — JSON for the decoding tests. The first group is what the Mac relays really sent
//  on 2026-12-08 (fake model), byte for byte. The second group is written by hand from the
//  contract (docs/BUILD_PLAN.md §6): Relay mode's reply, and the account routes, which did not
//  exist yet when these tests were written.

import Foundation

enum Samples {
    // MARK: Captured from the running relays

    /// `POST /v1/sessions`.
    static let sessionCreate = #"{"session_id":"829bde89-2c30-42ef-a97b-5e75035481cd","provider":"fake","deadlines":[5,10,30,60],"default_deadline_s":10.0,"profiles":{"5":"fake","10":"fake","30":"fake","60":"fake"}}"#

    /// `POST /v1/sessions/{id}/asks`: the whole event stream of one ask.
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
    static var askStreamLines: [String] {
        askStream.split(separator: "\n").map(String.init)
    }

    /// `GET /v1/sessions`: medians as `61.0`, the cost as a string.
    static let sessionsList = #"[{"id":"829bde89-2c30-42ef-a97b-5e75035481cd","device_label":"iPhone","subject":"culture générale","started_at":"2026-12-08T23:10:40.108624Z","ended_at":null,"asks":1,"questions":1,"inside_deadline":1,"p50_ttfa_ms":61.0,"p50_overhead_ms":0.0,"cost_usd":"0.000000"}]"#

    /// `GET /v1/sessions/{id}` from the Python relay: dates end in `Z`, `deadline_s` is `10.0`.
    static let sessionDetailPython = #"{"session":{"id":"829bde89-2c30-42ef-a97b-5e75035481cd","device_label":"iPhone","subject":"culture générale","locale":"fr-FR","started_at":"2026-12-08T23:10:40.108624Z","ended_at":null},"asks":[{"ask_id":"1ba8bf20-e94b-4025-bf12-74e215ba4ad4","status":"answered","deadline_s":10.0,"ttfa_ms":61,"total_ms":121,"overhead_ms":0,"model":"fake","issues":[],"created_at":"2026-12-08T23:10:40.215203Z","questions":[{"id":"24bd5061-01a8-4121-a293-952cef10388b","index":1,"kind":"mcq","lang":"fr","question_text":"Quelle est la capitale de l'Australie ?","choices":[{"text":"Sydney","label":"A","key_error":"plus grande ville, pas la capitale"},{"text":"Canberra","label":"B","key_error":""},{"text":"Melbourne","label":"C","key_error":"ancienne capitale provisoire"},{"text":"Perth","label":"D","key_error":"capitale d'un État, pas du pays"}],"answer":"B","answer_text":"Canberra","accepted":[],"explanation":"Canberra est la capitale fédérale de l'Australie depuis 1913.","confidence":0.9}]}]}"#

    /// The same session from the Rust relay: dates end in `+00:00`, `deadline_s` is `10`.
    static let sessionDetailRust = #"{"session":{"id":"829bde89-2c30-42ef-a97b-5e75035481cd","device_label":"iPhone","subject":"culture générale","locale":"fr-FR","started_at":"2026-12-08T23:10:40.108624+00:00","ended_at":null},"asks":[{"ask_id":"1ba8bf20-e94b-4025-bf12-74e215ba4ad4","status":"answered","deadline_s":10,"ttfa_ms":61,"total_ms":121,"overhead_ms":0,"model":"fake","issues":[],"created_at":"2026-12-08T23:10:40.215203+00:00","questions":[{"id":"24bd5061-01a8-4121-a293-952cef10388b","index":1,"kind":"mcq","lang":"fr","question_text":"Quelle est la capitale de l'Australie ?","choices":[{"text":"Sydney","label":"A","key_error":"plus grande ville, pas la capitale"},{"text":"Canberra","label":"B","key_error":""},{"text":"Melbourne","label":"C","key_error":"ancienne capitale provisoire"},{"text":"Perth","label":"D","key_error":"capitale d'un État, pas du pays"}],"answer":"B","answer_text":"Canberra","accepted":[],"explanation":"Canberra est la capitale fédérale de l'Australie depuis 1913.","confidence":0.9}]}]}"#

    /// `GET /v1/search?q=…`.
    static let search = #"[{"id":"24bd5061-01a8-4121-a293-952cef10388b","kind":"mcq","lang":"fr","question_text":"Quelle est la capitale de l'Australie ?","answer":"B","answer_text":"Canberra","explanation":"Canberra est la capitale fédérale de l'Australie depuis 1913.","created_at":"2026-12-08T23:10:40.335362Z","similarity":0.9462259780453801}]"#

    // MARK: Written from the contract

    /// `GET /v1/sessions/{id}` as Relay mode answers it (RelayCore.history): no dates, upper-case ids.
    static let sessionDetailRelayMode = #"""
        {"session":{"id":"8162BC77-A7C2-480D-B7C1-D59BD1ECE6EA"},"asks":[{"ask_id":"6F1C2A8E-0000-4000-8000-000000000001",
         "status":"late","deadline_s":5,"ttfa_ms":6100,"total_ms":9050,"overhead_ms":2,"model":"claude-haiku-5-5","issues":["léger flou"],
         "questions":[{"id":"0B9D0000-0000-4000-8000-000000000002","index":1,"kind":"blank","lang":"fr",
           "question_text":"Symbole chimique de l'or ?","choices":[],"answer":"Au","answer_text":"Au","accepted":["AU"],
           "explanation":"Du latin aurum.","confidence":0.97}]}]}
        """#

    /// A session nobody asked anything in: the last fields of its summary are null.
    static let sessionsListEmptySession = #"""
        [{"id":"0e4f6f0c-2f0b-4b53-9d0c-0d2a8f3f6a11","device_label":"iPad","subject":null,
          "started_at":"2026-12-09T08:00:00Z","ended_at":"2026-12-09T08:30:00.5Z","asks":0,"questions":0,"inside_deadline":0,
          "p50_ttfa_ms":null,"p50_overhead_ms":null,"cost_usd":null}]
        """#

    static let authConfig = #"""
        {"providers": ["email", "passkey", "apple", "google"],
         "google_client_id": "1234567890-abcdefghijklmnopqrstuvwxyz012345.apps.googleusercontent.com", "signup": "invite"}
        """#

    static let authConfigEmailOnly = #"{"providers": ["email", "passkey"], "google_client_id": null, "signup": "invite"}"#

    static let authChallenge = #"{"nonce": "f0YsOfrJgeVEEX66JLWz7mAomQN2AtPmxhiMywCgq04tcRZCtyawRA", "expires_in": 600}"#

    static let token = "5f0c1e6a9b7d4c3e8a2f1b0c9d8e7f6a.9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"

    static let account = #"""
        {"id": "5f0c1e6a-9b7d-4c3e-8a2f-1b0c9d8e7f6a", "name": "Ada Lovelace", "email": "ada@example.com",
         "methods": ["password", "passkey"],
         "passkeys": [{"id": "kZ3vX0mQpL7sT2uW9yB4cA", "name": "MacBook Touch ID", "created_at": "2026-12-09T10:12:00.000001Z",
                       "last_used_at": null},
                      {"id": "Qm9iJ3MgaVBob25l", "name": "iPhone", "created_at": "2026-12-09T11:00:00Z",
                       "last_used_at": "2026-12-09T11:05:30.25Z"}],
         "created_at": "2026-12-09T10:11:12.123456Z"}
        """#

    /// A user made by `app.pair`: no email, no way to sign in.
    static let accountOfAPairedUser = #"""
        {"id": "7a1d3b52-6c0e-4f7a-9d21-3e5b8c4f0a66", "name": "me", "email": null, "methods": [], "passkeys": [],
         "created_at": "2026-12-07T09:00:00Z"}
        """#

    static let authResult = #"{"token": "\#(token)", "account": \#(account), "created": true}"#

    /// `POST /v1/me/app-code` with a PKCE challenge, then without (the code a QR carries).
    static let appCode = #"{"code": "o3mYlWqUip7DXWE9I9xLkc01AdKu1ap53IJlAoQ2nkI", "expires_in": 60}"#
    static let appCodeForQR = #"""
        {"code": "ir3Lzl4b4s-tlMirvq_-Ra6WP-qEoM-ve0f87gmcKl8", "expires_in": 120,
         "link": "askrelay://account?url=http%3A%2F%2Fmac.local%3A8000&code=ir3Lzl4b4s-tlMirvq_-Ra6WP-qEoM-ve0f87gmcKl8",
         "qr_svg": "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 33 33\"><path d=\"M2,2H9V9H2z\"/></svg>"}
        """#

    static let refusal = #"{"detail": "Wrong email or password.", "code": "invalid_credentials"}"#
}
