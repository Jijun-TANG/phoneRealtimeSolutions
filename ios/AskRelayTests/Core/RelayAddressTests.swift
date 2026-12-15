//  RelayAddressTests.swift — what the user typed → the relay's base URL, and the askrelay:// links:
//  every form a relay hands out, and nothing that is only half right.

import Foundation
import Testing

@testable import AskRelay

/// `RelayAddress`: one text in, one base URL or nothing out.
struct RelayAddressTests {
    /// The user leaves things out: the scheme follows from the host, the port is guessed for http only, and a path
    /// or a token is dropped.
    ///
    /// It runs once for each line of the table. `AppModel.connect` gives the typed text to `RelayAddress.typed` before
    /// it sends anything, and every later request to that relay is built on the result. `TroubleConnecting` uses the
    /// same call for its link "Test in Safari", so both always mean the same address.
    ///
    /// - Parameters:
    ///   - text: `String`, as typed, or pasted.
    ///   - expected: `String`, the base URL.
    @Test(arguments: [
        // No scheme typed: http on the hosts iOS lets an app reach without TLS, with the relay's port.
        ("my-mac.local", "http://my-mac.local:8000"),
        ("My-Mac.LOCAL", "http://my-mac.local:8000"),
        ("  my-mac.local \n", "http://my-mac.local:8000"),
        ("macmini", "http://macmini:8000"),
        ("localhost", "http://localhost:8000"),
        ("192.168.1.20", "http://192.168.1.20:8000"),
        ("192.168.1.20:8010", "http://192.168.1.20:8010"),
        ("my-mac.local:80", "http://my-mac.local"),
        ("[fe80::1]", "http://[fe80::1]:8000"),
        ("[::1]:8001", "http://[::1]:8001"),
        // Every other name: https, and no port is guessed.
        ("mac.tailnet.ts.net", "https://mac.tailnet.ts.net"),
        ("relay.example.com:8443", "https://relay.example.com:8443"),
        ("300.1.1.1", "https://300.1.1.1"),  // not an IP address: a name like any other
        // A scheme that was typed is kept. Plain http without a port is the relay's port.
        ("https://mac.tailnet.ts.net", "https://mac.tailnet.ts.net"),
        ("HTTPS://Mac.Tailnet.TS.net/", "https://mac.tailnet.ts.net"),
        ("https://mac.tailnet.ts.net:443", "https://mac.tailnet.ts.net"),
        ("https://my-mac.local", "https://my-mac.local"),
        ("http://mac.tailnet.ts.net", "http://mac.tailnet.ts.net:8000"),
        ("http://192.168.1.20:8000", "http://192.168.1.20:8000"),
        // A pasted practice link ends in "#t=<token>": only the address is kept.
        ("http://localhost:8000/#t=5f0c1e6a9b7d4c3e8a2f1b0c9d8e7f6a.9f86d081", "http://localhost:8000"),
        ("https://relay.example.com/practice?lang=fr#t=secret", "https://relay.example.com"),
        ("my-mac.local/web", "http://my-mac.local:8000"),
    ])
    func typedTextBecomesABaseURL(text: String, expected: String) {
        #expect(RelayAddress.typed(text)?.absoluteString == expected)
    }

    /// Refused typed and refused in a link: credentials, other schemes, impossible ports, malformed hosts.
    ///
    /// Each text is tried on both ways in: `typed` for what a person writes, `linked` for the `url` field of a link.
    /// Both begin in the private `parse`, and that is where these texts fail. In the app the first way ends in the
    /// notice `invalidAddress`, and on the second the whole link counts as none.
    ///
    /// - Parameter text: `String`.
    @Test(arguments: [
        "", "   ", "http://", "https:///path", "://my-mac.local",
        "user:password@my-mac.local", "http://user:password@my-mac.local:8000", "http://user@my-mac.local",
        "ftp://my-mac.local", "askrelay://pair?url=http://my-mac.local:8000", "file:///etc/hosts", "javascript://x",
        "my-mac.local:0", "my-mac.local:65536", "my-mac.local:123456", "my-mac.local:80a", "my-mac.local:",
        "my-mac.local:-1",
        "http://my-mac.local:8000:9000", "fe80::1", "[fe80::1", "[fe80::1]8000", "[]", "[zz::1]", "[1234]",
        "[fe80::1%en0]",
        "my mac.local", "my-mac..local", ".local", "my-mac.local.", "exa$mple.com", "caf\u{e9}.local",
        "mac\u{200b}.local",
        "http:/my-mac.local", "http:my-mac.local", "a\\b",
    ])
    func whatIsNotAnAddressIsRefused(text: String) {
        #expect(RelayAddress.typed(text) == nil)
        #expect(RelayAddress.linked(text) == nil)
    }

