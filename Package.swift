// swift-tools-version: 6.2
import PackageDescription

var targets: [Target] = [
    .target(name: "CherryCore"),
    // macOS has SQLite3 built in. Linux gets it from libsqlite3-dev through this module.
    .systemLibrary(name: "CSQLite", providers: [.apt(["libsqlite3-dev"])]),
    .target(name: "CherryStore", dependencies: ["CherryCore", .target(name: "CSQLite", condition: .when(platforms: [.linux]))]),
    .executableTarget(name: "cherry-inspect", dependencies: ["CherryCore"]),
    // The risk CLI the dispatcher calls; the app bundle carries it in Contents/MacOS.
    .executableTarget(name: "cherry-risk", dependencies: ["CherryCore"]),
    .executableTarget(name: "cherry-agent", dependencies: ["CherryCore", "CherryStore"]),
    // Not "cherryflow": macOS file names ignore case, so it would share the app's folder and binary name.
    .executableTarget(name: "cherry-flow", dependencies: ["CherryStore"]),
    // Fixtures are read from disk by path, so SwiftPM must not treat them as sources or resources.
    .testTarget(name: "CherryCoreTests", dependencies: ["CherryCore"], exclude: ["Fixtures"]),
    .testTarget(name: "CherryStoreTests", dependencies: ["CherryStore", "CherryCore"]),
]
#if os(macOS)
// The app needs SwiftUI. Everything else also builds and tests on Linux.
// Its text lives in Resources/<Table>.xcstrings, one table per screen. CherryCore stays resource-free for Linux.
targets.append(.executableTarget(
    name: "CherryFlow", dependencies: ["CherryCore"], resources: [.process("Resources")],
    swiftSettings: [.swiftLanguageMode(.v5)]
))
targets.append(.testTarget(
    name: "CherryFlowTests", dependencies: ["CherryFlow", "CherryCore"],
    swiftSettings: [.swiftLanguageMode(.v5)]
))
#endif

// CherryCore also builds for iOS so an iPad app can link it; the other targets stay Mac and Linux only.
let package = Package(
    name: "CherryFlow",
    defaultLocalization: "en",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [.library(name: "CherryCore", targets: ["CherryCore"])],
    targets: targets
)
