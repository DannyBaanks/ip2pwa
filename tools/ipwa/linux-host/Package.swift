// swift-tools-version:6.0
import PackageDescription

// Linux / xtool packaging of the IPWA host for a PHYSICAL iPhone.
//
// The macOS route is native/ios/App/project.yml (XcodeGen) and produces the same app from
// the same sources. This package exists because a device IPA can be produced on Linux with
// xtool + the Darwin SDK, exactly as ISyWebKit does, without a Mac and without publishing
// anything to CI.
//
// Differences from native/ios/Package.swift (deliberate, and only here):
//  - one *library* product named IPWAHost, which is what xtool.yml's `product` requires;
//  - the app @main lives in a `.target` (xtool rejects `.executableTarget`);
//  - Sources/ and App/ are symlinks to the PR files, so there is a single copy of the code.
let package = Package(
    name: "IPWAHost",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "IPWAHost", targets: ["IPWAHost"]),
    ],
    targets: [
        .target(
            name: "IPWACore",
            path: "Sources/IPWACore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "IPWAHostKit",
            dependencies: ["IPWACore"],
            path: "Sources/IPWAHostKit",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "IPWAHost",
            dependencies: ["IPWAHostKit", "IPWACore"],
            path: "App",
            // project.yml belongs to the XcodeGen route; Resources/ is injected into the
            // .app by build-ipa.sh (same folder-reference layout XcodeGen produces).
            exclude: ["project.yml", "Resources"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
