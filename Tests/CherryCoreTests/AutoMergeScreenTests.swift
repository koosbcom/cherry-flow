import Foundation
import Testing
@testable import CherryCore

// CF-325: the risk rows of Settings ▸ repo section read their text from AutoMerge.xcstrings, and the overrides the app
// saves come from auto-merge-locks.json in the dispatcher folder.

@Suite struct AutoMergeScreenTests {
    static let glue = "Sources/CherryFlow/AppModel+AutoMerge16.swift"

    /// The new rows of SettingsView.swift: from the auto-merge mark to the next mark.
    static func settingsRows() throws -> [String] {
        let lines = try sourceLines("Sources/CherryFlow/SettingsView.swift")
        let start = try #require(lines.firstIndex { $0.contains("// MARK: - Auto-merge (CF-325)") })
        let end = lines[(start + 1)...].firstIndex { $0.contains("// MARK: -") } ?? lines.endIndex
        return Array(lines[start..<end])
    }

    @Test("repo section risk rows are localized") func riskRowsLocalized() throws {
        for (name, lines) in [("SettingsView.swift", try Self.settingsRows()), (Self.glue, try sourceLines(Self.glue))] {
            #expect(lines.count > 1, "\(name)")
            #expect(unlocalizedLiterals(in: lines) == [], "\(name)")
            #expect(untranslatedSentences(in: lines, allow: "AutoMerge") == [], "\(name)")
            #expect(lines.joined(separator: "\n").contains(#""AutoMerge""#), "\(name) does not name the AutoMerge table")
        }
        let strings = try #require(try catalogStrings()["AutoMerge"])
        #expect(strings["probe"].flatMap { plainValue($0, "pt-BR") } == "Português (Brasil)")
        for key in ["Risk comment on PRs", "Auto-merge low-risk PRs", "A merge to the base branch deploys to", "Risk comment language",
                    "Paused: #%lld reverted #%lld on %@", "Resume", "The dispatcher has not published its lock list yet."] {
            #expect(strings[key] != nil, "AutoMerge.xcstrings has no \(key)")
        }
    }

    @Test("saved overrides use the locks file") func overridesReadLocks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf325-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"acme/api":"Owner keeps this repo manual."}"#.utf8).write(to: dir.appendingPathComponent("auto-merge-locks.json"))
        var s = AppSettings()
        var on = RepoSettings(); on.autoMerge = true
        s.repos["ACME/api"] = on; s.repos["ACME/web"] = on
        let o = dispatcherOverridesReadingLocks(settings: s, projects: [:], vaultFolders: [:], dispatcherDir: dir) { _ in nil }
        #expect(o.repos["ACME/api"]?.autoMerge == nil)
        #expect(o.repos["ACME/web"]?.autoMerge == true)
        // No folder or no file: nothing is locked.
        #expect(dispatcherOverridesReadingLocks(settings: s, projects: [:], vaultFolders: [:], dispatcherDir: nil) { _ in nil }.repos["ACME/api"]?.autoMerge == true)
        // The app calls only the reading variant.
        let app = FileManager.default.enumerator(at: packageRoot.appendingPathComponent("Sources/CherryFlow"), includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        for file in app {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("dispatcherOverrides("), "\(file.lastPathComponent) calls dispatcherOverrides without the locks file")
        }
    }
}
