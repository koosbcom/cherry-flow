// swift-tools-version: 6.2
import PackageDescription

var targets: [Target] = [
    .target(name: "CherryCore"),
    // macOS has SQLite3 built in. Linux gets it from libsqlite3-dev through this module.
    .systemLibrary(name: "CSQLite", providers: [.apt(["libsqlite3-dev"])]),
    .target(name: "CherryStore", dependencies: ["CherryCore", .target(name: "CSQLite", condition: .when(platforms: [.linux]))]),
    .executableTarget(name: "cherry-inspect", dependencies: ["CherryCore"]),
    .executableTarget(name: "cherry-agent", dependencies: ["CherryCore", "CherryStore"]),
    // Not "cherryflow": macOS file names ignore case, so it would share the app's folder and binary name.
    .executableTarget(name: "cherry-flow", dependencies: ["CherryStore"]),
    .testTarget(name: "CherryCoreTests", dependencies: ["CherryCore"]),
    .testTarget(name: "CherryStoreTests", dependencies: ["CherryStore", "CherryCore"]),
]
#if os(macOS)
// The app needs SwiftUI. Everything else also builds and tests on Linux.
targets.append(.executableTarget(name: "CherryFlow", dependencies: ["CherryCore"], swiftSettings: [.swiftLanguageMode(.v5)]))
#endif

let package = Package(name: "CherryFlow", platforms: [.macOS(.v26)], targets: targets)
