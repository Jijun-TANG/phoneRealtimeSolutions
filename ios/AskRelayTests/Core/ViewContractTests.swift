//  ViewContractTests.swift — every expression the screens use on Core, spelled the way a screen
//  spells it. The screens (ios/AskRelay/Views, AskRelayApp.swift) are compiled by Xcode only; this
//  file is compiled on Linux too, so a Core member that is renamed, moved or given another type
//  stops compiling here first.
//
//  THE VIEW RULE: a screen uses a Core member only in a form this file contains. A screen that
//  needs another form adds it here first and runs `swift test`.
//  - a call without `await` here is synchronous on the main actor: no `await` in the view either;
//  - a call whose result is dropped here is `@discardableResult`: a Button action can just call it;
//  - a binding is spelled as its key path: `$model.settings.haptics` needs exactly `\.settings.haptics`;
//  - no screen switches over a Core enum, except the root view over `model.route` and `AskCard`
//    over `item.phase` (both below, without `default`). Everything else is a Bool, a String or `==`.

import Foundation
import Observation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// One test per screen, its use of Core written out: that it compiles is most of the proof.
@MainActor
struct ViewContractTests {
    let bench = Bench()

    // What SwiftUI asks of the values it is handed.

    /// Compiles for a `ForEach(_:)` and a `.sheet(item:)`.
    ///
    /// Its body is empty, and nothing happens when it runs. The compiler refuses a type that does not fit, and that is
    /// the whole check. `theConformancesSwiftUINeeds` calls it for each type that a screen puts into a list or a sheet.
    /// `AskItem` is needed for both: the cards of answer mode and the sheet of Try again.
    ///
    /// - Parameter _: `T.Type`, a type some screen hands over.
    private func identifiable<T: Identifiable>(_: T.Type) {}
    /// Compiles for a `navigationDestination(for:)`, a `NavigationLink(value:)`, a Picker tag, a
    /// `ForEach(id: \.self)`.
    ///
    /// It works like `identifiable`: the demand on the type is met when the file compiles, and the call does nothing.
    /// The types are those SwiftUI keeps as a value, such as the tab that is chosen, the session a row of the history
    /// leads to, or the search hit that opens a review.
    ///
    /// - Parameter _: `T.Type`, a type some screen hands over.
    private func hashable<T: Hashable>(_: T.Type) {}
    /// Compiles for an `.onChange(of:)`, a `.task(id:)`, a `.sensoryFeedback(trigger:)`, an `.animation(value:)`.
    ///
    /// SwiftUI compares the old value with the new one and acts only when they differ, so these types need `==`.
    /// `RootView` watches the notice in this way, to have VoiceOver read it. `SignInView` does it with the address of
    /// the relay, to ask another one what it offers. Nothing is compared here: the call has done its work when it
    /// compiles.
    ///
    /// - Parameter _: `T.Type`, a type some screen hands over.
    private func equatable<T: Equatable>(_: T.Type) {}
    /// Compiles for a `@Bindable var model: AppModel` and a `@State private var model`.
    ///
    /// `AppModel` is the only type it is called for, because all screens share this one object. A class that can be
    /// observed is what `@Bindable` asks for: a switch in Settings then writes straight into the model, and each view
    /// that has read the value is drawn again. `RelayModeContractTests` has the same helper for the screen of Relay
    /// mode.
    ///
    /// - Parameter _: `T.Type`, the app model.
    private func bindable<T: AnyObject & Observable>(_: T.Type) {}

