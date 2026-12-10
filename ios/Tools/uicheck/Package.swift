// swift-tools-version: 6.0
//  Package.swift — the Linux type-check of the app's screens. Not a product: nothing here ships.
//  `check.sh` copies this package and the app's sources into a Docker volume and builds it there.
//  One target per stand-in module (named exactly like the Apple framework) + `AskRelay` (the app).
import PackageDescription

let standIns = [  // name, what it re-exports
    ("AppleFoundation", [String]()),
    ("QuartzCore", ["AppleFoundation"]),
    ("UIKit", ["AppleFoundation", "QuartzCore"]),
    ("Accessibility", ["AppleFoundation"]),
    ("SwiftUI", ["AppleFoundation", "UIKit"]),
    ("PhotosUI", ["SwiftUI"]),
    ("AuthenticationServices", ["SwiftUI"]),
    ("Security", ["AppleFoundation"]),
    ("CoreImage", ["AppleFoundation"]),
    ("CIFilterBuiltins", ["CoreImage"]),
    ("AVFoundation", ["AppleFoundation", "QuartzCore", "CoreImage"]),
    ("Network", ["AppleFoundation"]),
]

let package = Package(
    name: "UICheck",
    platforms: [.macOS(.v15)],
    targets: standIns.map { name, dependencies in
        // A warning in a stand-in would be printed once and then hidden by the build cache: make it an error.
        .target(name: name, dependencies: dependencies.map { .target(name: $0) }, path: "StandIns/\(name)",
                swiftSettings: [.unsafeFlags(["-warnings-as-errors"])])
    } + [
        // Swift 6 language mode (tools version 6.0), as the Xcode target: SWIFT_VERSION = 6.0.
        .target(name: "AskRelay", dependencies: standIns.map { .target(name: $0.0) }, path: "App"),
    ]
)
