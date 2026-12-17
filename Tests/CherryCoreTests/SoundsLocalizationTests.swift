import Foundation
import Testing

// CF-401: the Sounds section in Settings reads its text from the Sounds table and its switches from `model.soundPrefs`.
@Suite struct SoundsLocalizationTests {
    static let file = "Sources/CherryFlow/SoundsSection.swift"

    @Test("CF-401 no SwiftUI literal misses its bundle") func noUnlocalizedLiterals() throws {
        let found = unlocalizedLiterals(in: try sourceLines(Self.file))
        #expect(found == [], "\(found.joined(separator: "\n"))")
    }

    @Test("CF-401 every English sentence is translated") func noUntranslatedSentences() throws {
        let found = untranslatedSentences(in: try sourceLines(Self.file), allow: "Sounds")
        #expect(found == [], "\(found.joined(separator: "\n"))")
    }

    /// Every key the section asks the Sounds table for is in Sounds.xcstrings, translated to pt-BR.
    @Test("CF-401 every Sounds key is in the catalog, with probe") func keysInCatalog() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Sounds.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = root?["strings"] as? [String: Any] ?? [:]
        #expect(strings["probe"] != nil)
        let text = try sourceLines(Self.file).joined(separator: "\n")
        var asked: [String] = []
        for m in text.matches(of: /(?:String\(localized:|Text)\(?\s*"((?:[^"\\]|\\.)*)",\s*(?:table|tableName): "Sounds"/) {
            asked.append(String(m.1))
        }
        #expect(asked.count >= 8)
        #expect(asked.filter { strings[$0] == nil } == [])
    }

    @Test("CF-401 the switches go through model.soundPrefs, never @AppStorage") func oneStore() throws {
        let lines = try sourceLines(Self.file)
        #expect(!lines.contains { $0.contains("@AppStorage") })
        #expect(lines.contains { $0.contains("model.soundPrefs") })
        #expect(lines.contains { $0.contains("previewSound") })
        #expect(try sourceLines("Sources/CherryFlow/SettingsView.swift").contains { $0.contains("SoundsSection()") })
    }
}