    /// Every screen: each Core type that is handed to SwiftUI, with the conformance this needs.
    ///
    /// The helpers `bindable`, `identifiable`, `hashable` and `equatable` do nothing at run time, so the test has
    /// passed as soon as it compiles. If a type of Core loses one of these abilities, the tests of the Swift package
    /// stop here, on Linux too. Without this test the mistake would only show where the views themselves are compiled.
    /// The notes beside the lines say what in SwiftUI needs them.
    @Test func theConformancesSwiftUINeeds() {
        bindable(AppModel.self)

        identifiable(RelayProfile.self)
        identifiable(AskItem.self)
        identifiable(Question.self)
        identifiable(SessionSummary.self)
        identifiable(PastAsk.self)
        identifiable(SearchHit.self)
        identifiable(Passkey.self)

        hashable(MainTab.self)  // TabView(selection:), Tab(value:)
        hashable(SignInMode.self)  // the segmented control of the sign-in screen
        hashable(ExplanationLanguage.self)
        hashable(RelayProfile.self)
        hashable(UUID.self)  // NavigationLink(value: session.id) + navigationDestination(for: UUID.self)
        hashable(SearchHit.self)  // NavigationLink(value: hit) + navigationDestination(for: SearchHit.self)
        hashable(Question.self)
        hashable(Choice.self)  // ForEach(question.choices, id: \.self)
        hashable(SessionSummary.self)

        equatable(AppModel.Route.self)
        equatable(AppModel.RelayStatus.self)
        equatable(Notice.self)
        equatable(SignInError.self)
        equatable(SignInState.self)
        equatable(PendingLink.self)
        equatable(CaptureFlow.Phase.self)
        equatable(AskItem.self)
        equatable(AskItem.Phase.self)
        equatable(HistoryState.self)
        equatable(AppSettings.self)
        equatable(Account.self)
        equatable(URL?.self)  // .task(id: model.signIn?.relayURL)
        equatable(Int.self)  // .sensoryFeedback(trigger: model.capture.shots)
    }

    /// `SettingsView` and `LLMSettingsView`: the settings a control changes directly.
    ///
    /// `$model.…` in a Toggle or a Picker: `@Bindable` needs a writable key path of exactly this type.
    ///
    /// Each line asks the compiler for the key path of one control, and only the fixed lists at the end are looked at
    /// when the test runs. When a control writes through such a path, `AppModel.settings` changes and its `didSet`
    /// stores all settings at once. The subject and the instruction are only read here: `LLMSettingsView` hands them
    /// over with `setSubject` and `setInstruction` when the typing has ended, because a new subject costs a new
    /// session.
    @Test func theBindings() {
        let _: ReferenceWritableKeyPath<AppModel, Bool> = \.settings.confirmBeforeSending
        let _: ReferenceWritableKeyPath<AppModel, Bool> = \.settings.haptics
        let _: ReferenceWritableKeyPath<AppModel, Bool> = \.settings.speakAnswers
        let _: ReferenceWritableKeyPath<AppModel, Int> = \.settings.deadline
        let _: ReferenceWritableKeyPath<AppModel, Int> = \.settings.maxLongEdge
        let _: ReferenceWritableKeyPath<AppModel, ExplanationLanguage> = \.settings.explanationLanguage
        // The subject and the instruction are NOT bindings: a text field would commit at every key.
        // They are read, edited in a view-local draft, and committed with setSubject / setInstruction.
        let _: KeyPath<AppModel, String> = \.settings.subject
        let _: KeyPath<AppModel, String> = \.settings.instruction
        let sizes: [Int] = AppSettings.photoSizes
        let languages: [ExplanationLanguage] = ExplanationLanguage.allCases
        let labels: [String] = languages.map(\.label)
        let limits: [Int] = [AppSettings.subjectLimit, AppSettings.instructionLimit]
        #expect(sizes.count == 3 && labels.first == "Same as the question" && limits == [200, 500])
    }

    // MARK: AskRelayApp.swift — the root view