    /// DNS's own limits, 63 characters a label and 253 in all, and the underscore some machines have.
    ///
    /// `RelayAddress.typed` hands the name to `parse`, which cuts it at its dots and looks at each label. For both
    /// limits the test takes the longest name that is allowed and then adds one letter, so a limit that is wrong by one
    /// is found. No name is looked up here: that is left to the system when the first request goes out.
    @Test func aNameIsCheckedLabelByLabel() {
        let label = String(repeating: "a", count: 63)
        #expect(RelayAddress.typed(label + ".local") != nil)
        #expect(RelayAddress.typed(label + "a.local") == nil)
        // 253 characters: the longest name there is.
        let long = Array(repeating: label, count: 3).joined(separator: ".") + "." + String(repeating: "b", count: 61)
        #expect(long.count == 253 && RelayAddress.typed(long) != nil)
        #expect(RelayAddress.typed(long + "b") == nil)
        #expect(RelayAddress.typed("my_mac-2.local")?.absoluteString == "http://my_mac-2.local:8000")
    }

    /// A relay wrote it, so nothing is guessed: plain http without a port stays on port 80.
    ///
    /// `RelayLink.init` calls `RelayAddress.linked` for the `url` field of every pairing and account link, after
    /// `queryFields` has decoded it. On the Mac that field comes from `PUBLIC_URL`, and an iPad in Relay mode writes
    /// its own address into it. Only the spelling is tidied: small letters, no port that the scheme already implies,
    /// and nothing behind the address.
    ///
    /// - Parameters:
    ///   - text: `String`, the `url` field of a link.
    ///   - expected: `String`, the base URL.
    @Test(arguments: [
        ("http://Johns-Mac.local:8000", "http://johns-mac.local:8000"),
        ("http://192.168.1.5:8080", "http://192.168.1.5:8080"),
        ("https://mac.tailnet.ts.net", "https://mac.tailnet.ts.net"),
        ("https://mac.tailnet.ts.net:443/", "https://mac.tailnet.ts.net"),
        ("http://relay.example.com", "http://relay.example.com"),  // as written: no port is guessed for a link
        ("http://relay.example.com:80", "http://relay.example.com"),
        ("http://localhost:8000/#t=secret", "http://localhost:8000"),
    ])
    func aLinkedAddressIsTakenAsWritten(text: String, expected: String) {
        #expect(RelayAddress.linked(text)?.absoluteString == expected)
    }

    /// What is short for a user is incomplete in a link.
    ///
    /// `RelayAddress.typed` would take both texts and put `http://` in front. `linked` gives nil, and `RelayLink.init`
    /// then refuses the whole link, so `AppModel.handle` never gets as far as asking the user about it.
    @Test func aLinkedAddressMustSayItsScheme() {
        #expect(RelayAddress.linked("my-mac.local:8000") == nil)
        #expect(RelayAddress.linked("192.168.1.5") == nil)
    }

