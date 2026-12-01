// swift-tools-version:5.9
// IPWA iOS host. Built and tested on GitHub's macOS runners (.github/workflows/ios.yml):
// `swift build`/`swift test` on macOS, package tests and the app in the iOS Simulator.
// See native/ios/README.md for what that does and does not demonstrate.
import PackageDescription

let package = Package(
    name: "IPWAHost",
    platforms: [.iOS(.v16), .macOS(.v13)], // macOS only so IPWACore tests run with `swift test`
    products: [
        .library(name: "IPWAHostKit", targets: ["IPWAHostKit"]),
        .library(name: "IPWACore", targets: ["IPWACore"]),
    ],
    targets: [
        // Pure Swift, no Apple frameworks: integrity parsing, path rules, EQ mapping,
        // bridge envelope + argument validation. Meant to be testable with `swift test` on Linux.
        .target(name: "IPWACore", path: "Sources/IPWACore"),
        // WebKit / AVFoundation / MediaPlayer / UIKit host.
        .target(name: "IPWAHostKit", dependencies: ["IPWACore"], path: "Sources/IPWAHostKit"),
        .testTarget(name: "IPWACoreTests", dependencies: ["IPWACore"], path: "Tests/IPWACoreTests"),
    ]
)