    /// `RootView`: the switch over the route, a link and its question, the scene becoming active. And
    /// `NoticeBanner`, which every screen shares.
    ///
    /// The model is made as `AskRelayApp` makes it, but over the scripted relay and the fakes of its `Bench`. The calls
    /// then follow in the order in which a user would cause them: a pairing link is opened and dismissed, opened again
    /// and accepted, and then the buttons of the banner. Most of them start a task that this test does not wait for,
    /// because it only has to show that each call exists in this form. The `switch` over `model.route` is there without
    /// a `default`, as in `RootView`: a new route does not compile until it has a screen.
    @Test func theRootView() {
        // @State private var model = AppModel(environment: .live())   (`live()` is in Platform/)
        let environment = AppEnvironment(
            transport: bench.transport, secrets: bench.secrets, defaults: bench.defaults,
            deviceLabel: "iPhone", speak: { _ in })
        let model = AppModel(environment: environment)

        // The one switch over a Core enum that a screen may write. No `default`.
        let screen: String
        switch model.route {
        case .relayMode: screen = "RelayModeView(model: model)"
        case .signIn: screen = "SignInView(model: model)"
        case .tabs: screen = "MainTabs(model: model)"
        case .welcome: screen = "WelcomeView(model: model)"
        }
        #expect(screen.hasPrefix("WelcomeView"))

        // .onOpenURL { model.handle(link: $0) }
        let url = URL(
            string:
                "askrelay://pair?url=http%3A%2F%2Fmac.local%3A8000&token=0123456789abcdef0123456789abcdef&name=Studio")!
        model.handle(link: url)

        // The question for a link to an unknown relay: .alert(…, isPresented:, presenting: model.pendingLink).
        let asking: Bool = model.pendingLink != nil
        if let pending = model.pendingLink {
            let _: String = pending.title  // .alert(model.pendingLink?.title ?? "", …)
            let title: String = pending.question
            let host: String = pending.host
            #expect(title.contains(host) && asking)
        }
        model.dismissPendingLink()  // Cancel
        model.handle(link: url)
        model.confirmPendingLink()  // Continue
        model.pause()

        // The banner. No switch over Notice: its words come from `text`.
        if let notice = model.notice {
            let text: String = notice.text
            let help: String? = notice.help  // the second paragraph: "Test: open … in Safari"
            let testInSafari: URL? = notice.testURL  // Link("Test in Safari", destination:)
            let openSettings: Bool = notice.offersSettings  // UIApplication.openSettingsURLString
            _ = (text, help, testInSafari, openSettings)
        }
        let retry: Bool = model.canRetryContact
        let connecting: Bool = model.isConnecting  // a spinner next to Continue
        model.retryContact()  // Retry
        model.dismissNotice()  // the banner's close button
        _ = (retry, connecting)

        // .onChange(of: scenePhase) { _, phase in if phase == .active { model.sceneBecameActive() } }
        model.sceneBecameActive()

        // .onChange(of: model.notice) { _, notice in … }: VoiceOver reads the banner aloud
        let _: Notice? = model.notice
        let _: AppModel.Route = model.route
    }

    // MARK: WelcomeView, and the pieces it shares with RelaysView and SettingsView (Views/Shared)

    /// `WelcomeView`, with `RelayAddressForm`, `TroubleConnecting` and `RelayModeSection`.
    ///
    /// It calls what the parts of the screen call: Continue, the link "Test in Safari", the button that makes this
    /// device a relay, and the one that asks the model without a relay. `connect` starts a first contact in a task of
    /// its own. `answerDirectly` gives it up before that task has had its turn, so that contact sends nothing.
    /// `cancelSignIn` comes last: no button calls it here today, but it is allowed while the relay has not answered
    /// yet. The one value that is checked is the address for Safari, which `TroubleConnecting` puts together in the
    /// same two steps.
    @Test func theWelcomeScreen() {
        let model = bench.model()
        let address = "my-mac.local"
        model.connect(to: address)  // Continue
        // "Trouble connecting?": Link("Test in Safari", destination:)
        let test: URL? = RelayAddress.typed(address).flatMap { RelayAddress.page("/healthz", of: $0) }
        #expect(test?.absoluteString == "http://my-mac.local:8000/healthz")
        let _: Bool = model.isConnecting
        model.role = .relay  // "Use this device as a relay"
        model.role = .scanner
        model.answerDirectly(true)  // "Ask without a relay"
        model.pause()
        model.cancelSignIn()  // no button here today: allowed while the relay has not answered yet
    }

