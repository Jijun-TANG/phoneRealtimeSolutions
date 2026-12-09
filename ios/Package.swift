// swift-tools-version: 6.0
//  Package.swift — builds and tests ios/AskRelay/Core on Linux (`swift test`), where there is no Xcode.
//  The app itself is built from AskRelay.xcodeproj, which compiles the same files.

import PackageDescription

let package = Package(
    name: "AskRelayCore",
    platforms: [.macOS(.v15), .iOS(.v18)],
    targets: [
        .target(name: "AskRelay", path: "AskRelay/Core"),
        .testTarget(name: "AskRelayTests", dependencies: ["AskRelay"], path: "AskRelayTests/Core"),
    ]
)
