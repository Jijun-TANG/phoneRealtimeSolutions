# uicheck — type-check the app's screens on Linux

There is no Xcode on the machines where most of this app is written. `swift test` in `ios/` covers
`AskRelay/Core` (pure Foundation). The rest of `ios/AskRelay/` (screens, camera, Keychain, speech,
Relay mode) imports Apple frameworks that do not exist on Linux, so before this tool nothing had
ever compiled it outside a Mac.

`check.sh` compiles **the app's own files, unchanged**, with the real Swift compiler in Swift 6
language mode, against **stand-ins**: small modules named `SwiftUI`, `UIKit`, `AVFoundation`… that
declare the types, initialisers and modifiers the app uses, with the signatures and the actor
isolation that Apple's documentation gives. Bodies are empty. Nothing here ships or runs.

## What a pass means, and what it does not

A pass means: every name resolves, every label and type agrees with the declarations in
`StandIns/`, every `switch` is exhaustive, and the Swift 6 concurrency rules hold against the
isolation written in the stand-ins. With zero errors **and** zero warnings.

**A pass does not mean that Xcode builds the app.** The stand-ins are a hand-written subset of the
SDK, read from documentation, not from the SDK's interface files. Xcode can still refuse a file
that passes here (see "Not checked"), and can accept a file that fails here (see "Stricter than the
SDK may be"). Nothing is checked about layout, behaviour, the simulator or a device. Never write
"the app builds" from this tool's result: write "uicheck passes".

It has been calibrated twice. The app as it was at commit `5cce7cb` (the last version said to build
in Xcode; nothing proves that it did) type-checks whole except for two places that this tool is
deliberately stricter about, both listed below. Today's tree without its three superseded screen
files type-checks whole.

## Run it

Docker must be running (`docker info`). From the repository root:

```bash
sh ios/Tools/uicheck/check.sh                                   # every .swift under ios/AskRelay + the cookbook
UICHECK_SKIP="AskRelayApp.swift Relay/*" sh ios/Tools/uicheck/check.sh            # leave files out
UICHECK_ONLY="Views/Answer/* Views/Shared/* Platform/*" sh ios/Tools/uicheck/check.sh   # Core/ plus only these
UICHECK_IMAGE=swift:latest UICHECK_VOLUME=askrelay-uicheck-latest sh ios/Tools/uicheck/check.sh   # the newer compiler
UICHECK_VERBOSE=1 sh ios/Tools/uicheck/check.sh                 # source lines and carets, not only the diagnostics
```

* Exit code 0 only with no error and no warning. The last line says `uicheck: OK — N app files…` or
  `uicheck: FAILED — E error(s), W warning(s)…`. Diagnostics carry repository paths
  (`ios/AskRelay/Views/Answer/X.swift:12:8: error: …`).
* Patterns are relative to `ios/AskRelay`, shell patterns, space-separated; `*` also matches the folders
  below (`Views/*` is every screen). `UICHECK_ONLY` always keeps `Core/`. A subset must be complete: a
  file that names a type of a file you left out fails with `cannot find … in scope`.
* `UICHECK_VOLUME` (default `askrelay-uicheck`) is the Docker volume that keeps the build. **Two
  agents running at the same time must use two volumes** (`UICHECK_VOLUME=askrelay-uicheck-b3a`,
  `…-b3b`): one volume cannot hold two builds at once. Each image needs its own volume too.
* `UICHECK_SRC=<folder>` checks another `AskRelay` folder (an old commit, a copy with an experiment).
* Timings on the build machine: 13–14 s with an empty volume (the stand-ins compile once), then
  5–6 s for every run on `swift:6.2` and 7–8 s on `swift:latest`. The app module is compiled again
  on every run on purpose, so a warning is printed every time and not only once.
* `swift:6.2` (Swift 6.2.4) is the default because it is the compiler nearest to Xcode 26. Run
  `swift:latest` once before you say you are done: it is stricter in places.

The source tree is mounted read-only. The tool writes only into its Docker volume.

## Add a declaration that is missing

`error: value of type 'some View' has no member 'x'` or `cannot find 'X' in scope` usually means the
stand-ins do not declare it yet, not that your code is wrong. Then:

1. Look it up: `python3 ios/Tools/uicheck/apple-doc.py 'swiftui/view/x(_:)'` prints the iOS version
   that introduced it, whether it is deprecated, the full declaration and the overloads
   (`-m swiftui/sometype` lists a type's members; a wrong path prints the candidates).
2. Write it in **your own file**, `StandIns/<Module>/Additions+<your stage>.swift` (for example
   `StandIns/SwiftUI/Additions+B3a.swift`), never in a file that is already there, with the line
   `// doc: https://developer.apple.com/documentation/<path> — iOS <introduced>` above it. Copy the
   signature: labels, generic constraints, `@escaping`, `@Sendable`, `@MainActor`, `nonisolated`.
   The body is `{ self }` for a modifier, `{}` or `{ fatalError() }` otherwise.
3. Run the check again. A stand-in file with a warning fails the build: fix it there.

Rules for an addition: nothing introduced after iOS 18.0, nothing the page marks deprecated, and
if the page does not settle a closure's isolation, declare the stricter form and add a line to
"Stricter than the SDK may be" below. If the symbol is newer than 18.0 or deprecated, the fix is in
your screen, not here.

### Reading Apple's pages

The pages describe the newest SDK, which is later than the one Xcode 26.0 ships:

* `@ContentBuilder` on the pages is `@ViewBuilder` (the stand-ins say `@ViewBuilder`).
* The page without a suffix is often the `LocalizedStringResource` overload (iOS 16). The
  `LocalizedStringKey`, `StringProtocol` and `Text` overloads are on pages with a suffix
  (`alert(_:ispresented:actions:)-6awwp`): `apple-doc.py` prints them as `OVERLOAD` lines.
* `task(name:priority:file:line:_:)` is the newest spelling of `task(priority:_:)`. The stand-ins
  declare the form every Xcode 26 SDK has: no `name:`, an `@Sendable` closure that inherits the
  view's actor.
* A deprecation "at 26.x / 27.x" does not warn at this app's deployment target (18.0). The
  stand-ins still leave those symbols out, so the screens use the spelling that lasts.

## What is declared

| Module | Families |
|---|---|
| `AppleFoundation` | Re-exports Linux Foundation. Adds what Linux lacks: `URLSession` with `bytes(for:)`/`AsyncBytes.lines` and a settable `URLSessionConfiguration`, `URL.documentsDirectory` and friends, key-value observation (`observe(_:options:changeHandler:)`), `CGAffineTransform`, `CGImage`, `CGColorSpace`, `CFTypeRef`, `CFDictionary`, `OSStatus`, the Darwin shapes of `sockaddr`/`ifaddrs`/`getifaddrs`/`getnameinfo` |
| `SwiftUI` | `View`, `ViewBuilder`, `App`/`Scene`/`WindowGroup`, `ViewModifier`; `State`, `Binding`, `Bindable`, `FocusState`, `Environment` and the environment values the app reads, `ScaledMetric`; `Text`, `LocalizedStringKey`, `Font`, `Image`, `Label`; colours, shape styles, materials, gradients, shapes, animations, transitions; stacks, lazy stacks, `LazyVGrid`, `ScrollView`, `ScrollViewReader`, `GeometryReader`, `ViewThatFits`, `AnyLayout` with `HStackLayout` and `VStackLayout`, `List`, `ForEach`, `Form`, `Section`; `Button`, `Toggle`, `Picker`, `TextField`, `SecureField`, `TextEditor`, `Link`, `ProgressView`, `DisclosureGroup`, `LabeledContent`, `Menu`, `Stepper`, `Slider`, `TimelineView`, `ContentUnavailableView`; `NavigationStack`, `NavigationLink(value:)`, `navigationDestination`, `TabView` with `Tab` (iOS 18), toolbars, `searchable`, `refreshable`; `sheet`, `fullScreenCover`, `alert`, `confirmationDialog`, presentation detents; layout, drawing, text, list, scroll and accessibility modifiers; `task`, `onChange`, `onOpenURL`, `sensoryFeedback`; the control styles; `UIViewRepresentable`, `ImageRenderer` |
| `UIKit` | `UIApplication`, `UIDevice`, `UIView`, `UIWindow`, `UIWindowScene.effectiveGeometry`, `UIInterfaceOrientation`, `UIImage`, `UIGraphicsImageRenderer`, `UIColor` system colours and colours with a light and a dark value, keyboard and content types, `UINotificationFeedbackGenerator`, `UIPasteboard` |
| `PhotosUI` | `PhotosPicker`, `PhotosPickerItem.loadTransferable(type:)`, `PHPickerFilter`, `photosPicker(isPresented:…)` |
| `AuthenticationServices` | `SignInWithAppleButton`, `ASAuthorization`, `ASAuthorizationAppleIDCredential`, `ASAuthorizationError`, `WebAuthenticationSession` and `\.webAuthenticationSession`, `ASWebAuthenticationSession.Callback`, `ASWebAuthenticationSessionError` |
| `Accessibility` | `AccessibilityNotification.Announcement`, `.LayoutChanged`, `.ScreenChanged` |
| `AVFoundation` | capture device (authorisation, torch), session, inputs, video data output and its delegate, preview layer; audio session; speech synthesis |
| `CoreImage`, `CIFilterBuiltins` | `CIContext`, `CIImage`, `CGImagePropertyOrientation`, `CIFilter.qrCodeGenerator()` |
| `Security` | `SecItemAdd` / `CopyMatching` / `Update` / `Delete` and the `kSec…` keys the Keychain file uses |
| `Network` | `NWListener`, `NWConnection`, `NWEndpoint`, `NWParameters`, `NWError` |
| `QuartzCore` | `CALayer` |

`Cookbook/ApiSamples.swift` is compiled on every run. It holds one working sample of each spelling
the screens need (route switch, tabs, sheets, dialogs, pickers, sign-in buttons, the web sign-in
sheet, haptics, announcements). Copy from it. If a sample and your screen disagree, the sample is
the form that compiles.

**Not declared at all** (add it as above if a screen needs it): `#Preview` (a macro: a file with a
preview fails here; leave previews out), `AppStorage`, `SceneStorage`, the Combine-era wrappers
(`ObservableObject`, `StateObject`, `ObservedObject`, `EnvironmentObject`, `onReceive`), `Grid`,
`Table`, `Canvas`, `Path` and custom `Shape`s, gestures other than `onTapGesture` and
`onLongPressGesture`, `contextMenu`, `popover`, `ShareLink`, `DatePicker`, `ColorPicker`, `Gauge`,
`symbolEffect`, `matchedGeometryEffect`, `scrollPosition`, `keyboardShortcut`, `fileImporter`,
`alignmentGuide`, everything introduced after iOS 18.0.

## The two substitutions

The checked text differs from the repository in two import lines, which `check.sh` rewrites in
its copy (and nowhere else):

* `import Foundation` → `import AppleFoundation`. A stand-in can hide a Linux Foundation
  declaration (`URLSession`, whose Linux form lacks `bytes(for:)`) only if the file reaches
  Foundation through the stand-in module alone. With a direct `import Foundation` both
  declarations are visible and every use is ambiguous.
* `import CoreImage.CIFilterBuiltins` → `import CIFilterBuiltins`. A SwiftPM target cannot be a
  submodule.

## Stricter than the SDK may be

A file can fail here and still compile in Xcode in these places. Each is deliberate: the stricter
form also compiles in Xcode, so writing it costs nothing.

* `Color(.systemBackground)` fails (`missing argument label 'uiColor:'`): `Color.init(_: UIColor)`
  is documented deprecated. Write `Color(uiColor: .systemBackground)`.
* `Text + Text`, `tabItem`, `toolbar(_:for:)`, `ScrollView(_:showsIndicators:)`,
  `Section(header:footer:content:)`, `WindowGroup(content:)` and every form the design forbids
  (`NavigationView`, `foregroundColor`, `cornerRadius`, one-parameter `onChange`,
  `alert(isPresented:content:)`, `NavigationLink(destination:isActive:)`, `.navigationBarTrailing`,
  `UIScreen.main`) are not declared.
* `Button(action:)` takes `@escaping @MainActor () -> Void`. A stored `let retry: () -> Void` passed
  as `action: retry` gives `converting non-Sendable function value to '@MainActor @Sendable () ->
  Void' may introduce data races` (a warning: the check fails on warnings). Whether Xcode reports
  it too depends on the SDK's exact signature, which the page does not settle. Store it as
  `let retry: @MainActor () -> Void`, or call it from a closure: `Button("Try again") { retry() }`.
* `Binding(get:set:)` closures are `@isolated(any) @Sendable` (as documented). Reading main-actor
  state needs `Binding(get: { @MainActor in … }, set: { @MainActor value in … })`. The SDK marks the
  initialiser `@preconcurrency`, so Xcode may accept the bare form.
* `.task { }` and `.task(id:) { }`: an `@Sendable` closure that inherits the view's actor, no
  `name:`. `.refreshable { }`: `@Sendable`, not inheriting: a main-actor call inside needs `await`.
* The label closure of `PhotosPicker` is `@Sendable`: it cannot read `@State` or the model. Build
  the label from constants or pass values in.
* `AccessibilityNotification` needs `import Accessibility` in the file. SwiftUI may re-export it.
* A string interpolation inside a `Text("…")` literal accepts only `String`, numbers, `Text`,
  `Image`, `AttributedString`, dates with a style, and `format:`. Any other value silently selects
  the non-localised `Text<S: StringProtocol>` initialiser, exactly as in Xcode: no error on either
  side, and the string is not localised.
* `tag(_:)` has no `includeOptional:`. `ASAuthorizationError.Code` has only its five iOS 13
  cases. `Transferable` is declared for `Data` only. `LocalizedStringResource` overloads are absent:
  a title is a literal, a `String` or a `Text`.
* `UIImage` and `UIColor` are `Sendable` and not main-actor, `UIView`, `UIApplication`, `UIDevice`
  are `@MainActor`, the AVFoundation capture classes are not `Sendable`: as documented. Where a
  class's page says nothing, it is not `Sendable` here.

## Not checked

A file can pass here and still fail in Xcode in these places.

* **The stand-ins are a subset written by hand.** A signature copied wrongly, or an overload the
  SDK has and the stand-ins lack, can change which overload the compiler picks. Where the SDK has
  more overloads a call can be ambiguous there and not here. The `// from memory` lines (below) are
  the least certain.
* **Availability.** Nothing carries `@available`. The rule "nothing newer than iOS 18.0" is kept by
  what is declared, not by the compiler.
* **Conditional code.** `#if targetEnvironment(simulator)`, `#if os(iOS)`, `#if canImport(UIKit)`
  blocks are compiled as on Linux: the simulator branch is never checked, `canImport` is true for
  every stand-in.
* **Core Foundation.** `kSec…` keys are `String`, `CFDictionary` is a typealias of
  `[AnyHashable: Any]`, `kCGImageDestinationLossyCompressionQuality` is already a
  `CIImageRepresentationOption`: `as CFDictionary` and `as CFString` bridging is not checked.
* **Imports.** A member (a modifier, a method) of a framework imported in another file is found
  without the import, here as in Xcode. A type is not.
* **Type-checking time.** A long `body` can hit "unable to type-check this expression in reasonable
  time" in Xcode and not here, or the reverse: the overload sets differ.
* **Foundation itself** is the Linux one (swift-corelibs-foundation), with the additions listed
  above. What Linux Foundation lacks and no stand-in adds fails here though it exists on iOS.
* **Macros.** `@Observable` and `@Bindable` work (they ship with the toolchain). `#Preview` does not.
* **Everything outside the compiler**: Info.plist keys, entitlements, the asset catalogue, symbol
  names (`Image(systemName:)` takes any string), localisation, the project file, signing, runtime.
* **The tests.** `ios/AskRelayTests/RelayModeTests.swift` is not part of this check. Compiled by
  hand against `Relay/RelayCore.swift`, `LLMClient.swift`, `LLMReply.swift` and `HTTPServer.swift` it
  builds and five of its six tests pass on Linux. The sixth needs the prompt and schema from the app
  bundle, which only an Xcode build has.

## Declarations not confirmed in the documentation

Lines marked `// from memory` were written without fetching their page. The design allows that for
plain iOS 13–15 API. They are: the builder and container basics (`ViewBuilder`, `Group`, `AnyView`,
`TupleView`, `ViewModifier`), `State`, `Environment`, `DismissAction`, `OpenURLAction`,
`LocalizedStringKey` and its interpolations, `Text`'s own modifiers, `Font`, `Label`, the
`ShapeStyle` statics, `Animation`, `AnyTransition`, `ProgressView`, `DisclosureGroup`,
`LabeledContent`, `Menu`, `Stepper`, `Slider`, `onAppear`, `padding`, `TextEditor`, `Link`, `IndexSet` helpers
for `onDelete`/`onMove`; in UIKit `UIResponder`, the pre-iOS 13 members of `UIImage`/`UIView`,
`UIPasteboard`, `UINotificationFeedbackGenerator`; `CALayer`; all of `Security`; `CIFilter`'s
members and `CIFilter.qrCodeGenerator()`; the pre-iOS 11 parts of AVFoundation (session, inputs,
outputs, speech); the `URLSession` stand-in; the Darwin socket shapes. Everything else cites its
page on the line above it (`// doc: …`): 345 declarations.