    // MARK: SignInView

    /// `SignInView`: what the relay offers, the three forms, the Apple button and the web sign-in sheet.
    ///
    /// The state of the sign-in is put into the model by hand, and the scripted relay knows no account route, so
    /// `signInAppeared` finds a relay without accounts. Then come the values the screen reads, the calls of its
    /// buttons, and Cancel at the end. The model allows one attempt at a time, so most of these calls come back without
    /// having done anything. That does not matter here: it counts that they compile in this form, without an `await`.
    /// The closures for the web sheet throw `CancellationError`, as `openWebSheet` does when the user closes the sheet.
    @Test func theSignInScreen() async {
        let model = bench.model()
        model.signIn = SignInState(relayURL: Bench.mac, name: "Studio", kind: "mac")

        // .task(id: model.signIn?.relayURL) { await model.signInAppeared().value }
        let _: URL? = model.signIn?.relayURL
        await model.signInAppeared().value

        if let state = model.signIn {
            let _: String = state.name
            let _: String = state.host
            let _: String = state.kind
            let _: Bool = state.config != nil  // the form waits until the relay has said what it offers
            let _: Bool = state.isLoading  // the relay is being asked what it offers
            let _: Bool = state.isBusy  // a sign-in is on its way: disable the buttons
            let _: Bool = state.pairingOnly
            let _: String? = state.pairingNote
            let _: Bool = state.isPlainHTTP
            let _: String? = state.httpWarning
            let _: Bool = state.offersEmail
            let _: Bool = state.offersPasskey
            let _: String? = state.passkeyNote
            let _: Bool = state.offersApple
            let _: Bool = state.offersGoogle
            let _: String? = state.missingProvidersNote  // under "Why is there no Apple or Google button?"
            let _: Bool = state.offersOnline  // the button to the relay's page, for everyone
            let _: Bool = state.needsInvite  // whether Create account has a field for the code
            let _: String? = state.error?.text
            // What a link filled in: copied once into the screen's own @State fields.
            let _: SignInMode = state.mode
            let _: String = state.email
            let _: String = state.inviteCode
            let _: String = state.resetCode
        }
        // .onChange(of: prefill) { fill() }: the mode and the fields above, when another link changes them
        let _: SignInMode? = model.signIn?.mode
        let modes: [SignInMode] = [.signIn, .createAccount, .resetPassword]
        #expect(modes == SignInMode.allCases)
        // "Retry" when the relay could not be asked: the same call as the task.
        model.signInAppeared()

        let name = "Ada"
        let email = "ada@example.com"
        let password = "correct horse"
        let code = "ABCDE-12345"
        model.signInWithEmail(email, password: password)
        model.signUp(name: name, email: email, password: password, inviteCode: code)
        model.resetPassword(email: email, code: code, newPassword: password)

        // SignInWithAppleButton: request.nonce = model.signIn?.challenge?.hash
        // .disabled(model.signIn?.challenge == nil)
        let _: String? = model.signIn?.challenge?.hash
        let _: Bool = model.signIn?.challenge == nil
        model.signInWithApple(identityToken: "token", name: name)
        model.signInWithApple(identityToken: "token", name: name, inviteCode: code)  // from Create account
        model.appleSignInFailed(canceled: false)
        model.appleSignInFailed(canceled: true)

        // The web sign-in sheet: the closure wraps webAuthenticationSession.authenticate(using:callback:…)
        // and throws CancellationError when the user closes the sheet.
        model.signInWithGoogle { url, scheme in
            _ = (url as URL, scheme as String)
            throw CancellationError()
        }
        model.signInWithGoogle(inviteCode: code) { _, _ in throw CancellationError() }  // from Create account
        model.signInOnPage { _, _ in throw CancellationError() }

        // Cancel only for a relay this phone has not saved yet.
        if let url = model.signIn?.relayURL { let _: Bool = model.relay(at: url) == nil }
        // Cancel itself. ("Use another relay" leaves nothing: it opens RelaysView, see theRelaysScreen.)
        model.cancelSignIn()
    }

