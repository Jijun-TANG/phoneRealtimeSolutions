//  NoticeTests.swift — the sentences: each refusal of the relay and each way a relay cannot be
//  reached has its own, and they say what to do next.

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// `SignInError` and `Notice`: which sentence each failure gets, word for word.
struct NoticeTests {
    /// A refusal as the account routes make it. Its sentence shows only where the app has none of its own.
    ///
    /// It stands in for `RelayClient.refusal`, which makes the same `RelayError` out of a real reply. The tests hand it
    /// to `SignInError`, the line under the sign-in form, or to `Notice`, the banner. "The relay's own words" must only
    /// come back for a code the app has never heard of.
    ///
    /// - Parameters:
    ///   - status: `Int`, the HTTP status.
    ///   - code: `String`, what the app chooses its sentence by.
    ///   - retryAfter: `Int?`, seconds.
    /// - Returns: `RelayError`.
    private func refusal(_ status: Int, _ code: String, retryAfter: Int? = nil) -> RelayError {
        .api(status: status, code: code, detail: "the relay's own words", retryAfter: retryAfter)
    }

    /// Chosen by the `code`, and by the form: `code_invalid` is a spent reset code in one, a slow sign-in page in
    /// another.
    ///
    /// In the app `attemptSignIn` makes a `SignInError` out of what a request has thrown, and the sign-in screen shows
    /// its `text`. Here the refusals are made by `refusal`, one after the other, and nothing is sent. The codes are
    /// those the account routes of the Python relay answer with, so this test holds the app's half of that agreement.
    /// The last one is a code that does not exist: the app then shows the sentence of the relay.
    @Test func eachRefusalOfASignInHasItsSentence() {
        #expect(SignInError(refusal(401, "invalid_credentials")).text == "Wrong email or password.")
        #expect(
            SignInError(refusal(429, "busy", retryAfter: 2)).text == "The relay is busy. Try again in a few seconds.")
        // Rounded up to whole minutes, and a number from the network never stops the app.
        for (seconds, minutes) in [(0, 1), (60, 1), (61, 2), (899, 15), (Int.max, Int.max / 60 + 1)] {
            #expect(
                SignInError(refusal(429, "too_many_attempts", retryAfter: seconds))
                    == .tooManyAttempts(minutes: minutes))
        }
        #expect(
            SignInError(refusal(403, "invite_invalid")).text
                == "This invite code no longer works (a code works once, for 24 hours). On the Mac run: uv run python -m app.account invite"
        )
        #expect(
            SignInError(refusal(403, "invite_required"), provider: "Google").text
                == "This is the first sign-in for this account. Choose Create account, type an invite code, then continue with Google."
        )
        #expect(
            SignInError(refusal(403, "invite_required"), provider: "").text
                == "Type an invite code. On the Mac run: uv run python -m app.account invite")  // with an email
        #expect(
            SignInError(refusal(409, "email_in_use")).text
                == "An account with this email already exists. Sign in with its password.")
        #expect(SignInError(refusal(422, "weak_password")).text == "Use 8 characters or more, and not your email.")
        #expect(
            SignInError(refusal(403, "code_invalid"), email: "ada@example.com", inReset: true).text
                == "This reset code no longer works. On the Mac run: uv run python -m app.account reset ada@example.com"
        )
        #expect(SignInError(refusal(403, "code_invalid")) == .pageCodeInvalid)
        #expect(SignInError(refusal(403, "wrong_password")) == .wrongPassword)
        #expect(SignInError(refusal(418, "something_new")).text == "the relay's own words")
    }

    /// `Retry-After` in whole minutes, rounded up, never zero; without it only "later".
    ///
    /// On the relay `throttled` counts the wrong passwords and says how many seconds are left; `RelayClient.refusal`
    /// reads them from the header. The test begins at the next step, with the error ready made, and follows it through
    /// `SignInError` to the sentence. `LiveRelayTests` goes the whole way, with real wrong passwords.
    @Test func tooManyAttemptsSaysHowManyMinutes() {
        #expect(
            SignInError(refusal(429, "too_many_attempts", retryAfter: 840)).text
                == "Too many wrong attempts. Try again in 14 minutes, or reset the password with a code from the Mac.")
        #expect(SignInError(refusal(429, "too_many_attempts", retryAfter: 61)) == .tooManyAttempts(minutes: 2))
        #expect(SignInError(refusal(429, "too_many_attempts", retryAfter: 5)).text.contains("in 1 minute,"))
        #expect(SignInError(refusal(429, "too_many_attempts")).text.contains("Try again later"))
    }

    /// The front door's 502 has no code: to a sign-in the account service is down, elsewhere history is.
    ///
    /// The Rust relay writes that 502 in `proxy`, when the Python relay behind it does not answer. The test puts such
    /// an error into both types: `SignInError` for the sign-in form, `Notice` for what a phone does that is already
    /// signed in. Errors that arise on the phone are among the cases: no network is `offline` in both, and a failure of
    /// Google's page brings its own reason along.
    @Test func anAnswerWithoutACodeGoesByItsStatus() {
        #expect(
            SignInError(RelayError.http(502, "the Python relay does not answer at http://127.0.0.1:8001"))
                == .accountServiceDown)
        #expect(SignInError(RelayError.http(500, "")) == .accountServiceDown)
        #expect(SignInError(RelayError.http(404, "Not Found")).text == "Not Found (404)")
        #expect(SignInError(URLError(.timedOut)) == .offline)
        #expect(SignInError(SignInFailure(.googleFailed)) == .googleFailed)
        #expect(Notice(RelayError.http(502, "")) == .historyNeedsPython)
        #expect(Notice(URLError(.notConnectedToInternet)) == .offline)
        #expect(Notice(refusal(403, "wrong_password")) == .refused(.wrongPassword))
        #expect(Notice.refused(.wrongPassword).text == "Wrong password.")
    }

    /// Six causes, six pieces of advice, and "Open Settings" only where iOS's local-network switch can help.
    ///
    /// In the app `attemptContact` calls `Notice.unreachable` when the first request to a relay has failed. Here the
    /// test makes the `URLError` itself, so no network is needed and every cause can be had. `NoticeBanner` draws four
    /// things from the notice: `text`, `help`, and the two buttons that come from `testURL` and `offersSettings`. For
    /// each cause the test looks at those that matter.
    @Test func anUnreachableRelayIsExplainedByTheSystemsErrorCode() throws {
        let mac = try #require(URL(string: "http://my-mac.local:8000"))
        let first = Notice.unreachable(mac, URLError(.notConnectedToInternet))
        #expect(
            first.text
                == "AskRelay can't reach my-mac.local yet. If iOS just asked to let AskRelay find devices on your local "
                + "network, tap Allow, then Retry. Otherwise check that the relay is running on the Mac and that this iPhone is on the same Wi-Fi."
        )
        #expect(
            first.help
                == "Test: open http://my-mac.local:8000/healthz in Safari on this iPhone. If Safari shows it and AskRelay "
                + "still can't connect, turn on Settings › Privacy & Security › Local Network › AskRelay.")
        #expect(first.testURL?.absoluteString == "http://my-mac.local:8000/healthz" && first.offersSettings)

        #expect(
            Notice.unreachable(mac, URLError(.cannotFindHost)).text.hasPrefix(
                "The name my-mac.local was not found on this network. Try the Mac's numeric address (on the Mac: ipconfig getifaddr en0)."
            ))
        #expect(
            Notice.unreachable(mac, URLError(.timedOut)).text.hasPrefix(
                "my-mac.local does not answer on port 8000. Is the relay running on the Mac, started with HOST=0.0.0.0?"
            ))
        #expect(Notice.unreachable(mac, URLError(.cannotConnectToHost)) == Notice.unreachable(mac, URLError(.timedOut)))

        // -1022 is App Transport Security refusing plain http to a name that is not local.
        let far = try #require(URL(string: "http://relay.example.com:8000"))
        let blocked = Notice.unreachable(far, URLError(.appTransportSecurityRequiresSecureConnection))
        #expect(
            blocked.text
                == "iOS only allows http:// for local names and numeric addresses. Use https:// for relay.example.com.")
        #expect(blocked.testURL == nil && !blocked.offersSettings && blocked.help == nil)

        let tailnet = try #require(URL(string: "https://mac.tail1234.ts.net"))
        let insecure = Notice.unreachable(tailnet, URLError(.secureConnectionFailed))
        #expect(
            insecure.text
                == "The secure connection to mac.tail1234.ts.net failed. Is Tailscale connected on this iPhone?")
        #expect(!insecure.offersSettings && insecure.testURL?.absoluteString == "https://mac.tail1234.ts.net/healthz")

        let here = try #require(URL(string: "http://localhost:8000"))
        #expect(
            Notice.unreachable(here, URLError(.cannotConnectToHost)).text
                == "localhost means this iPhone itself. Type the Mac's name followed by .local, for example my-mac.local "
                + "(on the Mac: scutil --get LocalHostName).")
    }

    /// The other sentences a user is likely to meet: a change of wording has to pass here.
    ///
    /// No model is made and nothing is sent: each case is simply asked for its `text`. On the screen `NoticeBanner`
    /// shows that text, and `RootView` has VoiceOver read it aloud as soon as it is there. The last sentence belongs to
    /// `SignInError` and stands under the sign-in form instead.
    @Test func theEverydayNoticesSayWhatToDo() {
        #expect(
            Notice.signedOut(relay: "Studio").text
                == "You were signed out of Studio (the password was changed, or other devices were signed out). Sign in again."
        )
        #expect(
            Notice.codeExpired.text
                == "This code has expired or was already used. On the Mac's page choose Connect an iPhone again and scan the new code."
        )
        #expect(
            Notice.accountServiceDown.text
                == "This relay answered, but its account service is not running. Try again in a moment.")
        #expect(Notice.signInUnconfirmed.text == "The relay could not confirm your sign-in. Try again in a moment.")
        #expect(
            Notice.historyNeedsPython.text
                == "History and search need the Mac's second program (the Python relay), which is not running. Answers still work."
        )
        #expect(Notice.capture(.pageLimit).text == "A question can have 4 pages at most.")
        #expect(
            SignInError.appleUnavailable.text
                == "Sign in with Apple could not start. An app installed with a free Apple ID "
                + "cannot include Sign in with Apple. Use email, Google or the QR code.")
    }
}
