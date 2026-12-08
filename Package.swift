// swift-tools-version: 6.2
import PackageDescription

var targets: [Target] = [
    .target(name: "CherryCore"),
    .executableTarget(name: "cherry-inspect", dependencies: ["CherryCore"]),
    .testTarget(name: "CherryCoreTests", dependencies: ["CherryCore"]),
]
#if os(macOS)
// The app needs SwiftUI. Everything else also builds and tests on Linux.
targets.append(.executableTarget(name: "CherryFlow", dependencies: ["CherryCore"], swiftSettings: [.swiftLanguageMode(.v5)]))
#endif

let package = Package(name: "CherryFlow", platforms: [.macOS(.v26)], targets: targets)
