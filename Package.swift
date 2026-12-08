// swift-tools-version: 6.2
import PackageDescription

// The Mac app target joins this package in Phase 5.
let package = Package(
    name: "CherryFlow",
    platforms: [.macOS(.v26)],
    products: [.library(name: "CherryCore", targets: ["CherryCore"])],
    targets: [
        .target(name: "CherryCore"),
        .executableTarget(name: "cherry-inspect", dependencies: ["CherryCore"]),
        .testTarget(name: "CherryCoreTests", dependencies: ["CherryCore"]),
    ]
)