    // MARK: MainTabs

    /// `MainTabs`: the selected tab, which also tells the camera when to run.
    ///
    /// No model is needed, because the chosen tab belongs to the view: `MainTabs` keeps it as its own state, the test
    /// in a variable. `MainTabs` gives the comparison with the first tab to `AnswerView` as `isActive`. There it starts
    /// the camera and the warm-up calls, and stops them when another tab is chosen.
    @Test func theTabs() {
        // @State private var tab: MainTab = .answer ; Tab("Answer", systemImage: …, value: MainTab.answer) { … }
        var tab: MainTab = .answer
        tab = .history
        tab = .settings
        let isActive: Bool = tab == .answer
        #expect(!isActive)
    }

    // MARK: AnswerView

    /// `AnswerView` and its parts: `RelayStatusBar`, `CameraArea`, `AnswerControls`, `PhotoTaker`, and the cards'
    /// list.
    ///
    /// `Bench.signedIn` gives a phone whose relay answers, and `prepare` runs to its end, as it does when the screen
    /// appears. Then the test reads what the views read and calls what their buttons call. The photo is taken back
    /// before Send is called, so no ask goes out and the list of cards stays empty. What stands inside that loop is
    /// therefore only compiled, and that is enough for it.
    @Test func answerMode() async {
        let (model, _) = bench.signedIn()

        // .task(id: isActive) { … await model.prepare() }  /  deactivate() { model.pause() }
        await model.prepare()
        model.pause()

        // The top bar.
        if let relay = model.activeRelay {
            let _: String = relay.name
            let _: String = relay.kind  // "mac", "ipad", "iphone": its symbol
        }
        let _: Bool = model.status.isOnline
        let _: Bool = model.status == .offline
        let _: String = model.status.text
        let _: String = model.status.label  // accessibilityLabel of the status dot

        // The controls. `==` on the phase, never a switch.
        let _: Bool = model.capture.phase == .aiming
        let _: Bool = model.capture.phase == .capturing
        let _: Bool = model.capture.phase == .reviewing
        let _: [Data] = model.capture.pages
        let _: Data? = model.capture.pages.last  // the photo the review shows
        let _: Int = model.capture.pages.count  // "Page 2 of 4"
        let _: Int = CaptureFlow.maxPages
        let _: Bool = model.capture.canAddPage
        let _: Int = model.capture.shots  // .sensoryFeedback(trigger: model.capture.shots)
        let _: Bool = model.settings.haptics
        let _: Bool = model.settings.confirmBeforeSending  // off: one tap, "Photos are sent as soon as they are taken."
        let _: Int = model.settings.maxLongEdge  // the long edge of the JPEG the view makes
        let _: String = model.sendLabel  // what VoiceOver reads for the check mark: "Send to Mac"

        // The shutter, and a photo picked from the library: the same three calls.
        if model.shutter() {
            let jpeg: Data? = Data("jpeg".utf8)
            if let jpeg {
                model.photoTaken(jpeg)
            } else {
                let problem: CaptureFlow.Problem = .noFrame  // the camera had no picture yet
                model.photoFailed(problem)
                model.photoFailed(.unreadablePhoto)  // a library photo that could not be read
            }
        }
        model.addPage()
        model.reviewPages()  // back to the pages already taken
        model.retakePage()
        model.discardPages()
        model.sendPages()

        // The cards.
        for item in model.asks {
            let _: UUID = item.id
            // AskCard(model: model, item: item) { retrying = item.id }
            let _: String? = model.placeInLine(item.id)  // "Next in line", in place of the countdown
            let _: AskItem? = model.asks.first { $0.id == item.id }  // .sheet(item:), closed by nil
            // TryAgainSheet(words: item.words) { model.retry(item.id, words: $0) }
            model.retry(item.id, words: item.words)
            let _: Bool = item.photosMissing  // the line under the answer, with "Try again" and "Quit"
            let _: Bool = item.isResending
            let _: String = AskItem.photosMissingText
            model.resendPhotos(item.id)
            model.dropPhotos(item.id)
        }
        let _: [UUID] = model.queue  // .onChange(of: model.queue): VoiceOver says the place of the last one
        let _: Bool = model.asks.isEmpty
        // .sensoryFeedback(trigger:): the answers in time, the asks that failed.
        let _: Int = model.asks.filter { !$0.answers.isEmpty && !$0.late }.count
        let _: Int = model.asks.filter { $0.phase != .waiting && $0.phase != .answered && $0.phase != .done }.count
        if let notice = model.notice { let _: String = notice.text }
    }

