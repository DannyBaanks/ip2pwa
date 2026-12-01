// swift-tools-version:5.9
// IPWA iOS host — SOURCE ONLY. Status: CODE_WRITTEN, never compiled (no Swift/Xcode
// toolchain was available when this was written). See native/ios/README.md.
import PackageDescription

let package = Package(
    name: "IPWAHost",
    platforms: [.iOS(.v16)],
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