    /// In lower case, without the port, with the brackets of an IPv6 address; nil for a URL that is no relay's.
    ///
    /// The host is what a person sees of an address: in the question before a link to an unknown relay is opened, in
    /// the sentences about a relay that was not reached, and as the name of a relay that has sent none.
    /// `AppModel.handle`, `Notice` and `SignInState.host` show the whole address instead when `RelayAddress.host` gives
    /// nil.
    @Test func theHostIsWhatTheUserIsShown() throws {
        #expect(RelayAddress.host(of: try #require(URL(string: "http://my-mac.local:8000"))) == "my-mac.local")
        #expect(
            RelayAddress.host(of: try #require(URL(string: "https://MAC.Example.com/practice"))) == "mac.example.com")
        #expect(RelayAddress.host(of: try #require(URL(string: "http://[fe80::1]:8000"))) == "[fe80::1]")
        #expect(RelayAddress.host(of: try #require(URL(string: "askrelay://pair"))) == nil)
    }

    /// Case, a default port and an end slash make no second relay; another port, scheme or name does.
    ///
    /// `AppModel.relay` asks `RelayAddress.same` when an address comes in, typed or in a link, to find the relay this
    /// phone already knows. With a wrong no the relay would be in the list twice, and with a wrong yes two relays would
    /// be taken for one. The last part is about `RelayAddress.page`, which must build the same address from a stored
    /// one with and without a slash at its end.
    @Test func theSameRelayIsRecognisedHoweverItWasStored() throws {
        /// Makes a URL.
        ///
        /// Every comparison of the test makes its two addresses with it. A text that is no URL ends the test at once,
        /// so a typing mistake here cannot pass for two relays that differ.
        ///
        /// - Parameter text: `String`.
        /// - Returns: `URL`.
        /// - Throws: when the text is none, which fails the test.
        func url(_ text: String) throws -> URL { try #require(URL(string: text)) }
        // A relay paired by the first version of the app was stored as the link spelled it.
        #expect(RelayAddress.same(try url("http://Johns-Mac.local:8000"), try url("http://johns-mac.local:8000")))
        #expect(RelayAddress.same(try url("https://mac.tailnet.ts.net/"), try url("https://mac.tailnet.ts.net")))
        #expect(RelayAddress.same(try url("https://mac.tailnet.ts.net:443"), try url("https://mac.tailnet.ts.net")))
        #expect(RelayAddress.same(try url("http://192.168.1.5:8080"), try url("http://192.168.1.5:8080")))
        #expect(!RelayAddress.same(try url("http://my-mac.local:8000"), try url("http://my-mac.local:8001")))
        #expect(!RelayAddress.same(try url("http://my-mac.local:8000"), try url("https://my-mac.local:8000")))
        #expect(!RelayAddress.same(try url("http://my-mac.local:8000"), try url("http://my-mac2.local:8000")))
        #expect(!RelayAddress.same(try url("http://relay.example.com"), try url("http://relay.example.com:8000")))
        #expect(RelayAddress.same(try url("ftp://a"), try url("ftp://a")))
        #expect(!RelayAddress.same(try url("ftp://a"), try url("ftp://b")))
        // Stored with a slash at the end or without: the same page of it.
        for stored in ["https://mac.tailnet.ts.net/", "https://mac.tailnet.ts.net"] {
            let page = RelayAddress.page("/healthz", of: try url(stored))
            #expect(page?.absoluteString == "https://mac.tailnet.ts.net/healthz")
        }
    }
}

/// `RelayLink`: every askrelay:// link a relay hands out, whole or not at all.
struct RelayLinkTests {
    private let token = Samples.token
    private let appCode = "ir3Lzl4b4s-tlMirvq_-Ra6WP-qEoM-ve0f87gmcKl8"
    private let state = "Zm9vYmFyLXN0YXRlLTAxMjM0NTY3ODktYWJjZGVmZ2g"

    /// Reads a text as the app reads a link it was opened with.
    ///
    /// All tests of this suite go through it. In the app the same `RelayLink.init` is called by `AppModel.handle`, with
    /// the URL iOS has opened the app with, and by `PageSignIn.reply`, with the address the web sheet came back to.
    ///
    /// - Parameter text: `String`.
    /// - Returns: `RelayLink?`, nil when a field is missing or malformed.
    private func link(_ text: String) -> RelayLink? {
        URL(string: text).flatMap(RelayLink.init)
    }

    /// Makes the URL an expectation names.
    ///
    /// The tests put it on the right side of a comparison, for the address that must come out of a link. It does not
    /// throw, so it can stand in the middle of an expression; `RelayAddressTests` has one that does. It tidies nothing:
    /// what is written in the test is what `RelayAddress.linked` has to give.
    ///
    /// - Parameter text: `String`.
    /// - Returns: `URL`, `/` for a text that is none: the expectation then fails.
    private func url(_ text: String) -> URL {
        URL(string: text) ?? URL(fileURLWithPath: "/")
    }

    // MARK: pair

    /// `app.pair` percent-encodes every field.
    ///
    /// On the Mac `app.pair` prints such a link, as text and as a QR code for the Camera app of the phone.
    /// `RelayLink.init` takes the fields apart with `queryFields`, reads the address with `RelayAddress.linked` and
    /// checks the name with `SignInRules.name`. After that `AppModel.handle` looks for the relay by `relayURL`. When
    /// the phone does not know it, the user is asked first; then the relay is saved with this name and this token.
    @Test func thePairingLinkOfTheMacRelay() {
        let parsed = link(
            "askrelay://pair?url=http%3A//johns-mac.local%3A8000&token=\(token)&name=John%27s%20Mac%20mini&kind=mac")
        #expect(
            parsed == .pair(url: url("http://johns-mac.local:8000"), token: token, name: "John's Mac mini", kind: "mac")
        )
        #expect(parsed?.relayURL == url("http://johns-mac.local:8000"))
    }

    /// Made by URLComponents, which leaves ":" and "/" as they are in a query.
    ///
    /// On the iPad `RelayHost.pairingLink` builds it, and `RelayModeView` shows it as a QR code. Its token is the one
    /// `RelayHost` has made on its first use: 64 hexadecimal digits, without the dot that a token of the Mac relay has.
    /// The accent in the name shows that what one device has encoded comes out right on the other.
    @Test func thePairingLinkOfRelayMode() {
        let ipadToken = String(repeating: "0f", count: 32)
        let parsed = link(
            "askrelay://pair?url=http://192.168.1.5:8080&token=\(ipadToken)&name=iPad%20de%20L%C3%A9a&kind=ipad")
        #expect(
            parsed == .pair(url: url("http://192.168.1.5:8080"), token: ipadToken, name: "iPad de Léa", kind: "ipad"))
    }