    /// `AskCard`, `QuestionReview` and `CountdownView` (Views/Answer): what they read from an ask and a question.
    ///
    /// The question and the ask are made by hand, and neither a model nor a relay takes part. The `switch` over
    /// `item.phase` is the one of `AskCard`, word for word. It has no `default`, so a new phase in Core stops the build
    /// here and in the view until somebody has decided what the card shows then. The other lines read the same values
    /// as the views, each with the type it has there.
    @Test func theAnswerCards() {
        let question = Question(
            id: UUID(), index: 1, kind: "mcq", lang: "fr", questionText: "Capitale de l'Australie ?",
            choices: [Choice(label: "B", text: "Canberra", keyError: "")], answer: "B", answerText: "Canberra",
            accepted: [], explanation: "Depuis 1913.", confidence: 0.9)
        var item = AskItem(id: UUID(), startedAt: Date(), deadline: 10, jpegs: [Data()], prepMs: 3)
        item.answers = [QuickAnswer(index: 1, answer: "B", confidence: 0.9)]
        item.questions = [question]

        // AskCard's own switch, verbatim: every phase, no `default`.
        switch item.phase {
        case .waiting:
            let _: Date = item.startedAt  // CountdownView(startedAt: item.startedAt, deadline: item.deadline)
            let _: Int = item.deadline
        case .failed(let message):
            let _: String = message
            let _: Bool = !item.jpegs.isEmpty  // "Try again"
        case .answered, .done:
            break
        }
        let _: Bool = item.phase == .answered && item.questions.isEmpty  // "Writing the review…"
        let _: Bool = item.phase == .done || item.phase == .answered
        let _: [Question] = item.questions  // ForEach(item.questions) { QuestionReview(question: $0) }
        let _: [String] = item.issues  // ForEach(item.issues, id: \.self)
        let _: String = item.answers.map(\.answer).joined(separator: " · ")
        let _: Int? = item.clientMs
        let _: Int? = item.ttfaMs
        let _: Bool = item.late
        let _: Bool = item.timedOut
        let _: String = item.model.map { " · \($0)" } ?? ""

        // QuestionReview
        let _: Int = question.index
        let _: String = question.questionText
        let _: Bool = question.kind == "mcq"
        for choice in question.choices {
            let _: Bool = choice.label == question.answer
            let _: String = choice.text
            let _: Bool = choice.keyError.isEmpty
        }
        let _: Bool = question.answerText.isEmpty
        let _: Bool = question.explanation.isEmpty
        let _: Bool = question.confidence < 0.6
    }

    // MARK: HistoryView, SessionDetailView

