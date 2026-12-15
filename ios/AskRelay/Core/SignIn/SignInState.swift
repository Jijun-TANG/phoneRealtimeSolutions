//  SignInState.swift — what the sign-in screen shows: which of its three forms, what the relay
//  offers, and the sentences that explain what is missing.

import Foundation

/// The three forms of the sign-in screen.
enum SignInMode: Hashable, Sendable, CaseIterable {
    case signIn, createAccount, resetPassword
}

/// The relay being signed into, and what the sign-in screen shows about it.
struct SignInState: Equatable, Sendable {
    /// The relay's nonce for Sign in with Apple: the button sends `hash`, the relay gets `nonce` back.
    struct Challenge: Equatable, Sendable {
        let nonce: String
        let hash: String  // lower-case hex of SHA-256 over the nonce
        let fetchedAt: Date
    }

    var relayURL: URL
    var name: String
    var kind: String  // "mac" | "ipad" | "iphone"
    /// What the relay offers; nil until it has answered, and on a relay without accounts.
    var config: AuthConfig?
    /// The relay has no accounts (the iPad relay, an older Mac relay): its pairing QR code is the only way in.
    var pairingOnly = false
    var isLoading = false  // the relay is being asked what it offers
    var challenge: Challenge?
    var isBusy = false  // a sign-in is on its way: the buttons wait
    var error: SignInError?
    /// The form a link asked for, and what it filled in. The screen copies these into its own fields.
    var mode = SignInMode.signIn
    var email = ""
    var inviteCode = ""
    var resetCode = ""
    /// Apple gives the name once, at the first authorisation: kept until a sign-in succeeds.
    var appleName = ""

    /// The relay's host: its name on screen when it sent none.
    ///
    /// `reach` takes it as the name of a relay that has sent none, before the sign-in screen comes up. `finishSignIn`
    /// then saves the relay under that name.
    var host: String {
        RelayAddress.host(of: relayURL) ?? relayURL.absoluteString
    }

    /// Whether what is typed here crosses the network unencrypted.
    ///
    /// `offersPasskey`, `httpWarning` and `passkeyNote` go by it. When somebody types a local name without a scheme,
    /// `RelayAddress.typed` chooses http, so this is the usual case at home.
    var isPlainHTTP: Bool {
        relayURL.scheme?.lowercased() == "http"
    }

    /// Whether the form with email and password is shown.
    ///
    /// `SignInView` draws `emailSection` by it. Without that form `providerSection` shows the messages of a sign-in in
    /// its place.
    var offersEmail: Bool {
        config?.providers.contains("email") == true
    }

    /// Whether the passkey button is shown. A browser only allows passkeys on https: at an http address it is replaced
    /// by `passkeyNote`.
    ///
    /// `SignInView.passkeyRow` draws the button by it. The relay lists passkeys whatever its address is, so this is
    /// where the app looks at the address.
    var offersPasskey: Bool {
        config?.providers.contains("passkey") == true && !isPlainHTTP
    }

    /// Whether the relay's page signs people in with Google, Apple or a confirmed email. That is the way in for
    /// everyone: the forms here are for the accounts that were made on the relay itself.
    ///
    /// The relay lists `supabase` when it works with a Supabase project, a service that checks Google and Apple
    /// accounts and sends the mails. `SignInView` then puts `pageSection` first and keeps its own forms back until the
    /// user asks for them. `needsInvite`, `httpWarning` and `missingProvidersNote` change with it too.
    var offersOnline: Bool {
        config?.providers.contains("supabase") == true
    }

    /// Whether the form for a new account asks for an invite code.
    ///
    /// The relay confirms no email. Where its page does, it takes nobody here without a code, even if it is open to
    /// everyone there.
    ///
    /// `SignInView` shows the field for the code by it, and `AppModel.signUp` refuses an empty one before anything is
    /// sent. `email_signup` in the Python relay has the same rule and the last word.
    var needsInvite: Bool {
        config?.signup != "open" || offersOnline
    }

    /// Whether the button of Sign in with Apple is shown.
    ///
    /// `SignInView` draws Apple's button by it, and `refreshChallenge` asks for a nonce only where it is true. The
    /// relay lists Apple once `APPLE_BUNDLE_ID` is set on the Mac.
    var offersApple: Bool {
        config?.providers.contains("apple") == true
    }

    /// Whether the Google button is shown: the relay must also say with which client id.
    ///
    /// `SignInView` draws the button by it. `signInWithGoogle` then reads the client id from the same answer of the
    /// relay, and `GoogleSignIn` still looks at its form.
    var offersGoogle: Bool {
        config?.providers.contains("google") == true && config?.googleClientId != nil
    }

    /// Above the password field of a relay reached over plain http: what that means, and the ways around it.
    ///
    /// `SignInView.modeSection` shows it above the forms of the relay. It waits for `config`, so nobody reads it about
    /// a relay that has not answered yet.
    var httpWarning: String? {
        guard isPlainHTTP, config != nil else { return nil }
        let warning =
            "This relay is not encrypted (http): anyone on this Wi-Fi could read what you type here. "
            + "Use a password you use nowhere else, or type none: on the Mac's page choose Account › Connect an iPhone and scan the code."
        return offersApple || offersGoogle || offersOnline
            ? warning + " Signing in with Google or Apple also keeps your password off this network." : warning
    }

    /// In place of "Sign in with a passkey" at an http address.
    ///
    /// `SignInView.passkeyRow` writes it where the button would stand. `offersPasskey` is false then, so the user sees
    /// one of the two and never both.
    var passkeyNote: String? {
        guard isPlainHTTP, config?.providers.contains("passkey") == true else { return nil }
        return
            "Passkeys need an https:// address and this relay is at http://. Connect with the QR code from the Mac's page, "
            + "or with email and password. For one passkey on the Mac and the iPhone, give the relay an https address: guide, section 8."
    }

    /// Under the row "Why is there no Apple or Google button?", shown when one of them is missing and the relay's page
    /// has none either.
    ///
    /// `SignInView.whySection` puts it into a row that unfolds, and leaves the row out when it is nil. The two settings
    /// it names are the ones `auth_config` in the Python relay looks at when it lists the ways in.
    var missingProvidersNote: String? {
        guard config != nil, !offersOnline, !(offersApple && offersGoogle) else { return nil }
        return "Google sign-in is off on this relay until GOOGLE_CLIENT_ID is set on the Mac (guide, section 9). "
            + "Sign in with Apple is off until APPLE_BUNDLE_ID is set, and it only works in an app built with a paid "
            + "Apple Developer membership (guide, section 10)."
    }

    /// On a relay without accounts: how to get in.
    ///
    /// `SignInView.relaySection` shows it, and no form follows, because there is no `config`. `reach` or
    /// `loadSignInConfig` has set `pairingOnly` when the relay refused to say how one signs in. Once the code is
    /// scanned, the link goes to `AppModel.handle`, and the phone has its token without any form.
    var pairingNote: String? {
        pairingOnly
            ? "This relay has no accounts. Pair with its QR code: point the iPhone's Camera app at the code the relay shows."
            : nil
    }
}