    /// The two fields that may be missing. The case of the link and the order of its fields do not matter.
    ///
    /// `RelayLink.init` fills the two in by itself: the host of the address becomes the name, and the kind is "mac".
    /// The kind matters later, because `AppModel.practicePageURL` only gives a page for a Mac and `sendLabel` names the
    /// device. The second link is written in capitals and in another order on purpose.
    @Test func aPairingLinkWithoutNameOrKindGetsTheHostAndMac() {
        #expect(
            link("askrelay://pair?url=https://Mac.Tailnet.ts.net&token=\(token)")
                == .pair(url: url("https://mac.tailnet.ts.net"), token: token, name: "mac.tailnet.ts.net", kind: "mac"))
        #expect(
            link("ASKRELAY://PAIR/?token=\(token)&kind=iphone&url=http://10.0.0.7:8000")
                == .pair(url: url("http://10.0.0.7:8000"), token: token, name: "10.0.0.7", kind: "iphone"))
    }

    /// One wrong field is enough: a link is never half accepted.
    ///
    /// It runs once for each link of the list, after `TOKEN` has been replaced by a token that is good. In the app
    /// `AppModel.handle` shows the notice `invalidLink` for such a link, and neither a question nor a request follows.
    /// Anybody can make a link and print it as a QR code, so nothing in it is taken on trust.
    ///
    /// - Parameter text: `String`, the link, with `TOKEN` where a good token goes.
    @Test(arguments: [
        "askrelay://pair",
        "askrelay://pair?token=TOKEN",  // no relay
        "askrelay://pair?url=http://my-mac.local:8000",  // no token
        "askrelay://pair?url=my-mac.local:8000&token=TOKEN",  // the relay's address must say http or https
        "askrelay://pair?url=ftp://my-mac.local&token=TOKEN",
        "askrelay://pair?url=http://user:pw@my-mac.local:8000&token=TOKEN",
        "askrelay://pair?url=http://my-mac.local:8000&token=0123456789abcdef0123456789abcde",  // 31 characters
        "askrelay://pair?url=http://my-mac.local:8000&token=0123456789abcdef%200123456789abcdef",  // a space inside
        "askrelay://pair?url=http://my-mac.local:8000&token=0123456789abcdef0123456789abcd%C3%A9f",
        "askrelay://pair?url=http://my-mac.local:8000&token=TOKEN&kind=windows",
        "askrelay://pair?url=http://my-mac.local:8000&token=TOKEN&kind=",
        "askrelay://pair?url=http://my-mac.local:8000&token=TOKEN&name=",
        "askrelay://pair?url=http://my-mac.local:8000&token=TOKEN&name=Mac%0Amini",  // a line break in the name
        "askrelay://pair?url=http://my-mac.local:8000&token=TOKEN&name=\(String(repeating: "x", count: 81))",
        "askrelay://pair?url=http://my-mac.local:8000&token=TOKEN&token=TOKEN",  // a field twice
        "askrelay://pair?url=http://my-mac.local:8000&token=\(String(repeating: "a", count: 513))",
        "askrelay:pair?url=http://my-mac.local:8000&token=TOKEN",
        "https://example.com/pair?url=http://my-mac.local:8000&token=TOKEN",
        "askrelay://unpair?url=http://my-mac.local:8000&token=TOKEN",
    ])
    func aPairingLinkThatIsNotWholeIsNoLink(text: String) {
        #expect(link(text.replacingOccurrences(of: "TOKEN", with: token)) == nil)
    }

    // MARK: account

    /// From `app.account invite`, `app.account reset`, and the QR of the web page's "Connect an iPhone".
    ///
    /// In the app each of the three goes its own way through `AppModel.open`: the invite leads to the form for a new
    /// account, the reset to the form for a new password, and the code is exchanged for a token at once. The email
    /// comes out in small letters, the form in which the relay keeps it. The last link has its fields in another order
    /// and a slash at the end of the address.
    @Test func theAccountLinks() {
        let relay = url("http://mac.local:8000")
        #expect(
            link("askrelay://account?url=http%3A%2F%2Fmac.local%3A8000&invite=ABCDE-FGHJK")
                == .invite(url: relay, code: "ABCDE-FGHJK"))
        #expect(
            link("askrelay://account?url=http%3A%2F%2Fmac.local%3A8000&reset=QRSTV-WXYZ0&email=Ada%40Example.com")
                == .reset(url: relay, code: "QRSTV-WXYZ0", email: "ada@example.com"))
        #expect(
            link("askrelay://account?url=http%3A%2F%2Fmac.local%3A8000&code=\(appCode)")
                == .appCode(url: relay, code: appCode))
        #expect(
            link("askrelay://account?code=\(appCode)&url=https://relay.example.com/")?.relayURL
                == url("https://relay.example.com"))
    }

    /// A link a relay really sent, not one written for a test.
    ///
    /// `Samples.appCodeForQR` is a reply of `POST /v1/me/app-code` as the Python relay has sent it. `Wire.decoder`
    /// reads it into an `AppCode`, and its `link` goes through `RelayLink.init`. The code in the link must be the one
    /// that stands beside it in the reply. So both ends are tied together: what `app_code` writes on the relay is what
    /// the iPhone can read.
    @Test func theLinkOfTheAppCodeSampleParses() throws {
        let sample = try Wire.decoder.decode(AppCode.self, from: Data(Samples.appCodeForQR.utf8))
        #expect(link(try #require(sample.link)) == .appCode(url: url("http://my-mac.local:8000"), code: sample.code))
    }

    /// One relay, one task, and all it needs: two tasks in a link are as wrong as none.
    ///
    /// It runs once for each link of the list, after `APPCODE` has been replaced by a code that is good.
    /// `RelayLink.init` checks the length and the letters of every code before anything is shown or sent. What it
    /// refuses never reaches `AppModel.open`: the user reads that the link is not valid, and that is all.
    ///
    /// - Parameter text: `String`, the link, with `APPCODE` where a good code goes.
    @Test(arguments: [
        "askrelay://account",
        "askrelay://account?url=http://mac.local:8000",  // nothing to do there
        "askrelay://account?invite=ABCDE-FGHJK",  // no relay
        "askrelay://account?url=mac.local&invite=ABCDE-FGHJK",
        "askrelay://account?url=http://mac.local:8000&invite=ABCDE-FGHJK&code=APPCODE",  // exactly one of the three
        "askrelay://account?url=http://mac.local:8000&invite=ABCDE-FGHJK&reset=QRSTV-WXYZ0&email=ada@example.com",
        "askrelay://account?url=http://mac.local:8000&reset=QRSTV-WXYZ0&email=ada@example.com&code=APPCODE",
        "askrelay://account?url=http://mac.local:8000&reset=QRSTV-WXYZ0",  // a reset names its account
        "askrelay://account?url=http://mac.local:8000&reset=QRSTV-WXYZ0&email=ada",
        "askrelay://account?url=http://mac.local:8000&reset=QRSTV-WXYZ0&email=",
        "askrelay://account?url=http://mac.local:8000&invite=",
        "askrelay://account?url=http://mac.local:8000&invite=ABC",  // too short
        "askrelay://account?url=http://mac.local:8000&invite=ABCDE%20FGHJK",
        "askrelay://account?url=http://mac.local:8000&invite=%3Cscript%3E",
        "askrelay://account?url=http://mac.local:8000&invite=\(String(repeating: "A", count: 33))",
        "askrelay://account?url=http://mac.local:8000&code=tooshort",
        "askrelay://account?url=http://mac.local:8000&code=\(String(repeating: "a", count: 129))",
        "askrelay://account?url=http://mac.local:8000&code=APPCODE&code=APPCODE",
    ])
    func anAccountLinkThatIsNotWholeIsNoLink(text: String) {
        #expect(link(text.replacingOccurrences(of: "APPCODE", with: appCode)) == nil)
    }

    // MARK: auth

    /// Neither form names a relay: both answer the one whose page the sheet showed.
    ///
    /// After a sign-in on the relay's page the web sheet closes with the first of these addresses. `PageSignIn.reply`
    /// reads it and compares its `state` with the one of the attempt that opened the sheet. `relayURL` must be nil for
    /// both, because `AppModel.handle` stops there: such a link does nothing when it is opened from anywhere else.
    @Test func theWebSheetComingBack() {
        #expect(link("askrelay://auth?code=\(appCode)&state=\(state)") == .authCode(code: appCode, state: state))
        #expect(link("askrelay://auth?done=1") == .authDone)
        #expect(
            link("askrelay://auth?done=1")?.relayURL == nil
                && link("askrelay://auth?code=\(appCode)&state=\(state)")?.relayURL == nil)
    }

    /// Above all a code without its `state`, which could come from anywhere.
    ///
    /// It runs once for each address of the list, after `APPCODE` and `STATE` have been replaced by good values.
    /// `PageSignIn.reply` answers `invalid` to all of them, and `signInOnPage` then ends with an error and sends no
    /// code to the relay. The app has made the `state` up for this one attempt, so it is the proof that the answer
    /// belongs to it.
    ///
    /// - Parameter text: `String`, the link, with `APPCODE` and `STATE` where good values go.
    @Test(arguments: [
        "askrelay://auth",
        "askrelay://auth?code=APPCODE",  // no state: it could be anybody's redirect
        "askrelay://auth?state=STATE",
        "askrelay://auth?code=APPCODE&state=short",
        "askrelay://auth?code=short&state=STATE",
        "askrelay://auth?code=APPCODE&state=STATE&done=1",
        "askrelay://auth?done=0",
        "askrelay://auth?done=true",
        "askrelay://auth?done=1&code=APPCODE",
        "askrelay://auth?code=APPCODE&state=STATE&state=STATE",
    ])
    func aSheetReplyThatIsNotWholeIsNoLink(text: String) {
        #expect(
            link(text.replacingOccurrences(of: "APPCODE", with: appCode).replacingOccurrences(of: "STATE", with: state))
                == nil)
    }
}