    /// `HistoryView`, `SearchHitView`, `SessionDetailView` and `QuestionPhoto`: sessions, search, one session, photos.
    ///
    /// The list is loaded twice in a row, as happens when somebody pulls it down while it is still loading:
    /// `reloadHistory` cancels the first load, and the second one counts. The scripted relay has no history routes and
    /// answers 404, which the model takes for a relay that keeps none. So the loops over sessions and hits run over
    /// nothing, and their lines are there for the compiler.
    @Test func theHistoryScreens() async {
        let (model, _) = bench.signedIn()

        // Button("Try again") { model.reloadHistory() }
        // .task and .refreshable { await model.reloadHistory().value }
        model.reloadHistory()
        await model.reloadHistory().value

        let _: Bool = model.history.isLoading  // a spinner in place of the list
        let _: String? = model.history.message  // nothing yet, or why it failed; then "Try again"
        let _: Bool = model.history.isLoaded  // false: nothing has been loaded yet
        let _: Bool = model.history.failure != nil
        let _: Bool = model.history.currentSessionOnly  // the iPad relay: `current` instead of `sessions`
        if let current = model.history.current {
            let _: UUID = current.session.id  // NavigationLink(value: current.session.id)
            let _: Int = current.asks.count
        }

        for session in model.history.sessions {
            let _: UUID = session.id  // NavigationLink(value: session.id)
            let _: WireDate = session.startedAt  // Shown.date(session.startedAt)
            let _: Date = session.startedAt.date
            let _: String = session.subject ?? session.deviceLabel
            let _: Int = session.questions
            let _: Int = session.insideDeadline
            let _: Int = session.asks
            let _: Double? = session.p50TtfaMs  // the median time, in milliseconds
        }

        // .searchable(text: $query) + .task(id: query) { …; model.search(query) }
        let query = "capitale"
        model.search(query)
        let _: Bool = model.history.isSearching
        let _: String = model.history.query
        let _: String? = model.history.searchMessage  // no match, or why it failed
        let _: Bool = model.history.searchFailure != nil
        for hit in model.history.hits {
            let _: UUID = hit.id
            let _: String = hit.questionText
            let _: String = hit.answer
            let _: Date = hit.createdAt.date
            let _: String = hit.review.answerText
            let _: Question = hit.review  // QuestionReview(question: hit.review): a hit opens a review, not a session
            let _: Data? = await model.photo(for: hit.id)
        }

        // SessionDetailView(model: model, sessionID: id): .task(id:) { await model.loadSession(id).value }
        let id = UUID()
        model.loadSession(id)
        await model.loadSession(id).value
        if let detail = model.history.details[id] {
            let _: String? = detail.session.subject
            let _: String? = detail.session.deviceLabel
            let _: Date? = detail.session.startedAt?.date
            for ask in detail.asks {  // ForEach(detail.asks)
                let _: String = ask.status
                let _: Double? = ask.deadlineS
                let _: Int? = ask.ttfaMs
                let _: String? = ask.model
                let _: [String] = ask.issues
                let _: Date? = ask.createdAt?.date
                for question in ask.questions ?? [] {  // QuestionReview(question: question)
                    // The photo on demand (the first page of the ask): Data → UIImage(data:) → Image(uiImage:).
                    let _: Data? = await model.photo(for: question.id)
                }
            }
        } else if let failure = model.history.detailFailures[id] {
            let _: String = failure.text  // then "Try again": model.loadSession(id)
        }
    }

    // MARK: SettingsView, AccountView, RelaysView, LLMSettingsView

    /// `AccountView`, and the account's row in `SettingsView`.
    ///
    /// `refreshAccount` is called in the two ways the screens use: without waiting when Settings appears, and awaited
    /// on a pull to refresh. After the new name the test looks at `model.notice`, as `AccountView` does after a new
    /// password: nil means that the change went through. The calls at the end are not waited for. Only `signOut` is
    /// done when it returns, because this phone just forgets its token.
    @Test func theAccountScreen() async {
        let (model, _) = bench.signedIn()

        // SettingsView: .task { model.refreshAccount() }
        // AccountView: .refreshable { await model.refreshAccount().value }
        model.refreshAccount()
        await model.refreshAccount().value
        if let account = model.account {
            let _: String = account.name
            let _: String? = account.email
            let _: [String] = account.methods  // "password", "passkey", "apple", "google"
            let _: Bool = account.hasPassword  // deleting such an account asks for the password
            let _: String = SignInError.noPassword.text  // in place of the form, for an account without one
            let _: Date = account.createdAt.date
            for passkey in account.passkeys {  // ForEach(account.passkeys): read only
                let _: String = passkey.name
                let _: Date = passkey.createdAt.date
                let _: Date? = passkey.lastUsedAt?.date
            }
        }
        // Passkeys are added and removed on the relay's page: Link("Open the practice page", destination: url).
        if let url = model.practicePageURL { let _: URL = url }

        // A form: after the task, `model.notice == nil` means it went through.
        await model.rename(to: "Ada").value
        let done: Bool = model.notice == nil
        _ = done
        model.rename(to: "Ada")
        model.changePassword(current: "old password", new: "new password")
        model.signOutEverywhere()
        model.deleteAccount(currentPassword: "password")
        model.deleteAccount()  // an account without a password
        model.signOut()  // synchronous: this iPhone only
    }

