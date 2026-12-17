import Foundation
import Testing
@testable import CherryCore

// CF-365: one VERSION file for the app and the agent.
private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The repo's VERSION file without surrounding whitespace, as scripts/build-app.sh and scripts/stamp-version.sh read it.
func versionFile() throws -> String {
    try String(contentsOf: repo.appendingPathComponent("VERSION"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
}

@Suite struct VersionTests {
    @Test("T43 VERSION is read the same everywhere") func sameEverywhere() throws {
        let version = try versionFile()
        #expect(version == "0.1.0")
        #expect(appVersion == version)
    }

    @Test("T43 stamp-version.sh writes the checked-in file, byte for byte") func stampIsStable() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("cf365-\(UUID().uuidString).swift")
        defer { try? FileManager.default.removeItem(at: out) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["bash", repo.appendingPathComponent("scripts/stamp-version.sh").path, out.path]
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        let fresh = try Data(contentsOf: out)
        let checkedIn = try Data(contentsOf: repo.appendingPathComponent("Sources/CherryCore/AppVersion.swift"))
        #expect(fresh == checkedIn)
    }
}