/// `queryFields` and `formEncoded`: reading and writing `name=value&…`.
struct QueryTests {
    /// Only what is between the first `?` and the `#`, and only the first `=` of a pair splits it.
    ///
    /// `queryFields` takes a text and gives a dictionary, and touches nothing else. `RelayLink.init` reads every link
    /// with it, and `GoogleSignIn.reply` the address where Google's page has ended. The cases go from no query at all
    /// to an address inside a field, which is what every pairing link carries.
    @Test func fieldsAreSplitAndDecoded() {
        #expect(queryFields(of: "askrelay://auth") == [:])
        #expect(queryFields(of: "askrelay://auth?") == [:])
        #expect(queryFields(of: "x://y?a=1&b=two") == ["a": "1", "b": "two"])
        #expect(queryFields(of: "x://y?a=&b") == ["a": "", "b": ""])
        #expect(queryFields(of: "x://y?a=b=c") == ["a": "b=c"])
        #expect(queryFields(of: "x://y?&&a=1&") == ["a": "1"])
        #expect(queryFields(of: "x://y?a=1#b=2") == ["a": "1"])
        #expect(
            queryFields(of: "x://y?name=iPad%20de%20L%C3%A9a&n%61me2=%26%3D%23") == [
                "name": "iPad de Léa", "name2": "&=#",
            ])
        #expect(queryFields(of: "x://y?a=1+2") == ["a": "1+2"])  // "+" is a plus: no relay writes a space that way
        #expect(queryFields(of: "x://y?u=http://h:1/p?q=1") == ["u": "http://h:1/p?q=1"])
    }

    /// One bad pair makes the whole query nil: nobody has to guess which value was meant.
    ///
    /// `RelayLink.init` and `GoogleSignIn.reply` both give up when `queryFields` gives nil, so one bad pair spoils the
    /// whole answer. The second line hides the repeated name behind percent-encoding and shows that names are compared
    /// after they have been decoded.
    @Test func aQueryThatIsNotCleanIsNoQuery() {
        #expect(queryFields(of: "x://y?a=1&a=2") == nil)
        #expect(queryFields(of: "x://y?a=1&%61=2") == nil)  // the same name, spelled another way
        #expect(queryFields(of: "x://y?a=%ZZ") == nil)
        #expect(queryFields(of: "x://y?a=%E9") == nil)  // not UTF-8
        #expect(queryFields(of: "x://y?=1") == nil)
    }

    /// Everything else is percent-encoded, "+" too, so `queryFields` reads the same fields back.
    ///
    /// `formEncoded` writes the query of `RelayClient.search`, the two requests of a sign-in with Google, and the
    /// address of the relay's own sign-in page. First the results are compared with texts written by hand. Then
    /// difficult values go through `formEncoded` and `queryFields` one after the other and must come back unchanged.
    @Test func formEncodingLeavesOnlyUnreservedCharacters() {
        #expect(formEncoded([]) == "")
        #expect(formEncoded([("q", "C++ & café?"), ("k", "5")]) == "q=C%2B%2B%20%26%20caf%C3%A9%3F&k=5")
        #expect(
            formEncoded([("a b", "AZaz09-._~"), ("redirect_uri", "com.example:/cb?x=1#y")])
                == "a%20b=AZaz09-._~&redirect_uri=com.example%3A%2Fcb%3Fx%3D1%23y")
        let fields = [("name", "Léa & Tom = 100% + \"x\""), ("empty", ""), ("url", "http://mac.local:8000/#t=1")]
        #expect(queryFields(of: "x://y?" + formEncoded(fields)) == Dictionary(uniqueKeysWithValues: fields))
    }
}