    /// `RelaysView`, and the relay and About sections of `SettingsView`.
    ///
    /// `Bench.signedIn` has saved one relay, so the list has a row to read. After that the test does what the buttons
    /// do: it picks this relay and removes it, types the address of another one, asks for a new session and turns the
    /// device into a relay. Each call that needs a relay leaves that to a task and returns at once, because the action
    /// of a button cannot wait.
    @Test func theRelaysScreen() {
        let (model, _) = bench.signedIn()
        let _: String? = model.activeRelay?.name
        let _: String? = model.activeRelay?.baseURL.absoluteString  // also in About
        let _: String = model.status.text
        for relay in model.relays {  // ForEach(model.relays)
            let _: Bool = relay.id == model.activeRelay?.id
            let _: Bool = model.hasToken(relay)  // false: "Signed out" under its address
            let _: String = relay.baseURL.absoluteString
        }
        if let relay = model.relays.first {
            model.select(relay)
            model.pause()
            model.remove(relay)  // swipe to delete
        }
        model.connect(to: "192.168.1.20")  // "Add a relay"
        model.newSession()  // "Start a new session"
        model.pause()
        model.role = .relay  // "Use this device as a relay"
    }

    /// `DirectModeSection`, and what `SettingsView` and `RelayStatusBar` leave out while the mode is on.
    @Test func theDirectModeSection() {
        let model = bench.model()
        // Toggle(isOn: Binding(get: { model.isDirect }, set: { model.answerDirectly($0) })): not `$model.isDirect`,
        // which would leave the session of the relay open.
        model.answerDirectly(true)
        let _: Bool = model.isDirect
        model.modelSettingsChanged()  // .onChange(of: settings), .onChange(of: apiKey)
        model.pause()
    }

    /// `LLMSettingsView`, and the time limit in `SettingsView`.
    ///
    /// The two drafts are variables here and state of the view in `LLMSettingsView`: they are filled from the model
    /// once and handed back when the typing has ended. A blank at the end is cut off again, so this time nothing
    /// changes and no session would be lost. The provider and the models of each time limit are still unknown, because
    /// only `ensureSession` learns them when it opens a session.
    @Test func theLLMSettingsScreen() {
        let (model, _) = bench.signedIn()
        let _: String? = model.llmNote  // the banner: the demo model, or an iPad relay
        let _: Bool = model.isDemoModel
        let _: Bool = model.usesSubject  // .disabled(!model.usesSubject), the subject only
        let _: String = model.modelChoiceNote  // the footer of "Model (read only)"

        // @State drafts, filled from the model once, committed from .onSubmit and .onDisappear.
        var subject: String = model.settings.subject
        var instruction: String = model.settings.instruction
        subject += " "
        instruction += " "
        model.setSubject(subject)
        model.setInstruction(instruction)

        // Read only: the provider, and one row per time limit. Settings picks from the same list:
        // Picker("Time limit", selection: $model.settings.deadline) { ForEach(model.deadlines, id: \.self) … }
        let _: String? = model.provider
        for seconds in model.deadlines {  // ForEach(model.deadlines, id: \.self)
            let _: String = model.profiles[String(seconds)] ?? ""
        }
        let _: Bool = model.profiles.isEmpty
    }
}
